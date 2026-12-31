-- Stage 9: consistent read projections and non-mutating operational reconciliation.
BEGIN;
-- Read-only projection helpers see one statement snapshot, including nested
-- summary queries. Writes still acquire the common seller row lock.
ALTER FUNCTION bzs_private.product_projection(TEXT,TEXT) STABLE;
ALTER FUNCTION bzs_private.reserved_order_projection(TEXT,TEXT) STABLE;
ALTER FUNCTION bzs_private.order_projection(TEXT,TEXT) STABLE;
ALTER FUNCTION bzs_private.case_projection(TEXT,TEXT,TEXT,TEXT) STABLE;
ALTER FUNCTION bzs_private.case_list(TEXT,TEXT,TEXT,TEXT) STABLE;
ALTER FUNCTION bzs_private.public_product(TEXT,TEXT) STABLE;
ALTER FUNCTION bzs_private.statement_projection(TEXT,TEXT,BIGINT) STABLE;
ALTER FUNCTION bzs_private.statement_history(TEXT,TEXT) STABLE;
ALTER FUNCTION bzs_private.support_projection(TEXT,TEXT) STABLE;
ALTER FUNCTION bzs_private.support_list(TEXT) STABLE;
CREATE FUNCTION bzs_private.operations(p_seller TEXT,p_hours INTEGER) RETURNS JSONB LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
DECLARE cutoff TIMESTAMPTZ; result JSONB;
BEGIN
 IF p_hours IS NULL OR p_hours NOT BETWEEN 1 AND 168 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_RECONCILIATION_WINDOW'; END IF;
 cutoff:=current_timestamp-make_interval(hours=>p_hours);
 WITH cancelled AS (
  SELECT l.seller_id,l.order_id,l.catalog_id,sum(l.quantity) AS cancelled_qty
  FROM bzs_private.commerce_cancel_lines l JOIN bzs_private.commerce_cancel_cases c
  ON c.seller_id=l.seller_id AND c.order_id=l.order_id AND c.case_id=l.case_id
  WHERE c.state='CONFIRMED' AND c.seller_id=p_seller GROUP BY l.seller_id,l.order_id,l.catalog_id
 ), open_allocations AS (
  SELECT l.catalog_id,sum(l.quantity-coalesce(c.cancelled_qty,0)) AS expected_reserved
  FROM bzs_private.commerce_order_lines l JOIN bzs_private.commerce_orders o
  ON l.seller_id=o.seller_id AND l.order_id=o.order_id
  LEFT JOIN cancelled c ON c.seller_id=l.seller_id AND c.order_id=l.order_id AND c.catalog_id=l.catalog_id
  WHERE l.seller_id=p_seller AND o.state IN ('RESERVED','ACCEPTED','PACKED') GROUP BY l.catalog_id
 ), mismatches AS (
  SELECT p.catalog_id,p.on_hand,p.reserved,coalesce(a.expected_reserved,0) AS expected_reserved
  FROM bzs_private.commerce_products p LEFT JOIN open_allocations a ON p.catalog_id=a.catalog_id
  WHERE p.seller_id=p_seller AND p.reserved<>coalesce(a.expected_reserved,0)
 ), aged_orders AS (
  SELECT order_id,state,created_at,cancel_requested,revision FROM bzs_private.commerce_orders o
  WHERE o.seller_id=p_seller AND o.state IN ('RESERVED','ACCEPTED','PACKED') AND o.created_at::timestamptz<cutoff
 ), totals AS (
  SELECT (SELECT count(*) FROM mismatches) AS mismatch_count,
   (SELECT count(*) FROM aged_orders) AS aged_order_count,
   (SELECT count(*) FROM bzs_private.commerce_orders o WHERE o.seller_id=p_seller AND o.state IN ('RESERVED','ACCEPTED','PACKED')
    AND (o.cancel_requested=1 OR EXISTS(SELECT 1 FROM bzs_private.commerce_cancel_cases c WHERE c.seller_id=o.seller_id AND c.order_id=o.order_id AND c.state='REQUESTED'))) AS cancel_count,
   (SELECT count(*) FROM bzs_private.commerce_outbox e WHERE e.seller_id=p_seller AND e.state='PENDING') AS pending_count,
   (SELECT count(*) FROM bzs_private.commerce_outbox e WHERE e.seller_id=p_seller AND e.state='PENDING' AND e.created_at::timestamptz<cutoff) AS aged_event_count,
   (SELECT count(*) FROM bzs_private.commerce_outbox e JOIN bzs_private.commerce_orders o ON e.seller_id=o.seller_id AND e.entity_id=o.order_id
    WHERE e.seller_id=p_seller AND e.state='PENDING' AND e.kind IN ('ORDER_ACCEPTED','ORDER_PACKED','ORDER_CANCEL_REQUEST','ORDER_ITEM_CANCEL_REQUEST') AND o.state='CANCELLED') AS cancelled_event_count
 )
 SELECT jsonb_build_object(
 'seller_id',p_seller,'as_of',bzs_private.utc_stamp(),'older_than_hours',p_hours,
 'reservation_mismatch_count',mismatch_count,'reservation_mismatches',(SELECT coalesce(jsonb_agg(to_jsonb(m) ORDER BY m.catalog_id COLLATE "C"),'[]'::jsonb) FROM (SELECT * FROM mismatches ORDER BY catalog_id COLLATE "C" LIMIT 50)m),
 'aged_open_order_count',aged_order_count,'aged_open_orders',(SELECT coalesce(jsonb_agg(to_jsonb(o) ORDER BY o.created_at,o.order_id COLLATE "C"),'[]'::jsonb) FROM(SELECT * FROM aged_orders ORDER BY created_at,order_id COLLATE "C" LIMIT 50)o),
 'cancel_requested_count',cancel_count,'pending_event_count',pending_count,'aged_pending_event_count',aged_event_count,
 'cancelled_order_pending_event_count',cancelled_event_count,'requires_attention',(mismatch_count+aged_order_count+cancel_count+aged_event_count+cancelled_event_count)>0)
 INTO result FROM totals;
 RETURN result;
END $$;
CREATE FUNCTION public.bzs_operations(p_hours INTEGER DEFAULT 24) RETURNS JSONB LANGUAGE sql SECURITY DEFINER SET search_path='' AS $$
 SELECT bzs_private.operations(bzs_private.seller_actor(),p_hours)
$$;
CREATE FUNCTION public.bzs_partner_operations(p_seller TEXT,p_hours INTEGER DEFAULT 24) RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN
 PERFORM bzs_private.require_partner(p_seller,bzs_private.partner_actor());RETURN bzs_private.operations(p_seller,p_hours);
END $$;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA bzs_private FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.bzs_operations(INTEGER),public.bzs_partner_operations(TEXT,INTEGER) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.bzs_operations(INTEGER),public.bzs_partner_operations(TEXT,INTEGER) TO authenticated;
COMMIT;
