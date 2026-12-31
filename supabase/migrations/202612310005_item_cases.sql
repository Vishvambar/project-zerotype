-- Stage 5: quantity-level cancellation and return. No inferred refunds.
BEGIN;
CREATE FUNCTION bzs_private.case_projection(p_seller TEXT,p_order TEXT,p_case TEXT,p_kind TEXT)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE result JSONB; lines JSONB;
BEGIN
 IF p_kind='cancel' THEN
  SELECT to_jsonb(c) INTO result FROM bzs_private.commerce_cancel_cases c WHERE c.seller_id=p_seller AND c.order_id=p_order AND c.case_id=p_case;
  SELECT jsonb_agg(jsonb_build_object('catalog_id',l.catalog_id,'quantity',l.quantity) ORDER BY l.catalog_id COLLATE "C")
  INTO lines FROM bzs_private.commerce_cancel_lines l WHERE l.seller_id=p_seller AND l.order_id=p_order AND l.case_id=p_case;
 ELSE
  SELECT to_jsonb(c) INTO result FROM bzs_private.commerce_return_cases c WHERE c.seller_id=p_seller AND c.order_id=p_order AND c.case_id=p_case;
  SELECT jsonb_agg(jsonb_build_object('catalog_id',l.catalog_id,'quantity',l.quantity,'sellable_quantity',l.sellable_quantity)
  ORDER BY l.catalog_id COLLATE "C") INTO lines FROM bzs_private.commerce_return_lines l WHERE l.seller_id=p_seller AND l.order_id=p_order AND l.case_id=p_case;
 END IF;
 IF result IS NULL OR NOT EXISTS(SELECT 1 FROM bzs_private.commerce_enrollments e WHERE e.seller_id=p_seller AND e.partner_id=result->>'partner_id')
 THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE=CASE WHEN p_kind='cancel' THEN 'CANCEL_CASE_NOT_FOUND' ELSE 'RETURN_CASE_NOT_FOUND' END; END IF;
 RETURN result||jsonb_build_object('lines',coalesce(lines,'[]'::jsonb));
END $$;

CREATE FUNCTION bzs_private.case_list(p_seller TEXT,p_order TEXT,p_kind TEXT,p_partner TEXT DEFAULT NULL)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE result JSONB;
BEGIN
 IF p_partner IS NOT NULL AND NOT EXISTS(SELECT 1 FROM bzs_private.commerce_enrollments e WHERE e.seller_id=p_seller AND e.partner_id=p_partner)
 THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='NOT_FOUND_OR_NOT_AUTHORIZED'; END IF;
 PERFORM bzs_private.order_projection(p_seller,p_order);
 IF p_kind='cancel' THEN
  SELECT coalesce(jsonb_agg(bzs_private.case_projection(p_seller,p_order,c.case_id,'cancel') ORDER BY c.created_at,c.case_id COLLATE "C"),'[]'::jsonb)
  INTO result FROM bzs_private.commerce_cancel_cases c WHERE c.seller_id=p_seller AND c.order_id=p_order;
 ELSIF p_kind='return' THEN
  SELECT coalesce(jsonb_agg(bzs_private.case_projection(p_seller,p_order,c.case_id,'return') ORDER BY c.created_at,c.case_id COLLATE "C"),'[]'::jsonb)
  INTO result FROM bzs_private.commerce_return_cases c WHERE c.seller_id=p_seller AND c.order_id=p_order;
 ELSE RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_COMMAND'; END IF;
 RETURN result;
END $$;

-- Strict ordered line validation; monetary, owner and unrecognized fields rejected.
CREATE FUNCTION bzs_private.case_lines(p_lines JSONB,p_quantity_key TEXT,p_allow_zero BOOLEAN,p_error TEXT) RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE line JSONB; qty INTEGER; result JSONB;
BEGIN
 IF jsonb_typeof(p_lines) IS DISTINCT FROM 'array' THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE=p_error; END IF;
 IF jsonb_array_length(p_lines) NOT BETWEEN 1 AND 100 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE=p_error; END IF;
 FOR line IN SELECT value FROM jsonb_array_elements(p_lines) LOOP
  IF jsonb_typeof(line) IS DISTINCT FROM 'object' OR (line-ARRAY['catalog_id',p_quantity_key])<>'{}'::jsonb OR
   jsonb_typeof(line->'catalog_id') IS DISTINCT FROM 'string' OR (line->>'catalog_id') !~ '^[A-Za-z0-9_.:-]{1,128}$' OR
   jsonb_typeof(line->p_quantity_key) IS DISTINCT FROM 'number' OR (line->>p_quantity_key) !~ '^[0-9]{1,7}$'
  THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE=p_error; END IF;
  qty:=(line->>p_quantity_key)::integer;
  IF qty>1000000 OR (qty=0 AND NOT p_allow_zero) THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE=p_error; END IF;
 END LOOP;
 IF (SELECT count(DISTINCT v->>'catalog_id') FROM jsonb_array_elements(p_lines) v)<>jsonb_array_length(p_lines)
 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE=p_error; END IF;
 SELECT jsonb_agg(v ORDER BY (v->>'catalog_id') COLLATE "C") INTO result FROM jsonb_array_elements(p_lines) v;
 RETURN result;
END $$;

CREATE FUNCTION bzs_private.item_case_command(p_seller TEXT,p_partner TEXT,p_is_partner BOOLEAN,
 p_order TEXT,p_case TEXT,p_key TEXT,p_action TEXT,p_body JSONB) RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE assigned TEXT; command_actor TEXT; payload JSONB; prior bzs_private.commerce_commands%ROWTYPE;
 order_data JSONB; case_data JSONB; lines JSONB; line JSONB; old_line JSONB; product JSONB;
 expected BIGINT; command_reason TEXT; confirmed BOOLEAN; ev TEXT; new_state TEXT; kind TEXT;
 expected_field TEXT; units INTEGER; claimed BIGINT; available INTEGER; result JSONB; stamp TEXT;
 is_request BOOLEAN;
BEGIN
 IF p_order IS NULL OR p_order !~ '^[A-Za-z0-9_.:-]{1,128}$' OR p_case IS NULL OR p_case !~ '^[A-Za-z0-9_.:-]{1,128}$' OR
    p_key IS NULL OR p_key !~ '^[A-Za-z0-9_.:-]{1,128}$' OR
    jsonb_typeof(p_body) IS DISTINCT FROM 'object' OR octet_length(p_body::text)>65536
 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_COMMAND'; END IF;
 IF p_action IS NULL OR NOT (p_action IN ('cancel_request','return_inspect') AND NOT p_is_partner OR
  p_action IN ('cancel_request','cancel_resolve','return_request','return_event') AND p_is_partner)
 THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='NOT_FOUND_OR_NOT_AUTHORIZED'; END IF;
 is_request:=p_action IN ('cancel_request','return_request');
 kind:=CASE WHEN p_action IN ('cancel_request','cancel_resolve') THEN 'cancel' ELSE 'return' END;
 expected_field:=CASE WHEN is_request THEN 'expected_order_revision' ELSE 'expected_revision' END;
 IF jsonb_typeof(p_body->expected_field) IS DISTINCT FROM 'number' OR (p_body->>expected_field) !~ '^[0-9]{1,13}$'
 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_COMMAND'; END IF;
 expected:=(p_body->>expected_field)::bigint;
 IF expected>1000000000000 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_COMMAND'; END IF;
 IF p_body ? 'reason' AND p_body->'reason'<>'null'::jsonb THEN
  IF jsonb_typeof(p_body->'reason') IS DISTINCT FROM 'string' OR length(btrim(p_body->>'reason')) NOT BETWEEN 1 AND 300
  THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_REASON'; END IF;
  command_reason:=btrim(p_body->>'reason');
 END IF;
 IF is_request THEN
  IF (p_body-ARRAY[expected_field,'reason','lines'])<>'{}'::jsonb OR command_reason IS NULL
  THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_COMMAND'; END IF;
  lines:=bzs_private.case_lines(p_body->'lines','quantity',false,CASE WHEN kind='cancel' THEN 'INVALID_CANCEL_LINES' ELSE 'INVALID_RETURN_LINES' END);
  payload:=jsonb_build_object('op','item_'||kind||'_request','order',p_order,'case',p_case,'expected',expected,'reason',command_reason,'lines',lines);
 ELSIF p_action='cancel_resolve' THEN
  IF (p_body-ARRAY[expected_field,'reason','confirmed'])<>'{}'::jsonb OR command_reason IS NULL OR jsonb_typeof(p_body->'confirmed') IS DISTINCT FROM 'boolean'
  THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_CANCEL_RESOLUTION'; END IF;
  confirmed:=(p_body->>'confirmed')::boolean;
  payload:=jsonb_build_object('op','item_cancel_resolve','order',p_order,'case',p_case,'expected',expected,'reason',command_reason,'confirmed',confirmed);
 ELSIF p_action='return_inspect' THEN
  IF (p_body-ARRAY[expected_field,'lines'])<>'{}'::jsonb THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_INSPECTION_LINES'; END IF;
  lines:=bzs_private.case_lines(p_body->'lines','sellable_quantity',true,'INVALID_INSPECTION_LINES');
  payload:=jsonb_build_object('op','item_return_inspect','order',p_order,'case',p_case,'expected',expected,'lines',lines);
 ELSE
  IF (p_body-ARRAY[expected_field,'event','reason'])<>'{}'::jsonb OR jsonb_typeof(p_body->'event') IS DISTINCT FROM 'string'
  THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_COMMAND'; END IF;
  ev:=p_body->>'event';
  payload:=jsonb_build_object('op','item_return_'||ev,'order',p_order,'case',p_case,'expected',expected,'reason',command_reason);
 END IF;
 command_actor:=CASE WHEN p_is_partner THEN 'partner:'||p_partner ELSE 'seller:'||p_seller END;
 SELECT e.partner_id INTO assigned FROM bzs_private.commerce_enrollments e WHERE e.seller_id=p_seller FOR UPDATE;
 IF assigned IS NULL OR (p_is_partner AND assigned IS DISTINCT FROM p_partner)
 THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='NOT_FOUND_OR_NOT_AUTHORIZED'; END IF;
 SELECT * INTO prior FROM bzs_private.commerce_commands c WHERE c.seller_id=p_seller AND c.actor=command_actor AND c.command_id=p_key;
 IF FOUND THEN
  IF prior.operation_json::jsonb IS DISTINCT FROM payload THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='IDEMPOTENCY_CONFLICT'; END IF;
  RETURN prior.response_json::jsonb;
 END IF;
 stamp:=bzs_private.utc_stamp();
 order_data:=bzs_private.order_projection(p_seller,p_order);
 IF is_request THEN
  IF (order_data->>'revision')::bigint<>expected THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='STALE_REVISION'; END IF;
  IF kind='cancel' THEN
   IF order_data->>'state' NOT IN ('RESERVED','ACCEPTED','PACKED') OR (order_data->>'cancel_requested')::boolean
   THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='ITEM_CANCELLATION_NOT_ALLOWED'; END IF;
   IF EXISTS(SELECT 1 FROM bzs_private.commerce_cancel_cases c WHERE c.seller_id=p_seller AND c.order_id=p_order AND c.case_id=p_case)
   THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='CANCEL_CASE_EXISTS'; END IF;
   IF (SELECT count(*) FROM bzs_private.commerce_cancel_cases c WHERE c.seller_id=p_seller AND c.order_id=p_order)>=100
   THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='CANCEL_CASE_LIMIT'; END IF;
  ELSE
   IF order_data->>'state'<>'DELIVERED' THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='RETURN_REQUIRES_DELIVERED_ORDER'; END IF;
   IF EXISTS(SELECT 1 FROM bzs_private.commerce_return_cases c WHERE c.seller_id=p_seller AND c.order_id=p_order AND c.case_id=p_case)
   THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='RETURN_CASE_EXISTS'; END IF;
   IF coalesce((order_data->'return_summary'->>'case_count')::integer,0)>=100
   THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='RETURN_CASE_LIMIT'; END IF;
  END IF;
  FOR line IN SELECT value FROM jsonb_array_elements(lines) LOOP
   SELECT v INTO old_line FROM jsonb_array_elements(order_data->'lines') v WHERE v->>'catalog_id'=line->>'catalog_id';
   units:=(line->>'quantity')::integer;
   available:=coalesce((old_line->>'active_quantity')::integer,(old_line->>'quantity')::integer);
   IF kind='cancel' THEN
    available:=available-coalesce((old_line->>'pending_cancel_quantity')::integer,0);
    IF old_line IS NULL OR units>available THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='CANCEL_QUANTITY_EXCEEDED'; END IF;
   ELSE
    SELECT coalesce(sum(l.quantity),0) INTO claimed FROM bzs_private.commerce_return_lines l JOIN bzs_private.commerce_return_cases c
    ON c.seller_id=l.seller_id AND c.order_id=l.order_id AND c.case_id=l.case_id
    WHERE l.seller_id=p_seller AND l.order_id=p_order AND l.catalog_id=line->>'catalog_id' AND c.state<>'REJECTED';
    IF old_line IS NULL OR claimed+units>available THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='RETURN_QUANTITY_EXCEEDED'; END IF;
   END IF;
  END LOOP;
  IF kind='cancel' THEN
   INSERT INTO bzs_private.commerce_cancel_cases(seller_id,order_id,case_id,partner_id,initiator,state,reason,created_at,updated_at)
   VALUES(p_seller,p_order,p_case,assigned,CASE WHEN p_is_partner THEN 'partner' ELSE 'seller' END,'REQUESTED',command_reason,stamp,stamp);
   INSERT INTO bzs_private.commerce_cancel_lines(seller_id,order_id,case_id,catalog_id,quantity)
   SELECT p_seller,p_order,p_case,v->>'catalog_id',(v->>'quantity')::integer FROM jsonb_array_elements(lines) v;
  ELSE
   INSERT INTO bzs_private.commerce_return_cases(seller_id,order_id,case_id,partner_id,state,reason,created_at,updated_at)
   VALUES(p_seller,p_order,p_case,assigned,'REQUESTED',command_reason,stamp,stamp);
   INSERT INTO bzs_private.commerce_return_lines(seller_id,order_id,case_id,catalog_id,quantity)
   SELECT p_seller,p_order,p_case,v->>'catalog_id',(v->>'quantity')::integer FROM jsonb_array_elements(lines) v;
  END IF;
  UPDATE bzs_private.commerce_orders SET revision=revision+1 WHERE seller_id=p_seller AND order_id=p_order;
  result:=bzs_private.case_projection(p_seller,p_order,p_case,kind);
  IF kind='cancel' AND NOT p_is_partner THEN PERFORM bzs_private.enqueue(p_seller,assigned,'ORDER_ITEM_CANCEL_REQUEST',p_order,result); END IF;
 ELSIF p_action='cancel_resolve' THEN
  case_data:=bzs_private.case_projection(p_seller,p_order,p_case,kind);
  IF (case_data->>'revision')::bigint<>expected THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='STALE_REVISION'; END IF;
  IF case_data->>'state'<>'REQUESTED' OR order_data->>'state' NOT IN ('RESERVED','ACCEPTED','PACKED')
  THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='INVALID_CANCEL_CASE_TRANSITION'; END IF;
  IF confirmed THEN
   FOR line IN SELECT value FROM jsonb_array_elements(case_data->'lines') LOOP
    units:=(line->>'quantity')::integer; product:=bzs_private.product_projection(p_seller,line->>'catalog_id');
    IF (product->>'reserved')::integer<units THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='STOCK_RESERVATION_MISMATCH'; END IF;
    UPDATE bzs_private.commerce_products SET reserved=reserved-units,revision=revision+1 WHERE seller_id=p_seller AND catalog_id=line->>'catalog_id';
    PERFORM bzs_private.stock_changed(p_seller,line->>'catalog_id');
   END LOOP;
  END IF;
  UPDATE bzs_private.commerce_cancel_cases SET state=CASE WHEN confirmed THEN 'CONFIRMED' ELSE 'REJECTED' END,
  resolution_reason=command_reason,revision=revision+1,updated_at=stamp WHERE seller_id=p_seller AND order_id=p_order AND case_id=p_case;
  order_data:=bzs_private.order_projection(p_seller,p_order);
  UPDATE bzs_private.commerce_orders SET state=CASE WHEN (order_data->'cancellation_summary'->>'active_units')::integer=0 THEN 'CANCELLED' ELSE order_data->>'state' END,
  revision=revision+1 WHERE seller_id=p_seller AND order_id=p_order;
  result:=bzs_private.case_projection(p_seller,p_order,p_case,kind);
 ELSE
  case_data:=bzs_private.case_projection(p_seller,p_order,p_case,kind);
  IF (case_data->>'revision')::bigint<>expected THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='STALE_REVISION'; END IF;
  IF p_action='return_inspect' THEN
   IF case_data->>'state'<>'RECEIVED' THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='RETURN_NOT_RECEIVED'; END IF;
   IF jsonb_array_length(lines)<>jsonb_array_length(case_data->'lines') THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INSPECTION_MISSING_LINES'; END IF;
   FOR line IN SELECT value FROM jsonb_array_elements(lines) LOOP
    SELECT v INTO old_line FROM jsonb_array_elements(case_data->'lines') v WHERE v->>'catalog_id'=line->>'catalog_id';
    IF old_line IS NULL THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INSPECTION_MISSING_LINES'; END IF;
    units:=(line->>'sellable_quantity')::integer;
    IF units>(old_line->>'quantity')::integer THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INSPECTION_QUANTITY_EXCEEDED'; END IF;
    UPDATE bzs_private.commerce_return_lines SET sellable_quantity=units WHERE seller_id=p_seller AND order_id=p_order AND case_id=p_case AND catalog_id=line->>'catalog_id';
   END LOOP;
   UPDATE bzs_private.commerce_return_cases SET state='INSPECTED',revision=revision+1,updated_at=stamp WHERE seller_id=p_seller AND order_id=p_order AND case_id=p_case;
  ELSE
   IF ev='received' AND case_data->>'state'='REQUESTED' THEN new_state:='RECEIVED';
   ELSIF ev='reject' AND case_data->>'state'='REQUESTED' AND command_reason IS NOT NULL THEN new_state:='REJECTED';
   ELSIF ev='complete' AND case_data->>'state'='INSPECTED' THEN
    new_state:='COMPLETED';
    FOR line IN SELECT value FROM jsonb_array_elements(case_data->'lines') LOOP
     units:=(line->>'sellable_quantity')::integer;
     IF units IS NULL THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='INSPECTION_MISSING_LINES'; END IF;
     IF units>0 THEN
      product:=bzs_private.product_projection(p_seller,line->>'catalog_id');
      IF (product->>'on_hand')::integer+units>1000000 THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='STOCK_LIMIT_EXCEEDED'; END IF;
      UPDATE bzs_private.commerce_products SET on_hand=on_hand+units,revision=revision+1 WHERE seller_id=p_seller AND catalog_id=line->>'catalog_id';
      PERFORM bzs_private.stock_changed(p_seller,line->>'catalog_id');
     END IF;
    END LOOP;
   ELSE RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='INVALID_ITEM_RETURN_TRANSITION'; END IF;
   UPDATE bzs_private.commerce_return_cases SET state=new_state,resolution_reason=command_reason,revision=revision+1,updated_at=stamp WHERE seller_id=p_seller AND order_id=p_order AND case_id=p_case;
  END IF;
  UPDATE bzs_private.commerce_orders SET revision=revision+1 WHERE seller_id=p_seller AND order_id=p_order;
  result:=bzs_private.case_projection(p_seller,p_order,p_case,kind);
  IF p_action='return_inspect' THEN PERFORM bzs_private.enqueue(p_seller,assigned,'RETURN_INSPECTED',p_order,result); END IF;
 END IF;
 INSERT INTO bzs_private.commerce_commands(seller_id,actor,command_id,fingerprint,operation_json,response_json,created_at)
 VALUES(p_seller,command_actor,p_key,encode(sha256(convert_to(payload::text,'UTF8')),'hex'),payload::text,result::text,stamp);
 RETURN result;
END $$;
CREATE FUNCTION public.bzs_seller_case_command(p_order TEXT,p_case TEXT,p_key TEXT,p_action TEXT,p_body JSONB)
RETURNS JSONB LANGUAGE sql SECURITY DEFINER SET search_path='' AS $$
 SELECT bzs_private.item_case_command(bzs_private.seller_actor(),NULL,false,p_order,p_case,p_key,p_action,p_body)
$$;
CREATE FUNCTION public.bzs_partner_case_command(p_seller TEXT,p_order TEXT,p_case TEXT,p_key TEXT,p_action TEXT,p_body JSONB)
RETURNS JSONB LANGUAGE sql SECURITY DEFINER SET search_path='' AS $$
 SELECT bzs_private.item_case_command(p_seller,bzs_private.partner_actor(),true,p_order,p_case,p_key,p_action,p_body)
$$;
CREATE FUNCTION public.bzs_seller_cases(p_order TEXT,p_kind TEXT) RETURNS JSONB LANGUAGE sql SECURITY DEFINER SET search_path='' AS $$
 SELECT bzs_private.case_list(bzs_private.seller_actor(),p_order,p_kind)
$$;
CREATE FUNCTION public.bzs_partner_cases(p_seller TEXT,p_order TEXT,p_kind TEXT) RETURNS JSONB LANGUAGE sql SECURITY DEFINER SET search_path='' AS $$
 SELECT bzs_private.case_list(p_seller,p_order,p_kind,bzs_private.partner_actor())
$$;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA bzs_private FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.bzs_seller_case_command(TEXT,TEXT,TEXT,TEXT,JSONB),public.bzs_partner_case_command(TEXT,TEXT,TEXT,TEXT,TEXT,JSONB),public.bzs_seller_cases(TEXT,TEXT),public.bzs_partner_cases(TEXT,TEXT,TEXT) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.bzs_seller_case_command(TEXT,TEXT,TEXT,TEXT,JSONB),public.bzs_partner_case_command(TEXT,TEXT,TEXT,TEXT,TEXT,JSONB),public.bzs_seller_cases(TEXT,TEXT),public.bzs_partner_cases(TEXT,TEXT,TEXT) TO authenticated;
COMMIT;
