-- Stage 4: whole-order fulfilment/cancel state machine. Returns require inspected item cases.
-- Preserve original order prices and quantities. Partner reports are not payments.
BEGIN;
CREATE FUNCTION bzs_private.utc_stamp() RETURNS TEXT LANGUAGE sql STABLE SET search_path='' AS $$
 SELECT to_char(current_timestamp AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US')||'+00:00'
$$;

CREATE FUNCTION bzs_private.enqueue(p_seller TEXT,p_partner TEXT,p_kind TEXT,p_entity TEXT,p_payload JSONB)
RETURNS VOID LANGUAGE sql SECURITY DEFINER SET search_path='' AS $$
 INSERT INTO bzs_private.commerce_outbox(event_id,seller_id,partner_id,kind,entity_id,payload_json,state,created_at)
 VALUES(replace(gen_random_uuid()::text,'-',''),p_seller,p_partner,p_kind,p_entity,p_payload::text,'PENDING',bzs_private.utc_stamp())
$$;

CREATE FUNCTION bzs_private.stock_changed(p_seller TEXT,p_catalog TEXT) RETURNS VOID
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE p JSONB;
BEGIN
 p:=bzs_private.product_projection(p_seller,p_catalog);
 IF p->>'status' IN ('VISIBLE','UNLIST_PENDING') THEN
  PERFORM bzs_private.enqueue(p_seller,p->>'partner_id','INVENTORY',p_catalog,
   jsonb_build_object('available',p->'available','revision',p->'revision','external_id',p->'external_id'));
 END IF;
END $$;

CREATE FUNCTION bzs_private.order_projection(p_seller TEXT,p_order TEXT) RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE o bzs_private.commerce_orders%ROWTYPE; lines JSONB; result JSONB; cancelled JSONB; returned JSONB;
 has_cancel BOOLEAN; case_count INTEGER;
BEGIN
 SELECT * INTO o FROM bzs_private.commerce_orders WHERE seller_id=p_seller AND order_id=p_order;
 IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='ORDER_NOT_FOUND'; END IF;
 IF NOT EXISTS(SELECT 1 FROM bzs_private.commerce_enrollments e WHERE e.seller_id=p_seller AND e.partner_id=o.partner_id)
 THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='PARTNER_REASSIGNMENT_REQUIRED'; END IF;
 SELECT EXISTS(SELECT 1 FROM bzs_private.commerce_cancel_cases c
 WHERE c.seller_id=p_seller AND c.order_id=p_order) INTO has_cancel;
 IF has_cancel THEN
  WITH quantities AS (
   SELECT l.catalog_id,l.quantity,l.unit_price_paise,
    coalesce((SELECT sum(cl.quantity) FROM bzs_private.commerce_cancel_lines cl JOIN bzs_private.commerce_cancel_cases c
      ON c.seller_id=cl.seller_id AND c.order_id=cl.order_id AND c.case_id=cl.case_id
      WHERE cl.seller_id=p_seller AND cl.order_id=p_order AND cl.catalog_id=l.catalog_id AND c.state='CONFIRMED'),0) AS done,
    coalesce((SELECT sum(cl.quantity) FROM bzs_private.commerce_cancel_lines cl JOIN bzs_private.commerce_cancel_cases c
      ON c.seller_id=cl.seller_id AND c.order_id=cl.order_id AND c.case_id=cl.case_id
      WHERE cl.seller_id=p_seller AND cl.order_id=p_order AND cl.catalog_id=l.catalog_id AND c.state='REQUESTED'),0) AS pending
   FROM bzs_private.commerce_order_lines l WHERE l.seller_id=p_seller AND l.order_id=p_order
  ), calculated AS (
   SELECT catalog_id,quantity,unit_price_paise,
    CASE WHEN o.state='CANCELLED' THEN quantity ELSE done END AS cancelled_quantity,
    CASE WHEN o.state='CANCELLED' THEN 0 ELSE pending END AS pending_cancel_quantity,
    CASE WHEN o.state='CANCELLED' THEN 0 ELSE quantity-done END AS active_quantity
   FROM quantities
  )
  SELECT coalesce(jsonb_agg(to_jsonb(calculated) ORDER BY catalog_id COLLATE "C"),'[]'::jsonb),
    jsonb_build_object('cancelled_units',sum(cancelled_quantity),'pending_units',sum(pending_cancel_quantity),
      'active_units',sum(active_quantity),'active_merchandise_total_paise',sum(active_quantity*unit_price_paise))
  INTO lines,cancelled FROM calculated;
 ELSE
  SELECT coalesce(jsonb_agg(jsonb_build_object('catalog_id',l.catalog_id,'quantity',l.quantity,'unit_price_paise',l.unit_price_paise)
   ORDER BY l.catalog_id COLLATE "C"),'[]'::jsonb) INTO lines
  FROM bzs_private.commerce_order_lines l WHERE l.seller_id=p_seller AND l.order_id=p_order;
 END IF;
 result:=(to_jsonb(o)-'cancel_requested')||jsonb_build_object('cancel_requested',o.cancel_requested=1,'lines',lines);
 IF has_cancel THEN result:=result||jsonb_build_object('cancellation_summary',cancelled); END IF;
 SELECT count(DISTINCT c.case_id),
   jsonb_build_object('case_count',count(DISTINCT c.case_id),
   'returned_units',coalesce(sum(CASE WHEN c.state='COMPLETED' THEN l.quantity ELSE 0 END),0),
   'restocked_units',coalesce(sum(CASE WHEN c.state='COMPLETED' THEN l.sellable_quantity ELSE 0 END),0),
   'pending_units',coalesce(sum(CASE WHEN c.state IN ('REQUESTED','RECEIVED','INSPECTED') THEN l.quantity ELSE 0 END),0),
   'ordered_units',(SELECT coalesce(sum(ol.quantity),0) FROM bzs_private.commerce_order_lines ol WHERE ol.seller_id=p_seller AND ol.order_id=p_order))
 INTO case_count,returned FROM bzs_private.commerce_return_cases c JOIN bzs_private.commerce_return_lines l
 ON c.seller_id=l.seller_id AND c.order_id=l.order_id AND c.case_id=l.case_id
 WHERE c.seller_id=p_seller AND c.order_id=p_order;
 IF case_count>0 THEN
  IF has_cancel THEN returned:=returned||jsonb_build_object('eligible_units',cancelled->'active_units'); END IF;
  result:=result||jsonb_build_object('return_summary',returned);
 END IF;
 RETURN result;
END $$;

CREATE FUNCTION public.bzs_get_order(p_order TEXT) RETURNS JSONB LANGUAGE sql SECURITY DEFINER SET search_path='' AS $$
 SELECT bzs_private.order_projection(bzs_private.seller_actor(),p_order)
$$;
CREATE FUNCTION public.bzs_orders() RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE seller TEXT; result JSONB;
BEGIN
 seller:=bzs_private.seller_actor();
 SELECT coalesce(jsonb_agg(bzs_private.order_projection(seller,o.order_id) ORDER BY o.created_at,o.order_id COLLATE "C"),'[]'::jsonb)
 INTO result FROM bzs_private.commerce_orders o WHERE o.seller_id=seller;
 RETURN result;
END $$;

CREATE FUNCTION bzs_private.order_command(p_seller TEXT,p_partner TEXT,p_is_partner BOOLEAN,
 p_order TEXT,p_key TEXT,p_body JSONB) RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE assigned TEXT; command_actor TEXT; payload JSONB; prior bzs_private.commerce_commands%ROWTYPE;
 order_data JSONB; op TEXT; expected BIGINT; command_reason TEXT; disposition BOOLEAN; new_state TEXT;
 requested BOOLEAN; event_kind TEXT; delta_hand INTEGER:=0; delta_reserved INTEGER:=0;
 line JSONB; units INTEGER; product JSONB; result JSONB;
BEGIN
 IF p_order IS NULL OR p_order !~ '^[A-Za-z0-9_.:-]{1,128}$' OR
    p_key IS NULL OR p_key !~ '^[A-Za-z0-9_.:-]{1,128}$' OR
    jsonb_typeof(p_body) IS DISTINCT FROM 'object' OR octet_length(p_body::text)>4096 OR
    jsonb_typeof(p_body->'expected_revision') IS DISTINCT FROM 'number' OR (p_body->>'expected_revision') !~ '^[0-9]{1,13}$'
 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_COMMAND'; END IF;
 expected:=(p_body->>'expected_revision')::bigint;
 IF expected>1000000000000 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_COMMAND'; END IF;
 IF p_body ? 'reason' AND p_body->'reason'<>'null'::jsonb THEN
  IF jsonb_typeof(p_body->'reason') IS DISTINCT FROM 'string' OR length(btrim(p_body->>'reason')) NOT BETWEEN 1 AND 300
  THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_REASON'; END IF;
  command_reason:=btrim(p_body->>'reason');
 END IF;
 IF p_is_partner THEN
  IF (p_body-ARRAY['expected_revision','event','reason','sellable_return'])<>'{}'::jsonb OR jsonb_typeof(p_body->'event') IS DISTINCT FROM 'string'
  THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_COMMAND'; END IF;
  op:=p_body->>'event';
  IF p_body ? 'sellable_return' AND p_body->'sellable_return'<>'null'::jsonb THEN
   IF jsonb_typeof(p_body->'sellable_return') IS DISTINCT FROM 'boolean' THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_RETURN_DISPOSITION'; END IF;
   disposition:=(p_body->>'sellable_return')::boolean;
  END IF;
  payload:=jsonb_build_object('op',op,'order',p_order,'expected',expected,'reason',command_reason,'sellable',disposition);
  command_actor:='partner:'||p_partner;
 ELSE
  IF (p_body-ARRAY['expected_revision','action','reason'])<>'{}'::jsonb OR jsonb_typeof(p_body->'action') IS DISTINCT FROM 'string'
  THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_COMMAND'; END IF;
  op:=p_body->>'action';command_actor:='seller:'||p_seller;
  payload:=jsonb_build_object('op',op,'order',p_order,'expected',expected,'reason',command_reason);
 END IF;
 SELECT e.partner_id INTO assigned FROM bzs_private.commerce_enrollments e WHERE e.seller_id=p_seller FOR UPDATE;
 IF assigned IS NULL OR (p_is_partner AND assigned IS DISTINCT FROM p_partner)
 THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='NOT_FOUND_OR_NOT_AUTHORIZED'; END IF;
 SELECT * INTO prior FROM bzs_private.commerce_commands c WHERE c.seller_id=p_seller AND c.actor=command_actor AND c.command_id=p_key;
 IF FOUND THEN
  IF prior.operation_json::jsonb IS DISTINCT FROM payload THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='IDEMPOTENCY_CONFLICT'; END IF;
  RETURN prior.response_json::jsonb;
 END IF;
 order_data:=bzs_private.order_projection(p_seller,p_order);
 IF (order_data->>'revision')::bigint<>expected THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='STALE_REVISION'; END IF;
 new_state:=order_data->>'state'; requested:=(order_data->>'cancel_requested')::boolean;
 IF NOT p_is_partner THEN
  IF requested OR coalesce((order_data->'cancellation_summary'->>'pending_units')::integer,0)>0
  THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='CANCELLATION_PENDING'; END IF;
  IF op='accept' AND new_state='RESERVED' THEN new_state:='ACCEPTED';event_kind:='ORDER_ACCEPTED';
  ELSIF op='pack' AND new_state='ACCEPTED' THEN new_state:='PACKED';event_kind:='ORDER_PACKED';
  ELSIF op='request_cancel' AND new_state IN ('RESERVED','ACCEPTED','PACKED') AND command_reason IS NOT NULL
    THEN requested:=true;event_kind:='ORDER_CANCEL_REQUEST';
  ELSE RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='INVALID_ORDER_TRANSITION'; END IF;
 ELSE
  IF op IN ('return_request','return_complete','return_rejected')
  THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='USE_ITEM_RETURN_WORKFLOW'; END IF;
  IF coalesce((order_data->'cancellation_summary'->>'pending_units')::integer,0)>0 AND op IN ('handoff','cancel')
  THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='ITEM_CANCELLATION_PENDING'; END IF;
  IF op='handoff' AND new_state='PACKED' AND NOT requested THEN new_state:='HANDED_OVER';delta_hand:=-1;delta_reserved:=-1;
  ELSIF op='deliver' AND new_state='HANDED_OVER' THEN new_state:='DELIVERED';
  ELSIF op='cancel' AND new_state IN ('RESERVED','ACCEPTED','PACKED') AND command_reason IS NOT NULL
    THEN new_state:='CANCELLED';requested:=false;delta_reserved:=-1;
  ELSIF op='cancel_rejected' AND requested AND command_reason IS NOT NULL THEN requested:=false;
  ELSE RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='INVALID_ORDER_TRANSITION'; END IF;
  IF disposition IS NOT NULL THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='UNEXPECTED_RETURN_DISPOSITION'; END IF;
  FOR line IN SELECT value FROM jsonb_array_elements(order_data->'lines') LOOP
   units:=coalesce((line->>'active_quantity')::integer,(line->>'quantity')::integer);
   IF units>0 AND (delta_hand<>0 OR delta_reserved<>0) THEN
    product:=bzs_private.product_projection(p_seller,line->>'catalog_id');
    IF (product->>'on_hand')::integer+units*delta_hand>1000000
    THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='STOCK_LIMIT_EXCEEDED'; END IF;
    IF (product->>'reserved')::integer+units*delta_reserved<0
    THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='STOCK_RESERVATION_MISMATCH'; END IF;
    UPDATE bzs_private.commerce_products SET on_hand=on_hand+units*delta_hand,
      reserved=reserved+units*delta_reserved,revision=revision+1
    WHERE seller_id=p_seller AND catalog_id=line->>'catalog_id';
    PERFORM bzs_private.stock_changed(p_seller,line->>'catalog_id');
   END IF;
  END LOOP;
 END IF;
 UPDATE bzs_private.commerce_orders SET state=new_state,cancel_requested=CASE WHEN requested THEN 1 ELSE 0 END,
 reason=command_reason,revision=revision+1 WHERE seller_id=p_seller AND order_id=p_order;
 result:=bzs_private.order_projection(p_seller,p_order);
 IF NOT p_is_partner THEN PERFORM bzs_private.enqueue(p_seller,assigned,event_kind,p_order,result); END IF;
 INSERT INTO bzs_private.commerce_commands(seller_id,actor,command_id,fingerprint,operation_json,response_json,created_at)
 VALUES(p_seller,command_actor,p_key,encode(sha256(convert_to(payload::text,'UTF8')),'hex'),payload::text,result::text,bzs_private.utc_stamp());
 RETURN result;
END $$;

CREATE FUNCTION public.bzs_seller_order_action(p_order TEXT,p_key TEXT,p_body JSONB)
RETURNS JSONB LANGUAGE sql SECURITY DEFINER SET search_path='' AS $$
 SELECT bzs_private.order_command(bzs_private.seller_actor(),NULL,false,p_order,p_key,p_body)
$$;
CREATE FUNCTION public.bzs_partner_order_event(p_seller TEXT,p_order TEXT,p_key TEXT,p_body JSONB)
RETURNS JSONB LANGUAGE sql SECURITY DEFINER SET search_path='' AS $$
 SELECT bzs_private.order_command(p_seller,bzs_private.partner_actor(),true,p_order,p_key,p_body)
$$;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA bzs_private FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.bzs_get_order(TEXT),public.bzs_orders(),public.bzs_seller_order_action(TEXT,TEXT,JSONB),public.bzs_partner_order_event(TEXT,TEXT,TEXT,JSONB) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.bzs_get_order(TEXT),public.bzs_orders(),public.bzs_seller_order_action(TEXT,TEXT,JSONB),public.bzs_partner_order_event(TEXT,TEXT,TEXT,JSONB) TO authenticated;
COMMIT;
