-- TEST-ONLY extension of manifest_checkpoint_v1.sql; outside migrations.
-- Load in a disposable fixture ONLY. No public new RPC, grants to runtime roles,
-- storage bucket/capability, live writes or dispatch. Replaces existing legacy
-- wrappers ONLY in the fixture to prove the transport-mode fence.
BEGIN;
-- Fail immediately outside the explicitly constructed disposable test role.
-- This is an extra guard, not an authorization mechanism or a migration.
DO $$ BEGIN
 IF NOT EXISTS(SELECT 1 FROM pg_roles WHERE rolname='bzs_checkpoint_fixture_worker' AND NOT rolcanlogin)
 THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='FIXTURE_ONLY_PROPOSAL'; END IF;
END $$;
CREATE TABLE bzs_private.intake_transport_claims_v1 (
 session_id TEXT PRIMARY KEY REFERENCES bzs_private.intake_sessions(session_id),
 seller_id TEXT NOT NULL REFERENCES bzs_private.commerce_enrollments(seller_id),
 mode TEXT NOT NULL CHECK(mode IN ('LEGACY','STAGED')),
 created_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
 abandoned_at TIMESTAMPTZ,
 CHECK(mode='STAGED' OR abandoned_at IS NULL)
);
-- Pre-existing manifests belong to the legacy path and cannot be adopted.
INSERT INTO bzs_private.intake_transport_claims_v1(session_id,seller_id,mode)
 SELECT session_id,seller_id,'LEGACY' FROM bzs_private.intake_sessions;
ALTER TABLE bzs_private.intake_transport_claims_v1 ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON bzs_private.intake_transport_claims_v1 FROM PUBLIC,anon,authenticated,service_role;
-- Even a mistaken trusted UPDATE cannot switch modes or reopen an abandoned
-- manifest. An operator-level schema override is outside this contract.
CREATE FUNCTION bzs_private.transport_claim_guard_v1() RETURNS TRIGGER LANGUAGE plpgsql SET search_path='' AS $$
BEGIN
 IF NEW.session_id IS DISTINCT FROM OLD.session_id OR NEW.seller_id IS DISTINCT FROM OLD.seller_id
 OR NEW.mode IS DISTINCT FROM OLD.mode OR NEW.created_at IS DISTINCT FROM OLD.created_at
 OR (OLD.abandoned_at IS NOT NULL AND NEW.abandoned_at IS DISTINCT FROM OLD.abandoned_at)
 THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='INTAKE_MODE_IMMUTABLE'; END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER transport_claim_guard_v1 BEFORE UPDATE ON bzs_private.intake_transport_claims_v1
 FOR EACH ROW EXECUTE FUNCTION bzs_private.transport_claim_guard_v1();
REVOKE ALL ON FUNCTION bzs_private.transport_claim_guard_v1() FROM PUBLIC,anon,authenticated,service_role;

-- Dedicated operator-reconciled budget slice for this staged protocol, NOT
-- the provider's total storage billing/usage or permission to buy capacity.
-- No defaults: no configured slice means fail closed.
CREATE TABLE bzs_private.upload_quota_config_v1 (
 singleton BOOLEAN PRIMARY KEY CHECK(singleton),
 global_limit BIGINT NOT NULL CHECK(global_limit BETWEEN 1 AND 1000000000000000),
 seller_limit BIGINT NOT NULL CHECK(seller_limit BETWEEN 1 AND global_limit),
 blocked BOOLEAN NOT NULL DEFAULT false,
 revision BIGINT NOT NULL DEFAULT 0 CHECK(revision>=0)
);
CREATE TABLE bzs_private.upload_quota_rows_v1 (
 reservation_id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
 session_id TEXT NOT NULL,
 seller_id TEXT NOT NULL REFERENCES bzs_private.commerce_enrollments(seller_id),
 slot INTEGER NOT NULL, kind TEXT NOT NULL CHECK(kind IN ('CANONICAL','STAGE')),
 attempt_id UUID UNIQUE REFERENCES bzs_private.staged_upload_attempts_v1(attempt_id),
 object_key TEXT,
 ceiling_bytes BIGINT NOT NULL CHECK(ceiling_bytes BETWEEN 1 AND 8388608),
 observed_bytes BIGINT NOT NULL DEFAULT 0 CHECK(observed_bytes BETWEEN 0 AND 1000000000000000),
 state TEXT NOT NULL DEFAULT 'HELD' CHECK(state IN ('HELD','RETAINED','RELEASED','ANOMALY')),
 charged_bytes BIGINT GENERATED ALWAYS AS
 (CASE WHEN state='RELEASED' THEN 0 WHEN state='RETAINED' THEN observed_bytes ELSE greatest(ceiling_bytes,observed_bytes) END) STORED,
 capability_fence_until TIMESTAMPTZ,
 released_at TIMESTAMPTZ,
 FOREIGN KEY(session_id,slot) REFERENCES bzs_private.intake_objects(session_id,slot),
 CHECK((kind='CANONICAL' AND attempt_id IS NULL AND object_key IS NOT NULL AND capability_fence_until IS NULL)
 OR (kind='STAGE' AND ceiling_bytes=8388608 AND ((attempt_id IS NULL AND object_key IS NULL AND capability_fence_until IS NULL)
 OR (attempt_id IS NOT NULL AND object_key IS NOT NULL)))),
 CHECK(state<>'RETAINED' OR observed_bytes BETWEEN 1 AND ceiling_bytes),
 CHECK(state<>'RELEASED' OR (observed_bytes=0 AND released_at IS NOT NULL))
);
CREATE UNIQUE INDEX one_canonical_quota_v1 ON bzs_private.upload_quota_rows_v1(session_id,slot) WHERE kind='CANONICAL';
CREATE UNIQUE INDEX one_pending_stage_quota_v1 ON bzs_private.upload_quota_rows_v1(session_id,slot) WHERE kind='STAGE' AND attempt_id IS NULL;
CREATE INDEX quota_seller_v1 ON bzs_private.upload_quota_rows_v1(seller_id);
ALTER TABLE bzs_private.upload_quota_config_v1 ENABLE ROW LEVEL SECURITY;
ALTER TABLE bzs_private.upload_quota_rows_v1 ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON bzs_private.upload_quota_config_v1,bzs_private.upload_quota_rows_v1 FROM PUBLIC,anon,authenticated,service_role;

-- Maintain the existing actor -> privacy -> session lock order. Reconciliation
-- may inspect only accounting metadata after withdrawal; it cannot process or
-- upload content. Deactivated principals fail closed.
CREATE FUNCTION bzs_private.transport_actor_v1(p_user UUID,p_session TEXT,p_auth TEXT,p_consent BOOLEAN)
RETURNS TEXT LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE actor TEXT;
BEGIN
 actor:=bzs_private.actor_for_verified_user(p_user);
 IF p_consent THEN PERFORM bzs_private.assert_ai_consent(actor,p_session);
 ELSE PERFORM bzs_private.privacy_lock(actor,p_session); END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended(p_session,17));
 IF NOT EXISTS(SELECT 1 FROM bzs_private.intake_authorizations a WHERE a.attempt_id=p_auth
 AND a.session_id=p_session AND a.seller_id=actor AND a.notice_version='artisan-intake-v2-storage')
 OR EXISTS(SELECT 1 FROM bzs_private.intake_sessions s WHERE s.session_id=p_session AND s.seller_id<>actor)
 THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='AI_LISTING_NOT_AUTHORIZED'; END IF;
 RETURN actor;
END $$;

CREATE FUNCTION bzs_private.transport_mode_v1(p_actor TEXT,p_session TEXT,p_mode TEXT,p_allow_abandoned BOOLEAN DEFAULT false)
RETURNS bzs_private.intake_transport_claims_v1 LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE saved bzs_private.intake_transport_claims_v1%ROWTYPE;
BEGIN
 SELECT * INTO saved FROM bzs_private.intake_transport_claims_v1 WHERE session_id=p_session AND seller_id=p_actor;
 IF NOT FOUND OR saved.mode IS DISTINCT FROM p_mode
 THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='INTAKE_TRANSPORT_CONFLICT'; END IF;
 IF saved.abandoned_at IS NOT NULL AND NOT p_allow_abandoned
 THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='STAGED_INTAKE_ABANDONED'; END IF;
 RETURN saved;
END $$;

-- Atomic claim+manifest, never update a chosen transport. The legacy path
-- cannot enter a staged manifest or vice versa, even with identical evidence.
CREATE FUNCTION bzs_private.transport_plan_v1(p_user UUID,p_session TEXT,p_auth TEXT,p_story TEXT,p_files JSONB,p_mode TEXT)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE actor TEXT; already BOOLEAN; result JSONB;
BEGIN
 IF p_mode IS NULL OR p_mode NOT IN ('LEGACY','STAGED') THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_INTAKE_MODE'; END IF;
 actor:=bzs_private.transport_actor_v1(p_user,p_session,p_auth,true);
 already:=EXISTS(SELECT 1 FROM bzs_private.intake_sessions s WHERE s.session_id=p_session);
 IF already THEN PERFORM bzs_private.transport_mode_v1(actor,p_session,p_mode,false); END IF;
 result:=bzs_private.bzs_trusted_raw_plan(p_user,p_session,p_auth,p_story,p_files);
 IF NOT already THEN
  INSERT INTO bzs_private.intake_transport_claims_v1(session_id,seller_id,mode) VALUES(p_session,actor,p_mode);
 END IF;
 RETURN result||jsonb_build_object('new_claim',NOT already);
END $$;

-- Existing public service-only wrappers are overridden in this test fixture
-- only. Production migrations and Edge handlers remain identical.
CREATE OR REPLACE FUNCTION public.bzs_trusted_raw_plan(p_user UUID,p_session TEXT,p_attempt TEXT,p_story TEXT,p_files JSONB)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN
 RETURN bzs_private.transport_plan_v1(p_user,p_session,p_attempt,p_story,p_files,'LEGACY')-'new_claim';
END $$;
CREATE OR REPLACE FUNCTION public.bzs_trusted_raw_finalize(p_user UUID,p_session TEXT,p_attempt TEXT)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE actor TEXT;
BEGIN
 actor:=bzs_private.transport_actor_v1(p_user,p_session,p_attempt,true);
 PERFORM bzs_private.transport_mode_v1(actor,p_session,'LEGACY',false);
 RETURN bzs_private.bzs_trusted_raw_finalize(p_user,p_session,p_attempt);
END $$;
CREATE OR REPLACE FUNCTION public.bzs_trusted_intake_admit(p_user UUID,p_session TEXT,p_kind TEXT,p_details JSONB DEFAULT '{}'::jsonb)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN
 PERFORM public.bzs_trusted_privacy_check(p_user,p_session);
 IF p_kind='retry' THEN
  PERFORM pg_advisory_xact_lock(hashtextextended(p_session,17));
  IF EXISTS(SELECT 1 FROM bzs_private.intake_sessions WHERE session_id=p_session)
   AND NOT EXISTS(SELECT 1 FROM bzs_private.intake_transport_claims_v1 WHERE session_id=p_session AND mode='LEGACY')
  THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='INTAKE_TRANSPORT_CONFLICT'; END IF;
 END IF;
 RETURN bzs_private.bzs_trusted_intake_admit(p_user,p_session,p_kind,p_details);
END $$;

CREATE OR REPLACE FUNCTION bzs_private.staged_actor_v1(p_user UUID,p_session TEXT,p_authorization TEXT)
RETURNS TEXT LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE actor TEXT;
BEGIN
 actor:=bzs_private.transport_actor_v1(p_user,p_session,p_authorization,true);
 PERFORM bzs_private.transport_mode_v1(actor,p_session,'STAGED',false);
 RETURN actor;
END $$;

-- All new reservations and settlement serialize on the same quota row,
-- after the session lock. Sum live charged bytes, not attempts or expected
-- phone SHA/size. This is a dedicated budget after actual-use reconciliation.
CREATE FUNCTION bzs_private.quota_lock_v1(p_allow_blocked BOOLEAN)
RETURNS bzs_private.upload_quota_config_v1 LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE cfg bzs_private.upload_quota_config_v1%ROWTYPE;
BEGIN
 -- A versioned write, rather than just a row lock, also forces an older
 -- REPEATABLE READ writer to serialize/retry instead of reserving against a
 -- stale aggregate snapshot. At READ COMMITTED the later aggregate sees
 -- committed prior reservations. Transaction retries must be whole-command.
 UPDATE bzs_private.upload_quota_config_v1 SET revision=revision+1 WHERE singleton RETURNING * INTO cfg;
 IF NOT FOUND OR (cfg.blocked AND NOT p_allow_blocked)
 THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='UPLOAD_QUOTA_UNAVAILABLE'; END IF;
 RETURN cfg;
END $$;
CREATE FUNCTION bzs_private.quota_reserve_v1(p_actor TEXT,p_session TEXT,p_slot INTEGER,p_kind TEXT,p_attempt UUID,p_key TEXT,p_bytes BIGINT)
RETURNS VOID LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE cfg bzs_private.upload_quota_config_v1%ROWTYPE; total NUMERIC; own NUMERIC;
BEGIN
 cfg:=bzs_private.quota_lock_v1(false);
 SELECT coalesce(sum(charged_bytes),0),coalesce(sum(charged_bytes) FILTER(WHERE seller_id=p_actor),0)
 INTO total,own FROM bzs_private.upload_quota_rows_v1;
 IF total+p_bytes>cfg.global_limit OR own+p_bytes>cfg.seller_limit
 THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='UPLOAD_QUOTA_LIMIT'; END IF;
 INSERT INTO bzs_private.upload_quota_rows_v1(session_id,seller_id,slot,kind,attempt_id,object_key,ceiling_bytes)
 VALUES(p_session,p_actor,p_slot,p_kind,p_attempt,p_key,p_bytes);
END $$;

-- Reserve the full exact canonical manifest AND one conservative stage
-- bucket-limit allocation (8 MiB) per original before any upload attempt.
-- Failure rolls back manifest and transport claim as well as every hold.
CREATE FUNCTION bzs_private.staged_manifest_begin_v2(p_user UUID,p_session TEXT,p_authorization TEXT,p_story TEXT,p_files JSONB)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE plan JSONB; actor TEXT; file bzs_private.intake_objects%ROWTYPE;
BEGIN
 plan:=bzs_private.transport_plan_v1(p_user,p_session,p_authorization,p_story,p_files,'STAGED');
 actor:=bzs_private.staged_actor_v1(p_user,p_session,p_authorization);
 IF (plan->>'new_claim')::boolean THEN
  FOR file IN SELECT * FROM bzs_private.intake_objects WHERE session_id=p_session ORDER BY slot LOOP
   PERFORM bzs_private.quota_reserve_v1(actor,p_session,file.slot,'CANONICAL',NULL,file.object_key,file.bytes);
   PERFORM bzs_private.quota_reserve_v1(actor,p_session,file.slot,'STAGE',NULL,NULL,8388608);
  END LOOP;
 END IF;
 RETURN bzs_private.staged_snapshot_v1(p_user,p_session,p_authorization);
END $$;

ALTER FUNCTION bzs_private.staged_plan_slot_v1(UUID,TEXT,TEXT,INTEGER,TEXT) RENAME TO staged_plan_slot_unreserved_v1;
CREATE FUNCTION bzs_private.staged_plan_slot_v1(p_user UUID,p_session TEXT,p_authorization TEXT,p_slot INTEGER,p_key TEXT)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE actor TEXT; result JSONB; aid UUID; pending UUID;
BEGIN
 actor:=bzs_private.staged_actor_v1(p_user,p_session,p_authorization);
 result:=bzs_private.staged_plan_slot_unreserved_v1(p_user,p_session,p_authorization,p_slot,p_key);
 aid:=(result->>'attempt_id')::uuid;
 IF EXISTS(SELECT 1 FROM bzs_private.upload_quota_rows_v1 WHERE attempt_id=aid) THEN RETURN result; END IF;
 PERFORM bzs_private.quota_lock_v1(false);
 SELECT reservation_id INTO pending FROM bzs_private.upload_quota_rows_v1
 WHERE session_id=p_session AND slot=p_slot AND kind='STAGE' AND attempt_id IS NULL AND state='HELD';
 IF FOUND THEN
  UPDATE bzs_private.upload_quota_rows_v1 SET attempt_id=aid,object_key=result->>'stage_key' WHERE reservation_id=pending;
 ELSE
  PERFORM bzs_private.quota_reserve_v1(actor,p_session,p_slot,'STAGE',aid,result->>'stage_key',8388608);
 END IF;
 RETURN result;
END $$;

-- Owner-bound internal accounting snapshot, also after withdrawal/abandonment.
-- No content access or new processing is authorized by this read.
CREATE FUNCTION bzs_private.quota_snapshot_v1(p_user UUID,p_session TEXT,p_auth TEXT)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE actor TEXT; claim bzs_private.intake_transport_claims_v1%ROWTYPE; rows JSONB; total NUMERIC;
BEGIN
 actor:=bzs_private.transport_actor_v1(p_user,p_session,p_auth,false);
 claim:=bzs_private.transport_mode_v1(actor,p_session,'STAGED',true);
 SELECT coalesce(jsonb_agg(to_jsonb(r) ORDER BY slot,kind,reservation_id),'[]'::jsonb),coalesce(sum(charged_bytes),0)
 INTO rows,total FROM bzs_private.upload_quota_rows_v1 r WHERE session_id=p_session AND seller_id=actor;
 RETURN jsonb_build_object('session_id',p_session,'mode',claim.mode,'abandoned_at',claim.abandoned_at,'charged_bytes',total,'reservations',rows);
END $$;

-- Future issuer must durably record a conservative expiry + in-flight safety
-- fence BEFORE any signed capability. No capability is actually minted here.
-- Exact replay cannot shorten/extend a fence or silently reopen a slot.
CREATE FUNCTION bzs_private.quota_fence_capability_v1(p_user UUID,p_session TEXT,p_auth TEXT,p_attempt UUID,p_until TIMESTAMPTZ)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE row bzs_private.upload_quota_rows_v1%ROWTYPE; cfg bzs_private.upload_quota_config_v1%ROWTYPE; total NUMERIC; own NUMERIC;
BEGIN
 PERFORM bzs_private.staged_actor_v1(p_user,p_session,p_auth);
 cfg:=bzs_private.quota_lock_v1(false);
 SELECT * INTO row FROM bzs_private.upload_quota_rows_v1 WHERE session_id=p_session AND attempt_id=p_attempt;
 IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='AI_LISTING_NOT_AUTHORIZED'; END IF;
 SELECT coalesce(sum(charged_bytes),0),coalesce(sum(charged_bytes) FILTER(WHERE seller_id=row.seller_id),0)
 INTO total,own FROM bzs_private.upload_quota_rows_v1;
 IF total>cfg.global_limit OR own>cfg.seller_limit THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='UPLOAD_QUOTA_LIMIT'; END IF;
 IF row.state<>'HELD' OR NOT EXISTS(SELECT 1 FROM bzs_private.staged_upload_attempts_v1 a WHERE a.attempt_id=p_attempt AND a.phase='OPEN')
 THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='STAGING_STATE_CONFLICT'; END IF;
 IF NOT EXISTS(SELECT 1 FROM storage.buckets b JOIN bzs_private.intake_objects o ON o.session_id=p_session AND o.slot=row.slot
  WHERE b.id='bzs-raw-staged' AND b.public=false AND b.file_size_limit BETWEEN o.bytes AND row.ceiling_bytes
   AND b.allowed_mime_types=ARRAY['application/octet-stream'])
 THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='STAGING_BUCKET_LIMIT_UNVERIFIED'; END IF;
 IF EXISTS(SELECT 1 FROM storage.objects WHERE bucket_id='bzs-raw-staged' AND name=row.object_key)
 THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='STAGED_OBJECT_ALREADY_PRESENT'; END IF;
 IF row.capability_fence_until IS NOT NULL THEN
  IF row.capability_fence_until<=clock_timestamp() THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='CAPABILITY_FENCE_EXPIRED'; END IF;
  IF row.capability_fence_until IS DISTINCT FROM p_until THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='CAPABILITY_FENCE_CONFLICT'; END IF;
  RETURN to_jsonb(row);
 END IF;
 IF p_until IS NULL OR NOT isfinite(p_until) OR p_until<=clock_timestamp()
 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_CAPABILITY_FENCE'; END IF;
 UPDATE bzs_private.upload_quota_rows_v1 SET capability_fence_until=p_until
 WHERE reservation_id=row.reservation_id RETURNING * INTO row;
 RETURN to_jsonb(row);
END $$;

-- Explicitly close an unarchived manifest, preserving all rows and bytes;
-- no subsequent stage/legacy processing can proceed. Replay is immutable.
CREATE FUNCTION bzs_private.quota_abandon_manifest_v1(p_user UUID,p_session TEXT,p_auth TEXT)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE actor TEXT;
BEGIN
 actor:=bzs_private.transport_actor_v1(p_user,p_session,p_auth,false);
 PERFORM bzs_private.transport_mode_v1(actor,p_session,'STAGED',true);
 IF EXISTS(SELECT 1 FROM bzs_private.intake_sessions WHERE session_id=p_session AND phase='ARCHIVED')
 THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='MANIFEST_ALREADY_ARCHIVED'; END IF;
 UPDATE bzs_private.intake_transport_claims_v1 SET abandoned_at=coalesce(abandoned_at,clock_timestamp()) WHERE session_id=p_session;
 RETURN bzs_private.quota_snapshot_v1(p_user,p_session,p_auth);
END $$;

-- Reconcile only trusted provider observations after the operator has proven
-- the capability/in-flight transfer closed. Never execute a deletion. Object
-- metadata alone cannot prove actual bytes or absence of an in-flight upload.
-- Rejected/aborted files remain charged until provider-confirmed absence.
CREATE FUNCTION bzs_private.quota_reconcile_v1(p_user UUID,p_session TEXT,p_auth TEXT,p_reservation UUID,p_key TEXT,p_observed BIGINT,p_provider_closed BOOLEAN)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE actor TEXT; claim bzs_private.intake_transport_claims_v1%ROWTYPE; row bzs_private.upload_quota_rows_v1%ROWTYPE;
 phase TEXT; bucket TEXT; present BOOLEAN; safe BOOLEAN;
BEGIN
 actor:=bzs_private.transport_actor_v1(p_user,p_session,p_auth,false);
 claim:=bzs_private.transport_mode_v1(actor,p_session,'STAGED',true);
 PERFORM bzs_private.quota_lock_v1(true);
 SELECT * INTO row FROM bzs_private.upload_quota_rows_v1 WHERE reservation_id=p_reservation AND session_id=p_session AND seller_id=actor;
 IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='AI_LISTING_NOT_AUTHORIZED'; END IF;
 IF p_key IS DISTINCT FROM row.object_key OR p_observed IS NULL OR p_observed NOT BETWEEN 0 AND 1000000000000000
 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_QUOTA_PROOF'; END IF;
 bucket:=CASE WHEN row.kind='STAGE' THEN 'bzs-raw-staged' ELSE 'bzs-raw' END;
 present:=row.object_key IS NOT NULL AND EXISTS(SELECT 1 FROM storage.objects o JOIN storage.buckets b ON b.id=o.bucket_id WHERE o.bucket_id=bucket AND o.name=row.object_key AND b.public=false);
 IF row.object_key IS NOT NULL AND EXISTS(SELECT 1 FROM storage.objects o JOIN storage.buckets b ON b.id=o.bucket_id WHERE o.bucket_id=bucket AND o.name=row.object_key AND b.public=true)
 THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='QUOTA_PROVIDER_PROOF_MISMATCH'; END IF;
 IF present IS DISTINCT FROM (p_observed>0) THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='QUOTA_PROVIDER_PROOF_MISMATCH'; END IF;
 -- A trusted late/oversized/changed object observation freezes all new
 -- reservations and capabilities; persist the anomaly rather than rolling it
 -- back by throwing, and conservatively charge its observed bytes.
 IF row.state='ANOMALY' THEN
  IF p_observed>row.observed_bytes THEN
   UPDATE bzs_private.upload_quota_rows_v1 SET observed_bytes=p_observed WHERE reservation_id=p_reservation RETURNING * INTO row;
  END IF;
  RETURN to_jsonb(row);
 END IF;
 IF p_observed>row.ceiling_bytes OR (row.state='RELEASED' AND p_observed>0)
 OR (row.state='RETAINED' AND p_observed>0 AND p_observed<>row.observed_bytes)
 OR (row.kind='CANONICAL' AND p_observed>0 AND p_observed<>row.ceiling_bytes AND EXISTS(
  SELECT 1 FROM bzs_private.staged_upload_attempts_v1 a WHERE a.session_id=p_session AND a.slot=row.slot AND a.phase='PROMOTED'))
 THEN
  UPDATE bzs_private.upload_quota_config_v1 SET blocked=true WHERE singleton;
  UPDATE bzs_private.upload_quota_rows_v1 SET state='ANOMALY',observed_bytes=p_observed WHERE reservation_id=p_reservation RETURNING * INTO row;
  RETURN to_jsonb(row);
 END IF;
 IF p_provider_closed IS DISTINCT FROM true OR (row.capability_fence_until IS NOT NULL AND row.capability_fence_until>clock_timestamp())
 THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='CAPABILITY_NOT_CLOSED'; END IF;
 IF row.state='RELEASED' THEN RETURN to_jsonb(row); END IF;
 IF row.kind='STAGE' AND row.attempt_id IS NOT NULL THEN SELECT a.phase INTO phase FROM bzs_private.staged_upload_attempts_v1 a WHERE a.attempt_id=row.attempt_id;
 ELSIF row.kind='CANONICAL' THEN
  IF EXISTS(SELECT 1 FROM bzs_private.staged_upload_attempts_v1 a WHERE a.session_id=p_session AND a.slot=row.slot AND a.phase='PROMOTED') THEN phase:='PROMOTED'; END IF;
 END IF;
 IF p_observed>0 THEN
  safe:=claim.abandoned_at IS NOT NULL OR (row.kind='STAGE' AND phase IN ('VERIFIED','PROMOTED','REJECTED')) OR (row.kind='CANONICAL' AND phase='PROMOTED');
  IF NOT coalesce(safe,false) OR (row.kind='CANONICAL' AND phase='PROMOTED' AND p_observed<>row.ceiling_bytes)
  THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='QUOTA_STATE_CONFLICT'; END IF;
  UPDATE bzs_private.upload_quota_rows_v1 SET state='RETAINED',observed_bytes=p_observed WHERE reservation_id=p_reservation RETURNING * INTO row;
 ELSE
  safe:=claim.abandoned_at IS NOT NULL OR (row.kind='STAGE' AND phase IN ('REJECTED','PROMOTED'));
  IF NOT coalesce(safe,false) THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='QUOTA_STATE_CONFLICT'; END IF;
  UPDATE bzs_private.upload_quota_rows_v1 SET state='RELEASED',observed_bytes=0,released_at=clock_timestamp()
  WHERE reservation_id=p_reservation RETURNING * INTO row;
 END IF;
 RETURN to_jsonb(row);
END $$;

-- New private entrypoints have no runtime grant, including service_role.
REVOKE ALL ON FUNCTION bzs_private.transport_actor_v1(UUID,TEXT,TEXT,BOOLEAN),
 bzs_private.transport_mode_v1(TEXT,TEXT,TEXT,BOOLEAN),bzs_private.transport_plan_v1(UUID,TEXT,TEXT,TEXT,JSONB,TEXT),
 bzs_private.quota_lock_v1(BOOLEAN),bzs_private.quota_reserve_v1(TEXT,TEXT,INTEGER,TEXT,UUID,TEXT,BIGINT),
 bzs_private.staged_manifest_begin_v2(UUID,TEXT,TEXT,TEXT,JSONB),
 bzs_private.staged_plan_slot_v1(UUID,TEXT,TEXT,INTEGER,TEXT),bzs_private.quota_snapshot_v1(UUID,TEXT,TEXT),
 bzs_private.quota_fence_capability_v1(UUID,TEXT,TEXT,UUID,TIMESTAMPTZ),
 bzs_private.quota_abandon_manifest_v1(UUID,TEXT,TEXT),
 bzs_private.quota_reconcile_v1(UUID,TEXT,TEXT,UUID,TEXT,BIGINT,BOOLEAN)
 FROM PUBLIC,anon,authenticated,service_role;
COMMIT;
