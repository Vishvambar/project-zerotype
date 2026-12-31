-- Stage 3: partner-only atomic multi-product reservation. No live partner connected.
BEGIN;
CREATE TABLE bzs_private.partner_principals(
 user_id UUID PRIMARY KEY REFERENCES auth.users(id),
 partner_id TEXT NOT NULL,
 active BOOLEAN NOT NULL DEFAULT TRUE
);
ALTER TABLE bzs_private.partner_principals ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON bzs_private.partner_principals FROM PUBLIC,anon,authenticated;

CREATE OR REPLACE FUNCTION bzs_private.seller_actor() RETURNS TEXT
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE actor TEXT;
BEGIN
 SELECT sp.seller_id INTO actor FROM bzs_private.seller_principals sp
 WHERE sp.user_id=auth.uid() AND sp.active
 AND NOT EXISTS (SELECT 1 FROM bzs_private.partner_principals pp WHERE pp.user_id=sp.user_id)
 FOR SHARE;
 IF actor IS NULL THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='SELLER_AUTH_REQUIRED'; END IF;
 RETURN actor;
END $$;

CREATE FUNCTION bzs_private.partner_actor() RETURNS TEXT
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE actor TEXT;
BEGIN
 SELECT pp.partner_id INTO actor FROM bzs_private.partner_principals pp
 WHERE pp.user_id=auth.uid() AND pp.active
 AND NOT EXISTS (SELECT 1 FROM bzs_private.seller_principals sp WHERE sp.user_id=pp.user_id)
 FOR SHARE;
 IF actor IS NULL THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='PARTNER_AUTH_REQUIRED'; END IF;
 RETURN actor;
END $$;

CREATE FUNCTION bzs_private.reserved_order_projection(p_seller TEXT,p_order TEXT) RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE o bzs_private.commerce_orders%ROWTYPE; lines JSONB;
BEGIN
 SELECT * INTO o FROM bzs_private.commerce_orders WHERE seller_id=p_seller AND order_id=p_order;
 IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='ORDER_NOT_FOUND'; END IF;
 IF NOT EXISTS(SELECT 1 FROM bzs_private.commerce_enrollments e WHERE e.seller_id=p_seller AND e.partner_id=o.partner_id)
 THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='PARTNER_REASSIGNMENT_REQUIRED'; END IF;
 -- Further state projection, partial cancellations and returns are deliberately not exposed yet.
 IF o.state<>'RESERVED' OR o.cancel_requested<>0 OR EXISTS
   (SELECT 1 FROM bzs_private.commerce_cancel_cases c WHERE c.seller_id=p_seller AND c.order_id=p_order) OR EXISTS
   (SELECT 1 FROM bzs_private.commerce_return_cases c WHERE c.seller_id=p_seller AND c.order_id=p_order)
 THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='ORDER_LIFECYCLE_NOT_PORTED'; END IF;
 SELECT coalesce(jsonb_agg(jsonb_build_object('catalog_id',l.catalog_id,'quantity',l.quantity,'unit_price_paise',l.unit_price_paise) ORDER BY l.catalog_id COLLATE "C"),'[]'::jsonb)
 INTO lines FROM bzs_private.commerce_order_lines l WHERE l.seller_id=p_seller AND l.order_id=p_order;
 RETURN (to_jsonb(o)-'cancel_requested')||jsonb_build_object('cancel_requested',false,'lines',lines);
END $$;

CREATE FUNCTION public.bzs_reserve_order(p_seller TEXT,p_key TEXT,p_body JSONB)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE partner TEXT; bound_partner TEXT; command_actor TEXT; requested_order TEXT; line JSONB; lines JSONB;
 product JSONB; payload JSONB; prior bzs_private.commerce_commands%ROWTYPE;
 qty INTEGER; price BIGINT; total BIGINT:=0; result JSONB; stamp TEXT;
BEGIN
 partner:=bzs_private.partner_actor();
 command_actor:='partner:'||partner;
 IF p_seller IS NULL OR p_seller !~ '^[A-Za-z0-9_.:-]{1,128}$' OR
    p_key IS NULL OR p_key !~ '^[A-Za-z0-9_.:-]{1,128}$' OR
    jsonb_typeof(p_body) IS DISTINCT FROM 'object' OR octet_length(p_body::text)>65536 OR
    (p_body-ARRAY['order_id','lines']) <> '{}'::jsonb OR
    jsonb_typeof(p_body->'order_id') IS DISTINCT FROM 'string' OR
    (p_body->>'order_id') !~ '^[A-Za-z0-9_.:-]{1,128}$' OR
    jsonb_typeof(p_body->'lines') IS DISTINCT FROM 'array'
 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_ORDER_LINES'; END IF;
 requested_order:=p_body->>'order_id';
 IF jsonb_array_length(p_body->'lines') NOT BETWEEN 1 AND 100 THEN
 RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_ORDER_LINES'; END IF;
 FOR line IN SELECT value FROM jsonb_array_elements(p_body->'lines') LOOP
   IF jsonb_typeof(line) IS DISTINCT FROM 'object' OR
      (line-ARRAY['catalog_id','quantity','unit_price_paise']) <> '{}'::jsonb OR
      jsonb_typeof(line->'catalog_id') IS DISTINCT FROM 'string' OR
      (line->>'catalog_id') !~ '^[A-Za-z0-9_.:-]{1,128}$' OR
      jsonb_typeof(line->'quantity') IS DISTINCT FROM 'number' OR
      (line->>'quantity') !~ '^[0-9]{1,7}$' OR
      jsonb_typeof(line->'unit_price_paise') IS DISTINCT FROM 'number' OR
      (line->>'unit_price_paise') !~ '^[0-9]{1,11}$'
   THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_ORDER_LINES'; END IF;
   qty:=(line->>'quantity')::integer; price:=(line->>'unit_price_paise')::bigint;
   IF qty NOT BETWEEN 1 AND 1000000 OR price NOT BETWEEN 1 AND 10000000000
   THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_ORDER_LINES'; END IF;
 END LOOP;
 IF (SELECT count(DISTINCT v->>'catalog_id') FROM jsonb_array_elements(p_body->'lines') v)<>jsonb_array_length(p_body->'lines')
 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_ORDER_LINES'; END IF;
 SELECT jsonb_agg(v ORDER BY (v->>'catalog_id') COLLATE "C") INTO lines FROM jsonb_array_elements(p_body->'lines') v;
 payload:=jsonb_build_object('op','reserve','order',requested_order,'lines',lines);
 -- Same tenant lock as seller stock and price commands. No reads for a foreign seller.
 SELECT e.partner_id INTO bound_partner FROM bzs_private.commerce_enrollments e WHERE e.seller_id=p_seller FOR UPDATE;
 IF bound_partner IS DISTINCT FROM partner THEN
 RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='NOT_FOUND_OR_NOT_AUTHORIZED'; END IF;
 SELECT * INTO prior FROM bzs_private.commerce_commands c WHERE c.seller_id=p_seller AND c.actor=command_actor AND c.command_id=p_key;
 IF FOUND THEN
  IF prior.operation_json::jsonb IS DISTINCT FROM payload THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='IDEMPOTENCY_CONFLICT'; END IF;
  RETURN prior.response_json::jsonb;
 END IF;
 IF EXISTS(SELECT 1 FROM bzs_private.commerce_orders o WHERE o.seller_id=p_seller AND o.order_id=requested_order)
 THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='ORDER_ALREADY_EXISTS'; END IF;
 FOR line IN SELECT value FROM jsonb_array_elements(lines) LOOP
  product:=bzs_private.product_projection(p_seller,line->>'catalog_id');
  IF product->>'status'<>'VISIBLE' THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='PRODUCT_NOT_VISIBLE'; END IF;
  IF (product->>'unit_price_paise')::bigint<>(line->>'unit_price_paise')::bigint THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='QUOTE_PRICE_CHANGED'; END IF;
  IF (product->>'available')::integer<(line->>'quantity')::integer THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='INSUFFICIENT_STOCK'; END IF;
  total:=total+(line->>'quantity')::bigint*(line->>'unit_price_paise')::bigint;
  IF total>1000000000000 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='ORDER_TOTAL_TOO_LARGE'; END IF;
 END LOOP;
 stamp:=to_char(current_timestamp AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US')||'+00:00';
 INSERT INTO bzs_private.commerce_orders(seller_id,order_id,partner_id,state,merchandise_total_paise,created_at)
 VALUES(p_seller,requested_order,partner,'RESERVED',total,stamp);
 FOR line IN SELECT value FROM jsonb_array_elements(lines) LOOP
  INSERT INTO bzs_private.commerce_order_lines(seller_id,order_id,catalog_id,quantity,unit_price_paise)
  VALUES(p_seller,requested_order,line->>'catalog_id',(line->>'quantity')::integer,(line->>'unit_price_paise')::bigint);
  UPDATE bzs_private.commerce_products SET reserved=reserved+(line->>'quantity')::integer,revision=revision+1
  WHERE seller_id=p_seller AND catalog_id=line->>'catalog_id';
  product:=bzs_private.product_projection(p_seller,line->>'catalog_id');
  INSERT INTO bzs_private.commerce_outbox(event_id,seller_id,partner_id,kind,entity_id,payload_json,state,created_at)
  VALUES(replace(gen_random_uuid()::text,'-',''),p_seller,partner,'INVENTORY',line->>'catalog_id',
   jsonb_build_object('available',product->'available','revision',product->'revision','external_id',product->'external_id')::text,'PENDING',stamp);
 END LOOP;
 result:=bzs_private.reserved_order_projection(p_seller,requested_order);
 INSERT INTO bzs_private.commerce_commands(seller_id,actor,command_id,fingerprint,operation_json,response_json,created_at)
 VALUES(p_seller,command_actor,p_key,encode(sha256(convert_to(payload::text,'UTF8')),'hex'),payload::text,result::text,stamp);
 RETURN result;
END $$;

CREATE FUNCTION public.bzs_get_reserved_order(p_order TEXT) RETURNS JSONB
LANGUAGE sql SECURITY DEFINER SET search_path = '' AS $$
 SELECT bzs_private.reserved_order_projection(bzs_private.seller_actor(),p_order)
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA bzs_private FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.bzs_reserve_order(TEXT,TEXT,JSONB),public.bzs_get_reserved_order(TEXT) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.bzs_reserve_order(TEXT,TEXT,JSONB),public.bzs_get_reserved_order(TEXT) TO authenticated;
COMMIT;
