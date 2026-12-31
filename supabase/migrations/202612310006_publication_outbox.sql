-- Stage 6: seller publication intent, partner reconciliation and bounded outbox.
-- This ledger cannot actually publish an ONDC listing or confirm buyer discoverability.
BEGIN;
CREATE FUNCTION bzs_private.require_partner(p_seller TEXT,p_partner TEXT) RETURNS VOID
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN
 IF p_partner IS NULL OR NOT EXISTS(SELECT 1 FROM bzs_private.commerce_enrollments e WHERE e.seller_id=p_seller AND e.partner_id=p_partner)
 THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='NOT_FOUND_OR_NOT_AUTHORIZED'; END IF;
END $$;

CREATE FUNCTION bzs_private.public_product(p_seller TEXT,p_catalog TEXT) RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE p JSONB; result JSONB;
BEGIN
 p:=bzs_private.product_projection(p_seller,p_catalog);
 IF p->>'status' NOT IN ('SUBMISSION_PENDING','SUBMISSION_ACCEPTED','VISIBLE','UNLIST_PENDING')
 THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='PRODUCT_NOT_AUTHORIZED'; END IF;
 SELECT jsonb_object_agg(k,p->k) INTO result FROM unnest(ARRAY['seller_id','catalog_id','name','description','category','domain_code','materials','dimensions','primary_color','unit_price_paise','available','reserved','status','revision','external_id','prepared_asset']) k;
 RETURN result;
END $$;

CREATE FUNCTION bzs_private.publication_command(p_seller TEXT,p_partner TEXT,p_is_partner BOOLEAN,
 p_catalog TEXT,p_key TEXT,p_action TEXT,p_body JSONB) RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE assigned TEXT; command_actor TEXT; product JSONB; updated JSONB; payload JSONB; result JSONB; scope JSONB;
 prior bzs_private.commerce_commands%ROWTYPE; existing bzs_private.commerce_outbox%ROWTYPE;
 expected BIGINT; visible BOOLEAN; outcome TEXT; external_ref TEXT; event_ref TEXT; event_kind TEXT; new_state TEXT;
BEGIN
 IF p_catalog IS NULL OR p_catalog !~ '^[A-Za-z0-9_.:-]{1,128}$' OR p_key IS NULL OR p_key !~ '^[A-Za-z0-9_.:-]{1,128}$' OR
 jsonb_typeof(p_body) IS DISTINCT FROM 'object' OR octet_length(p_body::text)>4096
 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_COMMAND'; END IF;
 IF p_action='request' AND NOT p_is_partner THEN
  IF (p_body-ARRAY['expected_revision','visible'])<>'{}'::jsonb OR jsonb_typeof(p_body->'visible') IS DISTINCT FROM 'boolean' OR
  jsonb_typeof(p_body->'expected_revision') IS DISTINCT FROM 'number' OR (p_body->>'expected_revision') !~ '^[0-9]{1,13}$'
  THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_COMMAND'; END IF;
  expected:=(p_body->>'expected_revision')::bigint;
  IF expected>1000000000000 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_COMMAND'; END IF;
  visible:=(p_body->>'visible')::boolean;
  payload:=jsonb_build_object('op','visibility','catalog',p_catalog,'expected',expected,'visible',visible);
 ELSIF p_action='result' AND p_is_partner THEN
  IF (p_body-ARRAY['event_id','visible','outcome','external_id'])<>'{}'::jsonb OR jsonb_typeof(p_body->'visible') IS DISTINCT FROM 'boolean' OR
     jsonb_typeof(p_body->'event_id') IS DISTINCT FROM 'string' OR (p_body->>'event_id') !~ '^[A-Za-z0-9_.:-]{1,128}$' OR jsonb_typeof(p_body->'outcome') IS DISTINCT FROM 'string'
  THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_COMMAND'; END IF;
  IF p_body ? 'external_id' AND p_body->'external_id'<>'null'::jsonb AND
     (jsonb_typeof(p_body->'external_id') IS DISTINCT FROM 'string' OR (p_body->>'external_id') !~ '^[A-Za-z0-9_.:-]{1,128}$')
  THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_COMMAND'; END IF;
  visible:=(p_body->>'visible')::boolean;outcome:=p_body->>'outcome';external_ref:=p_body->>'external_id';event_ref:=p_body->>'event_id';
  payload:=jsonb_build_object('op','visibility_result','catalog',p_catalog,'event',event_ref,'visible',visible,'outcome',outcome,'external',external_ref);
 ELSIF p_action='ack' AND p_is_partner THEN
  IF p_body<>'{}'::jsonb THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_COMMAND'; END IF;
  event_ref:=p_catalog;payload:=jsonb_build_object('op','ack','event',event_ref);
 ELSE RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='NOT_FOUND_OR_NOT_AUTHORIZED'; END IF;
 command_actor:=CASE WHEN p_is_partner THEN 'partner:'||p_partner ELSE 'seller:'||p_seller END;
 SELECT e.partner_id INTO assigned FROM bzs_private.commerce_enrollments e WHERE e.seller_id=p_seller FOR UPDATE;
 IF assigned IS NULL OR (p_is_partner AND assigned IS DISTINCT FROM p_partner)
 THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='NOT_FOUND_OR_NOT_AUTHORIZED'; END IF;
 SELECT * INTO prior FROM bzs_private.commerce_commands c WHERE c.seller_id=p_seller AND c.actor=command_actor AND c.command_id=p_key;
 IF FOUND THEN
  IF prior.operation_json::jsonb IS DISTINCT FROM payload THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='IDEMPOTENCY_CONFLICT'; END IF;
  RETURN prior.response_json::jsonb;
 END IF;
 IF p_action='ack' THEN
  SELECT * INTO existing FROM bzs_private.commerce_outbox e WHERE e.seller_id=p_seller AND e.partner_id=assigned AND e.event_id=event_ref;
  IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='EVENT_NOT_FOUND'; END IF;
  IF existing.kind IN ('PUBLISH','UNLIST') THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='VISIBILITY_RESULT_REQUIRED'; END IF;
  IF existing.state<>'PENDING' THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='EVENT_NOT_PENDING'; END IF;
  UPDATE bzs_private.commerce_outbox SET state='ACKNOWLEDGED' WHERE event_id=event_ref;
  result:=jsonb_build_object('event_id',event_ref,'state','ACKNOWLEDGED');
 ELSE
  product:=bzs_private.product_projection(p_seller,p_catalog);
  IF p_action='request' THEN
   IF (product->>'revision')::bigint<>expected THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='STALE_REVISION'; END IF;
   IF visible THEN
    IF product->>'status' NOT IN ('LOCAL_APPROVED','REJECTED','UNLISTED') OR (product->>'available')::integer<=0
    THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='NOT_PUBLISHABLE'; END IF;
    -- Temporary staging bytes only: verify exact approved receipt hash and file hash.
    IF NOT EXISTS(SELECT 1 FROM bzs_private.commerce_assets a JOIN bzs_private.commerce_products cp ON cp.seller_id=a.seller_id AND cp.catalog_id=a.catalog_id
     WHERE a.seller_id=p_seller AND a.catalog_id=p_catalog AND nullif(cp.receipt_json::jsonb->>'studio_image_url','') IS NOT NULL
     AND a.receipt_hash=product->>'receipt_hash' AND a.sha256=encode(sha256(a.data),'hex'))
    THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='PREPARED_MEDIA_REQUIRED'; END IF;
    new_state:='SUBMISSION_PENDING';event_kind:='PUBLISH';
   ELSE
    IF product->>'status'<>'VISIBLE' THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='NOT_VISIBLE'; END IF;
    new_state:='UNLIST_PENDING';event_kind:='UNLIST';
   END IF;
   UPDATE bzs_private.commerce_products SET status=new_state,revision=revision+1 WHERE seller_id=p_seller AND catalog_id=p_catalog;
   updated:=bzs_private.product_projection(p_seller,p_catalog);
   SELECT jsonb_object_agg(k,updated->k) INTO scope FROM unnest(ARRAY['catalog_id','name','description','category','domain_code','materials','dimensions','primary_color','unit_price_paise','available','status','revision','external_id','prepared_asset']) k;
   event_ref:=replace(gen_random_uuid()::text,'-','');
   INSERT INTO bzs_private.commerce_outbox(event_id,seller_id,partner_id,kind,entity_id,payload_json,state,created_at)
   VALUES(event_ref,p_seller,assigned,event_kind,p_catalog,scope::text,'PENDING',bzs_private.utc_stamp());
   result:=jsonb_build_object('product',updated,'event_id',event_ref);
  ELSE
   event_kind:=CASE WHEN visible THEN 'PUBLISH' ELSE 'UNLIST' END;
   SELECT * INTO existing FROM bzs_private.commerce_outbox e WHERE e.seller_id=p_seller AND e.partner_id=assigned AND e.event_id=event_ref AND e.kind=event_kind AND e.entity_id=p_catalog AND e.state='PENDING';
   IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='EVENT_NOT_PENDING'; END IF;
   IF visible AND product->>'status' NOT IN ('SUBMISSION_PENDING','SUBMISSION_ACCEPTED') OR NOT visible AND product->>'status'<>'UNLIST_PENDING'
   THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='PUBLICATION_STATE_CONFLICT'; END IF;
   IF visible THEN
    IF outcome NOT IN ('ACCEPTED','VISIBLE','REJECTED') THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_VISIBILITY_OUTCOME'; END IF;
    IF outcome IN ('ACCEPTED','VISIBLE') AND external_ref IS NULL THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='EXTERNAL_ID_REQUIRED'; END IF;
    IF outcome='REJECTED' AND external_ref IS NOT NULL THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='UNEXPECTED_EXTERNAL_ID'; END IF;
    IF product->>'external_id' IS NOT NULL AND external_ref IS NOT NULL AND product->>'external_id'<>external_ref
    THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='EXTERNAL_ID_CONFLICT'; END IF;
    IF outcome='ACCEPTED' AND product->>'status'='SUBMISSION_ACCEPTED' THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='PUBLICATION_ALREADY_ACCEPTED'; END IF;
    new_state:=CASE WHEN outcome='ACCEPTED' THEN 'SUBMISSION_ACCEPTED' ELSE outcome END;
    external_ref:=coalesce(external_ref,product->>'external_id');
   ELSE
    IF outcome NOT IN ('UNLISTED','REJECTED') OR external_ref IS NOT NULL THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_VISIBILITY_OUTCOME'; END IF;
    new_state:=CASE WHEN outcome='UNLISTED' THEN 'UNLISTED' ELSE 'VISIBLE' END;external_ref:=product->>'external_id';
   END IF;
   BEGIN
    UPDATE bzs_private.commerce_products SET status=new_state,external_id=external_ref,revision=revision+1 WHERE seller_id=p_seller AND catalog_id=p_catalog;
   EXCEPTION WHEN unique_violation THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='EXTERNAL_ID_CONFLICT'; END;
   IF outcome<>'ACCEPTED' THEN UPDATE bzs_private.commerce_outbox SET state=CASE WHEN outcome='REJECTED' THEN 'REJECTED' ELSE 'ACKNOWLEDGED' END WHERE event_id=event_ref; END IF;
   result:=bzs_private.product_projection(p_seller,p_catalog);
  END IF;
 END IF;
 INSERT INTO bzs_private.commerce_commands(seller_id,actor,command_id,fingerprint,operation_json,response_json,created_at)
 VALUES(p_seller,command_actor,p_key,encode(sha256(convert_to(payload::text,'UTF8')),'hex'),payload::text,result::text,bzs_private.utc_stamp());
 RETURN result;
END $$;
CREATE FUNCTION public.bzs_visibility_request(p_catalog TEXT,p_key TEXT,p_body JSONB) RETURNS JSONB LANGUAGE sql SECURITY DEFINER SET search_path='' AS $$
 SELECT bzs_private.publication_command(bzs_private.seller_actor(),NULL,false,p_catalog,p_key,'request',p_body)
$$;
CREATE FUNCTION public.bzs_visibility_result(p_seller TEXT,p_catalog TEXT,p_key TEXT,p_body JSONB) RETURNS JSONB LANGUAGE sql SECURITY DEFINER SET search_path='' AS $$
 SELECT bzs_private.publication_command(p_seller,bzs_private.partner_actor(),true,p_catalog,p_key,'result',p_body)
$$;
CREATE FUNCTION public.bzs_ack_event(p_seller TEXT,p_event TEXT,p_key TEXT) RETURNS JSONB LANGUAGE sql SECURITY DEFINER SET search_path='' AS $$
 SELECT bzs_private.publication_command(p_seller,bzs_private.partner_actor(),true,p_event,p_key,'ack','{}'::jsonb)
$$;

CREATE FUNCTION public.bzs_partner_product(p_seller TEXT,p_catalog TEXT) RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN
 PERFORM bzs_private.require_partner(p_seller,bzs_private.partner_actor());RETURN bzs_private.public_product(p_seller,p_catalog);
END $$;
CREATE FUNCTION public.bzs_partner_order(p_seller TEXT,p_order TEXT) RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN
 PERFORM bzs_private.require_partner(p_seller,bzs_private.partner_actor());RETURN bzs_private.order_projection(p_seller,p_order);
END $$;
CREATE FUNCTION public.bzs_partner_records(p_seller TEXT,p_kind TEXT,p_after TEXT DEFAULT NULL,p_limit INTEGER DEFAULT 50)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE partner_actor_id TEXT; records JSONB; ids TEXT[]; i TEXT; page TEXT[];
BEGIN
 partner_actor_id:=bzs_private.partner_actor();PERFORM bzs_private.require_partner(p_seller,partner_actor_id);
 IF p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 100 OR (p_after IS NOT NULL AND p_after !~ '^[A-Za-z0-9_.:-]{1,128}$')
 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_PAGE_LIMIT'; END IF;
 IF p_kind='catalogue' THEN
  SELECT array_agg(catalog_id ORDER BY catalog_id COLLATE "C") INTO ids FROM (
   SELECT catalog_id FROM bzs_private.commerce_products p WHERE p.seller_id=p_seller AND p.partner_id=partner_actor_id
    AND p.catalog_id COLLATE "C">coalesce(p_after,'') COLLATE "C" AND p.status IN ('SUBMISSION_PENDING','SUBMISSION_ACCEPTED','VISIBLE','UNLIST_PENDING')
   ORDER BY p.catalog_id COLLATE "C" LIMIT p_limit+1) page_rows;
 ELSIF p_kind='orders' THEN
  SELECT array_agg(order_id ORDER BY order_id COLLATE "C") INTO ids FROM (
   SELECT order_id FROM bzs_private.commerce_orders o WHERE o.seller_id=p_seller AND o.partner_id=partner_actor_id
    AND o.order_id COLLATE "C">coalesce(p_after,'') COLLATE "C" ORDER BY o.order_id COLLATE "C" LIMIT p_limit+1) page_rows;
 ELSE RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_PARTNER_RECORD_KIND'; END IF;
 ids:=coalesce(ids,ARRAY[]::text[]);page:=ids[1:p_limit];records:='[]'::jsonb;
 FOREACH i IN ARRAY page LOOP records:=records||jsonb_build_array(CASE WHEN p_kind='catalogue' THEN bzs_private.public_product(p_seller,i) ELSE bzs_private.order_projection(p_seller,i) END); END LOOP;
 RETURN jsonb_build_object('seller_id',p_seller,'records',records,'next_after',CASE WHEN cardinality(ids)>p_limit THEN page[p_limit] END);
END $$;
CREATE FUNCTION public.bzs_partner_events(p_seller TEXT,p_after TEXT DEFAULT NULL,p_limit INTEGER DEFAULT 100)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE partner_actor_id TEXT; cursor_position BIGINT:=0; results JSONB; next_cursor TEXT; count_rows INTEGER;
BEGIN
 partner_actor_id:=bzs_private.partner_actor();PERFORM bzs_private.require_partner(p_seller,partner_actor_id);
 IF p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 100 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_EVENT_PAGE_SIZE'; END IF;
 IF p_after IS NOT NULL THEN
  SELECT event_seq INTO cursor_position FROM bzs_private.commerce_outbox e WHERE e.seller_id=p_seller AND e.partner_id=partner_actor_id AND e.event_id=p_after;
  IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='EVENT_CURSOR_NOT_FOUND'; END IF;
 END IF;
 WITH selected AS (
  SELECT e.*,row_number() OVER (ORDER BY e.event_seq) AS page_row FROM bzs_private.commerce_outbox e
  WHERE e.seller_id=p_seller AND e.partner_id=partner_actor_id AND e.state='PENDING' AND e.event_seq>cursor_position
  ORDER BY e.event_seq LIMIT p_limit+1
 )
 SELECT coalesce(jsonb_agg((to_jsonb(selected)-ARRAY['event_seq','page_row','payload_json'])||jsonb_build_object('payload',payload_json::jsonb) ORDER BY event_seq) FILTER(WHERE page_row<=p_limit),'[]'::jsonb),
  max(event_id) FILTER(WHERE page_row=p_limit),count(*) INTO results,next_cursor,count_rows FROM selected;
 RETURN jsonb_build_object('items',results,'next_cursor',CASE WHEN count_rows>p_limit THEN next_cursor END);
END $$;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA bzs_private FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.bzs_visibility_request(TEXT,TEXT,JSONB),public.bzs_visibility_result(TEXT,TEXT,TEXT,JSONB),public.bzs_ack_event(TEXT,TEXT,TEXT),public.bzs_partner_product(TEXT,TEXT),public.bzs_partner_order(TEXT,TEXT),public.bzs_partner_records(TEXT,TEXT,TEXT,INTEGER),public.bzs_partner_events(TEXT,TEXT,INTEGER) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.bzs_visibility_request(TEXT,TEXT,JSONB),public.bzs_visibility_result(TEXT,TEXT,TEXT,JSONB),public.bzs_ack_event(TEXT,TEXT,TEXT),public.bzs_partner_product(TEXT,TEXT),public.bzs_partner_order(TEXT,TEXT),public.bzs_partner_records(TEXT,TEXT,TEXT,INTEGER),public.bzs_partner_events(TEXT,TEXT,INTEGER) TO authenticated;
COMMIT;
