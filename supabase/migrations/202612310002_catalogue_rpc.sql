-- Stage 2: seller-scoped catalogue queries and exact stock/price commands.
-- No public CRUD grants. These RPCs are the only authenticated access.
BEGIN;
CREATE FUNCTION bzs_private.seller_actor() RETURNS TEXT
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE actor TEXT;
BEGIN
 SELECT sp.seller_id INTO actor FROM bzs_private.seller_principals sp
 WHERE sp.user_id=auth.uid() AND sp.active FOR SHARE;
 IF actor IS NULL THEN RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='SELLER_AUTH_REQUIRED'; END IF;
 RETURN actor;
END $$;

CREATE FUNCTION bzs_private.product_projection(p_seller TEXT,p_catalog TEXT) RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE p bzs_private.commerce_products%ROWTYPE; a JSONB; approved JSONB;
BEGIN
 SELECT * INTO p FROM bzs_private.commerce_products WHERE seller_id=p_seller AND catalog_id=p_catalog;
 IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='PRODUCT_NOT_FOUND'; END IF;
 IF NOT EXISTS(SELECT 1 FROM bzs_private.commerce_enrollments e WHERE e.seller_id=p_seller AND e.partner_id=p.partner_id)
 THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='PARTNER_REASSIGNMENT_REQUIRED'; END IF;
 approved:=p.receipt_json::jsonb;
 SELECT jsonb_build_object('asset_id',asset_id,'sha256',sha256,'mime_type',mime_type,'width',width,'height',height)
 INTO a FROM bzs_private.commerce_assets WHERE seller_id=p_seller AND catalog_id=p_catalog;
 RETURN (to_jsonb(p)-'receipt_json') || jsonb_build_object(
 'original_approved_price_paise',((approved->>'final_price_inr')::numeric*100)::bigint,
 'price_differs_from_original',p.unit_price_paise<>((approved->>'final_price_inr')::numeric*100)::bigint,
 'materials',approved->'materials','dimensions',approved->'dimensions','primary_color',approved->'primary_color',
 'prepared_asset',a,'available',p.on_hand-p.reserved);
END $$;

CREATE FUNCTION public.bzs_me() RETURNS JSONB
LANGUAGE sql SECURITY DEFINER SET search_path = '' AS $$
 SELECT jsonb_build_object('seller_id',bzs_private.seller_actor())
$$;

CREATE FUNCTION public.bzs_get_product(p_catalog TEXT) RETURNS JSONB
LANGUAGE sql SECURITY DEFINER SET search_path = '' AS $$
 SELECT bzs_private.product_projection(bzs_private.seller_actor(),p_catalog)
$$;

CREATE FUNCTION public.bzs_catalogue() RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE seller TEXT; result JSONB;
BEGIN
 seller:=bzs_private.seller_actor();
 SELECT coalesce(jsonb_agg(bzs_private.product_projection(seller,p.catalog_id) ORDER BY p.catalog_id),'[]'::jsonb)
 INTO result FROM bzs_private.commerce_products p WHERE p.seller_id=seller;
 RETURN result;
END $$;

CREATE FUNCTION public.bzs_catalogue_command(p_catalog TEXT,p_key TEXT,p_operation TEXT,p_body JSONB)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE seller TEXT; command_actor TEXT; partner TEXT; product JSONB; payload JSONB;
 prior bzs_private.commerce_commands%ROWTYPE; expected BIGINT; new_value BIGINT; result JSONB;
BEGIN
 seller:=bzs_private.seller_actor();
 command_actor:='seller:'||seller;
 IF p_catalog IS NULL OR p_catalog !~ '^[A-Za-z0-9_.:-]{1,128}$' OR
    p_key IS NULL OR p_key !~ '^[A-Za-z0-9_.:-]{1,128}$' OR
    jsonb_typeof(p_body) IS DISTINCT FROM 'object' OR octet_length(p_body::text)>4096 OR
    jsonb_typeof(p_body->'expected_revision') IS DISTINCT FROM 'number' OR
    (p_body->>'expected_revision') !~ '^[0-9]{1,13}$'
 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_COMMAND'; END IF;
 expected:=(p_body->>'expected_revision')::bigint;
 IF expected>1000000000000 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_COMMAND'; END IF;
 IF p_operation='stock' THEN
   IF (p_body-ARRAY['expected_revision','on_hand']) <> '{}'::jsonb OR
      jsonb_typeof(p_body->'on_hand') IS DISTINCT FROM 'number' OR
      (p_body->>'on_hand') !~ '^[0-9]{1,7}$'
   THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_STOCK'; END IF;
   new_value:=(p_body->>'on_hand')::bigint;
   IF new_value>1000000 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_STOCK'; END IF;
   payload:=jsonb_build_object('op','stock','catalog',p_catalog,'expected',expected,'on_hand',new_value);
 ELSIF p_operation='price' THEN
   IF (p_body-ARRAY['expected_revision','price_paise','confirmed']) <> '{}'::jsonb OR
      jsonb_typeof(p_body->'price_paise') IS DISTINCT FROM 'number' OR
      (p_body->>'price_paise') !~ '^[0-9]{1,11}$'
   THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_PRICE'; END IF;
   IF (p_body->'confirmed') IS DISTINCT FROM 'true'::jsonb
   THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='PRICE_CONFIRMATION_REQUIRED'; END IF;
   new_value:=(p_body->>'price_paise')::bigint;
   IF new_value<1 OR new_value>10000000000 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_PRICE'; END IF;
   payload:=jsonb_build_object('op','seller_confirmed_price','catalog',p_catalog,'expected',expected,'price_paise',new_value);
 ELSE RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_COMMAND';
 END IF;
 -- Every future writer (seller or assigned partner) must acquire this same tenant lock.
 -- It serializes revision checks, stock allocation, commands and outbox within one transaction.
 SELECT e.partner_id INTO partner FROM bzs_private.commerce_enrollments e
 WHERE e.seller_id=seller FOR UPDATE;
 IF partner IS NULL THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='SELLER_AUTH_REQUIRED'; END IF;
 SELECT * INTO prior FROM bzs_private.commerce_commands c
 WHERE c.seller_id=seller AND c.actor=command_actor AND c.command_id=p_key;
 IF FOUND THEN
   IF prior.operation_json::jsonb IS DISTINCT FROM payload
   THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='IDEMPOTENCY_CONFLICT'; END IF;
   RETURN prior.response_json::jsonb;
 END IF;
 product:=bzs_private.product_projection(seller,p_catalog);
 IF (product->>'revision')::bigint<>expected THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='STALE_REVISION'; END IF;
 IF p_operation='stock' THEN
   IF product->>'status' IN ('SUBMISSION_PENDING','SUBMISSION_ACCEPTED') THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='PUBLICATION_PENDING'; END IF;
   IF new_value<(product->>'reserved')::integer THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='STOCK_BELOW_RESERVED'; END IF;
   UPDATE bzs_private.commerce_products SET on_hand=new_value,revision=revision+1 WHERE seller_id=seller AND catalog_id=p_catalog;
   result:=bzs_private.product_projection(seller,p_catalog);
   IF result->>'status' IN ('VISIBLE','UNLIST_PENDING') THEN
     INSERT INTO bzs_private.commerce_outbox(event_id,seller_id,partner_id,kind,entity_id,payload_json,state,created_at)
     VALUES(replace(gen_random_uuid()::text,'-',''),seller,partner,'INVENTORY',p_catalog,
       jsonb_build_object('available',result->'available','revision',result->'revision','external_id',result->'external_id')::text,
       'PENDING',to_char(current_timestamp AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US')||'+00:00');
   END IF;
 ELSE
   IF product->>'status' NOT IN ('LOCAL_APPROVED','UNLISTED','REJECTED') THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='PRICE_REQUIRES_CONFIRMED_UNLISTING'; END IF;
   IF (product->>'reserved')::integer<>0 THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='PRICE_REQUIRES_NO_RESERVATIONS'; END IF;
   IF (product->>'unit_price_paise')::bigint<>new_value THEN
     UPDATE bzs_private.commerce_products SET unit_price_paise=new_value,revision=revision+1 WHERE seller_id=seller AND catalog_id=p_catalog;
   END IF;
   result:=bzs_private.product_projection(seller,p_catalog);
 END IF;
 -- Canonical JSONB comparison, not client-supplied fingerprint, determines replay equivalence.
 INSERT INTO bzs_private.commerce_commands(seller_id,actor,command_id,fingerprint,operation_json,response_json,created_at)
 VALUES(seller,command_actor,p_key,encode(sha256(convert_to(payload::text,'UTF8')),'hex'),payload::text,result::text,
 to_char(current_timestamp AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US')||'+00:00');
 RETURN result;
END $$;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA bzs_private FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.bzs_me(),public.bzs_get_product(TEXT),public.bzs_catalogue(),public.bzs_catalogue_command(TEXT,TEXT,TEXT,JSONB) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.bzs_me(),public.bzs_get_product(TEXT),public.bzs_catalogue(),public.bzs_catalogue_command(TEXT,TEXT,TEXT,JSONB) TO authenticated;
COMMIT;
