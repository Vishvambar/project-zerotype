-- Stage 8: local support ledger. No actual ONDC grievance filing, refunds or payouts.
BEGIN;
CREATE FUNCTION bzs_private.support_projection(p_seller TEXT,p_case TEXT) RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE c bzs_private.support_cases%ROWTYPE; actions JSONB;
BEGIN
 SELECT * INTO c FROM bzs_private.support_cases WHERE seller_id=p_seller AND case_id=p_case;
 IF NOT FOUND OR NOT EXISTS(SELECT 1 FROM bzs_private.commerce_enrollments e WHERE e.seller_id=p_seller AND e.partner_id=c.partner_id)
 THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='SUPPORT_CASE_NOT_FOUND'; END IF;
 SELECT coalesce(jsonb_agg(jsonb_build_object('actor',a.actor,'action',a.action,'note',a.note,'revision',a.revision,'created_at',a.created_at) ORDER BY a.revision),'[]'::jsonb)
 INTO actions FROM bzs_private.support_actions a WHERE a.seller_id=p_seller AND a.case_id=p_case;
 RETURN (to_jsonb(c)-'escalation_requested')||jsonb_build_object('escalation_requested',c.escalation_requested=1,'actions',actions);
END $$;
CREATE FUNCTION bzs_private.support_list(p_seller TEXT) RETURNS JSONB
LANGUAGE sql SECURITY DEFINER SET search_path='' AS $$
 SELECT coalesce(jsonb_agg((to_jsonb(c)-'escalation_requested')||jsonb_build_object('escalation_requested',c.escalation_requested=1) ORDER BY c.updated_at DESC,c.case_id COLLATE "C"),'[]'::jsonb)
 FROM (SELECT s.* FROM bzs_private.support_cases s JOIN bzs_private.commerce_enrollments e ON e.seller_id=s.seller_id AND e.partner_id=s.partner_id WHERE s.seller_id=p_seller ORDER BY s.updated_at DESC,s.case_id COLLATE "C" LIMIT 100) c
$$;

CREATE FUNCTION bzs_private.support_command(p_seller TEXT,p_partner TEXT,p_is_partner BOOLEAN,p_case TEXT,p_key TEXT,p_body JSONB)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE assigned TEXT; command_actor TEXT; payload JSONB; prior bzs_private.support_commands%ROWTYPE; op TEXT;
 case_ref TEXT; order_ref TEXT; catalog_ref TEXT; category_name TEXT; summary_text TEXT;
 expected BIGINT; note_text TEXT; ref TEXT; current_case JSONB; new_state TEXT; escalated BOOLEAN; network_ref TEXT; stamp TEXT; result JSONB;
BEGIN
 IF p_key IS NULL OR p_key !~ '^[A-Za-z0-9_.:-]{1,128}$' OR
 jsonb_typeof(p_body) IS DISTINCT FROM 'object' OR octet_length(p_body::text)>8192 OR
 (p_case IS NOT NULL AND p_case !~ '^[A-Za-z0-9_.:-]{1,128}$')
 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_SUPPORT_REQUEST'; END IF;
 command_actor:=CASE WHEN p_is_partner THEN 'partner' ELSE 'seller' END;
 IF p_case IS NULL AND NOT p_is_partner THEN
  IF (p_body-ARRAY['category','summary','order_id','catalog_id'])<>'{}'::jsonb OR
     jsonb_typeof(p_body->'category') IS DISTINCT FROM 'string' OR (p_body->>'category') NOT IN ('listing','stock','pickup','return','settlement','technical','other') OR
     jsonb_typeof(p_body->'summary') IS DISTINCT FROM 'string' OR length(btrim(p_body->>'summary')) NOT BETWEEN 1 AND 500
  THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_SUPPORT_REQUEST'; END IF;
  category_name:=p_body->>'category';summary_text:=btrim(p_body->>'summary');order_ref:=p_body->>'order_id';catalog_ref:=p_body->>'catalog_id';
  IF (order_ref IS NOT NULL AND (jsonb_typeof(p_body->'order_id') IS DISTINCT FROM 'string' OR order_ref !~ '^[A-Za-z0-9_.:-]{1,128}$')) OR
     (catalog_ref IS NOT NULL AND (jsonb_typeof(p_body->'catalog_id') IS DISTINCT FROM 'string' OR catalog_ref !~ '^[A-Za-z0-9_.:-]{1,128}$')) OR
     (order_ref IS NOT NULL AND catalog_ref IS NOT NULL)
  THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_SUPPORT_REQUEST'; END IF;
  payload:=jsonb_build_object('op','open','category',category_name,'summary',summary_text,'order',order_ref,'catalog',catalog_ref);
 ELSIF p_case IS NOT NULL THEN
  IF (p_body-ARRAY['expected_revision','action','note','reference'])<>'{}'::jsonb OR (NOT p_is_partner AND p_body ? 'reference') OR jsonb_typeof(p_body->'action') IS DISTINCT FROM 'string' OR
    jsonb_typeof(p_body->'expected_revision') IS DISTINCT FROM 'number' OR (p_body->>'expected_revision') !~ '^[0-9]{1,13}$'
  THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_SUPPORT_REQUEST'; END IF;
  op:=p_body->>'action'; expected:=(p_body->>'expected_revision')::bigint;
  IF expected>1000000000000 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_SUPPORT_REQUEST'; END IF;
  IF p_body ? 'note' AND p_body->'note'<>'null'::jsonb THEN
   IF jsonb_typeof(p_body->'note') IS DISTINCT FROM 'string' OR length(btrim(p_body->>'note')) NOT BETWEEN 1 AND 1000
   THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_SUPPORT_NOTE'; END IF;
   note_text:=btrim(p_body->>'note');
  END IF;
  ref:=p_body->>'reference';
  IF ref IS NOT NULL AND (NOT p_is_partner OR op<>'link_partner_reference' OR jsonb_typeof(p_body->'reference') IS DISTINCT FROM 'string' OR ref !~ '^[A-Za-z0-9_.:-]{1,128}$')
  THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_SUPPORT_REFERENCE'; END IF;
  payload:=jsonb_build_object('op',op,'case',p_case,'expected',expected,'note',note_text,'reference',ref);
 ELSE RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='NOT_FOUND_OR_NOT_AUTHORIZED';
 END IF;
 SELECT e.partner_id INTO assigned FROM bzs_private.commerce_enrollments e WHERE e.seller_id=p_seller FOR UPDATE;
 IF assigned IS NULL OR (p_is_partner AND assigned IS DISTINCT FROM p_partner)
 THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='NOT_FOUND_OR_NOT_AUTHORIZED'; END IF;
 SELECT * INTO prior FROM bzs_private.support_commands c WHERE c.seller_id=p_seller AND c.actor=command_actor AND c.command_id=p_key;
 -- Support ledger originally stores only the canonical fingerprint; here JSONB
 -- text is canonicalized server-side; no caller selects its digest.
 IF FOUND THEN
  IF prior.fingerprint<>encode(sha256(convert_to(payload::text,'UTF8')),'hex') THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='IDEMPOTENCY_CONFLICT'; END IF;
  RETURN prior.response_json::jsonb;
 END IF;
 stamp:=bzs_private.utc_stamp();
 IF p_case IS NULL THEN
  IF order_ref IS NOT NULL THEN PERFORM bzs_private.order_projection(p_seller,order_ref); END IF;
  IF catalog_ref IS NOT NULL THEN PERFORM bzs_private.product_projection(p_seller,catalog_ref); END IF;
  case_ref:=gen_random_uuid()::text;
  INSERT INTO bzs_private.support_cases(seller_id,case_id,partner_id,category,summary,order_id,catalog_id,state,created_at,updated_at)
  VALUES(p_seller,case_ref,assigned,category_name,summary_text,order_ref,catalog_ref,'OPEN',stamp,stamp);
  INSERT INTO bzs_private.support_actions(action_id,seller_id,case_id,actor,action,note,revision,created_at)
  VALUES(gen_random_uuid()::text,p_seller,case_ref,'seller','opened',NULL,1,stamp);
 ELSE
  case_ref:=p_case;current_case:=bzs_private.support_projection(p_seller,case_ref);
  IF (current_case->>'revision')::bigint<>expected THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='STALE_REVISION'; END IF;
  new_state:=current_case->>'state';escalated:=(current_case->>'escalation_requested')::boolean;network_ref:=current_case->>'partner_reported_reference';
  IF new_state='CLOSED' THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='SUPPORT_CASE_CLOSED'; END IF;
  IF p_is_partner THEN
   IF op='acknowledge' AND new_state='OPEN' THEN new_state:='IN_REVIEW';
   ELSIF op='request_info' AND new_state IN ('OPEN','IN_REVIEW','PROPOSED') AND note_text IS NOT NULL THEN new_state:='WAITING_SELLER';
   ELSIF op='propose_resolution' AND new_state IN ('OPEN','IN_REVIEW','WAITING_SELLER') AND note_text IS NOT NULL THEN new_state:='PROPOSED';
   ELSIF op='respond' AND note_text IS NOT NULL THEN new_state:='IN_REVIEW';
   ELSIF op='link_partner_reference' AND ref IS NOT NULL AND (current_case->>'order_id' IS NOT NULL OR current_case->>'catalog_id' IS NOT NULL)
      AND (network_ref IS NULL OR network_ref=ref) THEN network_ref:=ref;
   ELSE RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='INVALID_SUPPORT_TRANSITION'; END IF;
  ELSE
   IF op='provide_info' AND note_text IS NOT NULL THEN new_state:='IN_REVIEW';
   ELSIF op='accept_resolution' AND new_state='PROPOSED' THEN new_state:='CLOSED';
   ELSIF op='reject_resolution' AND new_state='PROPOSED' AND note_text IS NOT NULL THEN new_state:='IN_REVIEW';
   ELSIF op='request_escalation' AND note_text IS NOT NULL THEN escalated:=true;new_state:='IN_REVIEW';
   ELSE RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='INVALID_SUPPORT_TRANSITION'; END IF;
  END IF;
  UPDATE bzs_private.support_cases SET state=new_state,escalation_requested=CASE WHEN escalated THEN 1 ELSE 0 END,
   partner_reported_reference=network_ref,revision=expected+1,updated_at=stamp WHERE seller_id=p_seller AND case_id=case_ref;
  INSERT INTO bzs_private.support_actions(action_id,seller_id,case_id,actor,action,note,revision,created_at)
  VALUES(gen_random_uuid()::text,p_seller,case_ref,command_actor,op,note_text,expected+1,stamp);
 END IF;
 result:=bzs_private.support_projection(p_seller,case_ref);
 INSERT INTO bzs_private.support_commands(seller_id,actor,command_id,fingerprint,response_json)
 VALUES(p_seller,command_actor,p_key,encode(sha256(convert_to(payload::text,'UTF8')),'hex'),result::text);
 RETURN result;
END $$;
CREATE FUNCTION public.bzs_support_list() RETURNS JSONB LANGUAGE sql SECURITY DEFINER SET search_path='' AS $$
 SELECT bzs_private.support_list(bzs_private.seller_actor())
$$;
CREATE FUNCTION public.bzs_support_get(p_case TEXT) RETURNS JSONB LANGUAGE sql SECURITY DEFINER SET search_path='' AS $$
 SELECT bzs_private.support_projection(bzs_private.seller_actor(),p_case)
$$;
CREATE FUNCTION public.bzs_support_open(p_key TEXT,p_body JSONB) RETURNS JSONB LANGUAGE sql SECURITY DEFINER SET search_path='' AS $$
 SELECT bzs_private.support_command(bzs_private.seller_actor(),NULL,false,NULL,p_key,p_body)
$$;
CREATE FUNCTION public.bzs_support_action(p_case TEXT,p_key TEXT,p_body JSONB) RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN
 IF p_case IS NULL THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_SUPPORT_REQUEST'; END IF;
 RETURN bzs_private.support_command(bzs_private.seller_actor(),NULL,false,p_case,p_key,p_body);
END $$;
CREATE FUNCTION public.bzs_partner_support_list(p_seller TEXT) RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN PERFORM bzs_private.require_partner(p_seller,bzs_private.partner_actor());RETURN bzs_private.support_list(p_seller);END $$;
CREATE FUNCTION public.bzs_partner_support_get(p_seller TEXT,p_case TEXT) RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN PERFORM bzs_private.require_partner(p_seller,bzs_private.partner_actor());RETURN bzs_private.support_projection(p_seller,p_case);END $$;
CREATE FUNCTION public.bzs_partner_support_action(p_seller TEXT,p_case TEXT,p_key TEXT,p_body JSONB) RETURNS JSONB LANGUAGE sql SECURITY DEFINER SET search_path='' AS $$
 SELECT bzs_private.support_command(p_seller,bzs_private.partner_actor(),true,p_case,p_key,p_body)
$$;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA bzs_private FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.bzs_support_list(),public.bzs_support_get(TEXT),public.bzs_support_open(TEXT,JSONB),public.bzs_support_action(TEXT,TEXT,JSONB),public.bzs_partner_support_list(TEXT),public.bzs_partner_support_get(TEXT,TEXT),public.bzs_partner_support_action(TEXT,TEXT,TEXT,JSONB) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.bzs_support_list(),public.bzs_support_get(TEXT),public.bzs_support_open(TEXT,JSONB),public.bzs_support_action(TEXT,TEXT,JSONB),public.bzs_partner_support_list(TEXT),public.bzs_partner_support_get(TEXT,TEXT),public.bzs_partner_support_action(TEXT,TEXT,TEXT,JSONB) TO authenticated;
COMMIT;
