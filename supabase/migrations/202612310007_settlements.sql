-- Stage 7: immutable partner-reported itemized statements; no money movement.
BEGIN;
CREATE FUNCTION bzs_private.statement_projection(p_seller TEXT,p_order TEXT,p_revision BIGINT)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE s bzs_private.commerce_statements%ROWTYPE; current_order JSONB;
BEGIN
 SELECT * INTO s FROM bzs_private.commerce_statements WHERE seller_id=p_seller AND order_id=p_order AND statement_revision=p_revision;
 IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='STATEMENT_NOT_FOUND'; END IF;
 IF NOT EXISTS(SELECT 1 FROM bzs_private.commerce_enrollments e WHERE e.seller_id=p_seller AND e.partner_id=s.partner_id)
 THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='PARTNER_REASSIGNMENT_REQUIRED'; END IF;
 current_order:=bzs_private.order_projection(p_seller,p_order);
 RETURN (to_jsonb(s)-'lines_json')||jsonb_build_object('lines',s.lines_json::jsonb,
 'variance_paise',s.reported_payout_paise-s.expected_net_paise,'currency','INR',
 'order_revision_current',current_order->'revision','order_changed_since_report',(current_order->>'revision')::bigint<>s.order_revision_at_report);
END $$;
CREATE FUNCTION bzs_private.statement_history(p_seller TEXT,p_order TEXT)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE result JSONB;
BEGIN
 PERFORM bzs_private.order_projection(p_seller,p_order);
 SELECT coalesce(jsonb_agg(bzs_private.statement_projection(p_seller,p_order,s.statement_revision) ORDER BY s.statement_revision),'[]'::jsonb)
 INTO result FROM bzs_private.commerce_statements s WHERE s.seller_id=p_seller AND s.order_id=p_order;
 RETURN result;
END $$;
CREATE FUNCTION public.bzs_earnings() RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE seller TEXT; result JSONB;
BEGIN
 seller:=bzs_private.seller_actor();
 SELECT coalesce(jsonb_agg(bzs_private.statement_projection(seller,latest.order_id,latest.revision) ORDER BY latest.order_id COLLATE "C"),'[]'::jsonb)
 INTO result FROM (SELECT order_id,max(statement_revision) AS revision FROM bzs_private.commerce_statements s WHERE s.seller_id=seller GROUP BY order_id) latest;
 RETURN result;
END $$;
CREATE FUNCTION public.bzs_seller_statements(p_order TEXT) RETURNS JSONB LANGUAGE sql SECURITY DEFINER SET search_path='' AS $$
 SELECT bzs_private.statement_history(bzs_private.seller_actor(),p_order)
$$;
CREATE FUNCTION public.bzs_partner_statements(p_seller TEXT,p_order TEXT) RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN
 PERFORM bzs_private.require_partner(p_seller,bzs_private.partner_actor());RETURN bzs_private.statement_history(p_seller,p_order);
END $$;
CREATE FUNCTION public.bzs_report_statement(p_seller TEXT,p_order TEXT,p_key TEXT,p_body JSONB)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE partner TEXT; assigned TEXT; command_actor TEXT; input_ref TEXT; expected BIGINT; latest BIGINT; lines JSONB; line JSONB;
 payout BIGINT; payment_ref TEXT; amount BIGINT; total BIGINT:=0; merchandise BIGINT; merchandise_count INTEGER:=0;
 current_order JSONB; payload JSONB; result JSONB; new_status TEXT; prior bzs_private.commerce_commands%ROWTYPE;
BEGIN
 partner:=bzs_private.partner_actor();command_actor:='partner:'||partner;
 IF p_order IS NULL OR p_order !~ '^[A-Za-z0-9_.:-]{1,128}$' OR p_key IS NULL OR p_key !~ '^[A-Za-z0-9_.:-]{1,128}$' OR
 jsonb_typeof(p_body) IS DISTINCT FROM 'object' OR octet_length(p_body::text)>65536 OR
 (p_body-ARRAY['statement_ref','expected_statement_revision','lines','reported_payout_paise','payout_ref'])<>'{}'::jsonb OR
 jsonb_typeof(p_body->'statement_ref') IS DISTINCT FROM 'string' OR (p_body->>'statement_ref') !~ '^[A-Za-z0-9_.:-]{1,128}$' OR
 jsonb_typeof(p_body->'expected_statement_revision') IS DISTINCT FROM 'number' OR (p_body->>'expected_statement_revision') !~ '^[0-9]{1,13}$' OR
 jsonb_typeof(p_body->'lines') IS DISTINCT FROM 'array'
 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_COMMAND'; END IF;
 input_ref:=p_body->>'statement_ref';expected:=(p_body->>'expected_statement_revision')::bigint;
 IF expected>1000000000000 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_COMMAND'; END IF;
 IF p_body ? 'reported_payout_paise' AND p_body->'reported_payout_paise'<>'null'::jsonb THEN
  IF jsonb_typeof(p_body->'reported_payout_paise') IS DISTINCT FROM 'number' OR (p_body->>'reported_payout_paise') !~ '^-?[0-9]{1,13}$'
  THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_PAYOUT_AMOUNT'; END IF;
  payout:=(p_body->>'reported_payout_paise')::bigint;
  IF abs(payout)>1000000000000 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_PAYOUT_AMOUNT'; END IF;
 END IF;
 IF p_body ? 'payout_ref' AND p_body->'payout_ref'<>'null'::jsonb THEN
  IF jsonb_typeof(p_body->'payout_ref') IS DISTINCT FROM 'string' OR (p_body->>'payout_ref') !~ '^[A-Za-z0-9_.:-]{1,128}$'
  THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='PAYOUT_REFERENCE_REQUIRED'; END IF;
  payment_ref:=p_body->>'payout_ref';
 END IF;
 IF (payout IS NULL)<>(payment_ref IS NULL) THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='PAYOUT_REFERENCE_REQUIRED'; END IF;
 IF jsonb_array_length(p_body->'lines') NOT BETWEEN 1 AND 100 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_STATEMENT_LINES'; END IF;
 FOR line IN SELECT value FROM jsonb_array_elements(p_body->'lines') LOOP
  IF jsonb_typeof(line) IS DISTINCT FROM 'object' OR (line-ARRAY['reference','kind','amount_paise'])<>'{}'::jsonb OR
  jsonb_typeof(line->'reference') IS DISTINCT FROM 'string' OR (line->>'reference') !~ '^[A-Za-z0-9_.:-]{1,128}$' OR
  jsonb_typeof(line->'kind') IS DISTINCT FROM 'string' OR (line->>'kind') NOT IN ('MERCHANDISE','FEE','TAX','LOGISTICS','REFUND','REVERSAL','ADJUSTMENT','CREDIT') OR
  jsonb_typeof(line->'amount_paise') IS DISTINCT FROM 'number' OR (line->>'amount_paise') !~ '^-?[0-9]{1,13}$'
  THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_STATEMENT_LINES'; END IF;
  amount:=(line->>'amount_paise')::bigint;
  IF abs(amount)>1000000000000 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_STATEMENT_LINES'; END IF;
  total:=total+amount;
  IF line->>'kind'='MERCHANDISE' THEN merchandise:=amount;merchandise_count:=merchandise_count+1; END IF;
 END LOOP;
 IF (SELECT count(DISTINCT v->>'reference') FROM jsonb_array_elements(p_body->'lines') v)<>jsonb_array_length(p_body->'lines')
 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_STATEMENT_LINES'; END IF;
 SELECT jsonb_agg(v ORDER BY (v->>'reference') COLLATE "C") INTO lines FROM jsonb_array_elements(p_body->'lines') v;
 payload:=jsonb_build_object('op','statement','order',p_order,'ref',input_ref,'expected',expected,'lines',lines,'reported_payout_paise',payout,'payout_ref',payment_ref);
 SELECT e.partner_id INTO assigned FROM bzs_private.commerce_enrollments e WHERE e.seller_id=p_seller FOR UPDATE;
 IF assigned IS DISTINCT FROM partner THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='NOT_FOUND_OR_NOT_AUTHORIZED'; END IF;
 SELECT * INTO prior FROM bzs_private.commerce_commands c WHERE c.seller_id=p_seller AND c.actor=command_actor AND c.command_id=p_key;
 IF FOUND THEN
  IF prior.operation_json::jsonb IS DISTINCT FROM payload THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='IDEMPOTENCY_CONFLICT'; END IF;
  RETURN prior.response_json::jsonb;
 END IF;
 current_order:=bzs_private.order_projection(p_seller,p_order);
 IF current_order->>'state' NOT IN ('DELIVERED','CANCELLED','RETURNED','RETURN_REJECTED','RETURN_REQUESTED')
 THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='ORDER_NOT_READY_FOR_STATEMENT'; END IF;
 IF merchandise_count<>1 OR merchandise IS DISTINCT FROM (current_order->>'merchandise_total_paise')::bigint
 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='STATEMENT_MERCHANDISE_MISMATCH'; END IF;
 SELECT coalesce(max(s.statement_revision),0) INTO latest FROM bzs_private.commerce_statements s WHERE s.seller_id=p_seller AND s.order_id=p_order;
 IF latest<>expected THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='STALE_STATEMENT_REVISION'; END IF;
 IF abs(total)>1000000000000 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='STATEMENT_TOTAL_TOO_LARGE'; END IF;
 new_status:=CASE WHEN payout IS NULL THEN 'AWAITING_PARTNER_PAYOUT' WHEN payout=total THEN 'PARTNER_REPORTED_MATCH' ELSE 'PARTNER_REPORTED_MISMATCH' END;
 BEGIN
  INSERT INTO bzs_private.commerce_statements(seller_id,order_id,partner_id,statement_revision,statement_ref,lines_json,order_revision_at_report,order_state_at_report,expected_net_paise,reported_payout_paise,payout_ref,status,created_at)
  VALUES(p_seller,p_order,partner,latest+1,input_ref,lines::text,(current_order->>'revision')::bigint,current_order->>'state',total,payout,payment_ref,new_status,bzs_private.utc_stamp());
 EXCEPTION WHEN unique_violation THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='STATEMENT_REFERENCE_CONFLICT'; END;
 result:=bzs_private.statement_projection(p_seller,p_order,latest+1);
 INSERT INTO bzs_private.commerce_commands(seller_id,actor,command_id,fingerprint,operation_json,response_json,created_at)
 VALUES(p_seller,command_actor,p_key,encode(sha256(convert_to(payload::text,'UTF8')),'hex'),payload::text,result::text,bzs_private.utc_stamp());
 RETURN result;
END $$;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA bzs_private FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.bzs_earnings(),public.bzs_seller_statements(TEXT),public.bzs_partner_statements(TEXT,TEXT),public.bzs_report_statement(TEXT,TEXT,TEXT,JSONB) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.bzs_earnings(),public.bzs_seller_statements(TEXT),public.bzs_partner_statements(TEXT,TEXT),public.bzs_report_statement(TEXT,TEXT,TEXT,JSONB) TO authenticated;
COMMIT;
