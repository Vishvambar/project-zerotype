-- Test-only partner simulator. No fixtures, accounts, or privileges are enabled by
-- migrations. Run only in a dedicated synthetic Supabase staging project.
-- Calls use the real merchant command functions and the original authenticated
-- partner subject; no service-role browser key, impersonation, or fake payments.
BEGIN;
CREATE TABLE bzs_private.simulator_settings(
 singleton BOOLEAN PRIMARY KEY DEFAULT TRUE CHECK(singleton),
 enabled BOOLEAN NOT NULL DEFAULT FALSE
);
INSERT INTO bzs_private.simulator_settings VALUES(TRUE,FALSE);
CREATE TABLE bzs_private.simulator_fixtures(
 seller_id TEXT PRIMARY KEY REFERENCES bzs_private.commerce_enrollments(seller_id),
 partner_id TEXT NOT NULL,
 CHECK(seller_id ~ '^sim-[a-z0-9-]{1,80}$'),
 CHECK(partner_id ~ '^sim-[a-z0-9-]{1,80}$')
);
ALTER TABLE bzs_private.simulator_settings ENABLE ROW LEVEL SECURITY;
ALTER TABLE bzs_private.simulator_fixtures ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON bzs_private.simulator_settings,bzs_private.simulator_fixtures FROM PUBLIC,anon,authenticated;

CREATE FUNCTION bzs_private.simulator_partner() RETURNS TEXT
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE actor TEXT; enabled BOOLEAN;
BEGIN
 SELECT s.enabled INTO enabled FROM bzs_private.simulator_settings s WHERE singleton FOR SHARE;
 IF enabled IS DISTINCT FROM TRUE THEN
  RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='SIMULATOR_DISABLED';
 END IF;
 actor:=bzs_private.partner_actor();
 IF actor !~ '^sim-[a-z0-9-]{1,80}$' OR
    NOT EXISTS(SELECT 1 FROM bzs_private.simulator_fixtures f WHERE f.partner_id=actor) OR
    EXISTS(SELECT 1 FROM bzs_private.commerce_enrollments e WHERE e.partner_id=actor AND
      NOT EXISTS(SELECT 1 FROM bzs_private.simulator_fixtures f WHERE f.seller_id=e.seller_id AND f.partner_id=actor))
 THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='SIMULATOR_FIXTURE_REQUIRED'; END IF;
 RETURN actor;
END $$;

CREATE FUNCTION public.bzs_simulator_scope() RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE actor TEXT; fixtures JSONB;
BEGIN
 actor:=bzs_private.simulator_partner();
 SELECT coalesce(jsonb_agg(f.seller_id ORDER BY f.seller_id),'[]'::jsonb) INTO fixtures
 FROM bzs_private.simulator_fixtures f JOIN bzs_private.commerce_enrollments e USING(seller_id)
 WHERE f.partner_id=actor AND e.partner_id=actor;
 RETURN jsonb_build_object('mode','SYNTHETIC_ONLY','partner_id',actor,'sellers',fixtures);
END $$;

CREATE FUNCTION public.bzs_simulator_action(p_seller TEXT,p_action TEXT,p_target TEXT,p_case TEXT,p_key TEXT,p_body JSONB)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE actor TEXT; assigned TEXT;
BEGIN
 actor:=bzs_private.simulator_partner();
 -- Lock the exact fixture and enrollment until the reused RPC completes.
 PERFORM 1 FROM bzs_private.simulator_fixtures f WHERE f.seller_id=p_seller AND f.partner_id=actor FOR SHARE;
 IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='SIMULATOR_FIXTURE_REQUIRED'; END IF;
 SELECT e.partner_id INTO assigned FROM bzs_private.commerce_enrollments e WHERE e.seller_id=p_seller FOR UPDATE;
 IF assigned IS DISTINCT FROM actor THEN RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='SIMULATOR_FIXTURE_REQUIRED'; END IF;
 IF jsonb_typeof(p_body) IS DISTINCT FROM 'object' OR octet_length(p_body::text)>65536 OR
    (p_target IS NOT NULL AND p_target !~ '^[A-Za-z0-9_.:-]{1,128}$') OR
    (p_case IS NOT NULL AND p_case !~ '^[A-Za-z0-9_.:-]{1,128}$')
 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_COMMAND'; END IF;
 -- Explicitly enumerated read operations; never a general RPC proxy.
 IF p_action IN ('catalogue','orders','events','support','operations','order','cancellations','returns','statements') THEN
  IF p_body<>'{}'::jsonb OR p_key IS NOT NULL OR p_case IS NOT NULL THEN
   RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_COMMAND'; END IF;
  IF p_action IN ('catalogue','orders','events','support','operations') AND p_target IS NOT NULL THEN
   RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_COMMAND'; END IF;
  IF p_action IN ('order','cancellations','returns','statements') AND p_target IS NULL THEN
   RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_COMMAND'; END IF;
  CASE p_action
   WHEN 'catalogue' THEN RETURN public.bzs_partner_records(p_seller,'catalogue',NULL,100);
   WHEN 'orders' THEN RETURN public.bzs_partner_records(p_seller,'orders',NULL,100);
   WHEN 'events' THEN RETURN public.bzs_partner_events(p_seller,NULL,100);
   WHEN 'support' THEN RETURN public.bzs_partner_support_list(p_seller);
   WHEN 'operations' THEN RETURN public.bzs_partner_operations(p_seller,24);
   WHEN 'order' THEN RETURN public.bzs_partner_order(p_seller,p_target);
   WHEN 'cancellations' THEN RETURN public.bzs_partner_cases(p_seller,p_target,'cancel');
   WHEN 'returns' THEN RETURN public.bzs_partner_cases(p_seller,p_target,'return');
   WHEN 'statements' THEN RETURN public.bzs_partner_statements(p_seller,p_target);
  END CASE;
 END IF;
 IF p_key IS NULL OR p_key !~ '^sim-[a-zA-Z0-9_.:-]{1,100}$' THEN
  RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='SIMULATOR_COMMAND_PREFIX_REQUIRED'; END IF;
 IF p_action='reserve' THEN
  IF p_target IS NOT NULL OR p_case IS NOT NULL OR
     coalesce(p_body->>'order_id','') !~ '^sim-[a-zA-Z0-9_.:-]{1,100}$' THEN
   RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_COMMAND'; END IF;
  RETURN public.bzs_reserve_order(p_seller,p_key,p_body);
 END IF;
 IF p_target IS NULL THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_COMMAND'; END IF;
 IF p_action IN ('cancel_request','cancel_resolve','return_request','return_event') THEN
  IF p_case IS NULL THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_COMMAND'; END IF;
  RETURN public.bzs_partner_case_command(p_seller,p_target,p_case,p_key,p_action,p_body);
 END IF;
 IF p_case IS NOT NULL THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_COMMAND'; END IF;
 CASE p_action
  WHEN 'visibility_result' THEN
   IF p_body->>'external_id' IS NOT NULL AND p_body->>'external_id' !~ '^sim-[a-zA-Z0-9_.:-]{1,100}$' THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_COMMAND'; END IF;
   RETURN public.bzs_visibility_result(p_seller,p_target,p_key,p_body);
  WHEN 'ack_event' THEN
   IF p_body<>'{}'::jsonb THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_COMMAND'; END IF;
   RETURN public.bzs_ack_event(p_seller,p_target,p_key);
  WHEN 'order_event' THEN RETURN public.bzs_partner_order_event(p_seller,p_target,p_key,p_body);
  WHEN 'statement' THEN
   IF coalesce(p_body->>'statement_ref','') !~ '^sim-[a-zA-Z0-9_.:-]{1,100}$' OR
      (p_body->>'payout_ref' IS NOT NULL AND p_body->>'payout_ref' !~ '^sim-[a-zA-Z0-9_.:-]{1,100}$') THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_COMMAND'; END IF;
   RETURN public.bzs_report_statement(p_seller,p_target,p_key,p_body);
  WHEN 'support_action' THEN RETURN public.bzs_partner_support_action(p_seller,p_target,p_key,p_body);
  ELSE RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='SIMULATOR_ACTION_NOT_ALLOWED';
 END CASE;
END $$;
REVOKE ALL ON FUNCTION bzs_private.simulator_partner() FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.bzs_simulator_scope(),public.bzs_simulator_action(TEXT,TEXT,TEXT,TEXT,TEXT,JSONB) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.bzs_simulator_scope(),public.bzs_simulator_action(TEXT,TEXT,TEXT,TEXT,TEXT,JSONB) TO authenticated;
COMMIT;
