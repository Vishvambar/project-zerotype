-- TEST-ONLY PROPOSAL. Not in migrations and not reachable through PostgREST,
-- the deployed Edge handler or a phone. Load only in a disposable SQL fixture.
-- Do not execute on staging/production. No Storage bucket, signed capability,
-- transfer, queue, public RPC, or worker permission is created by this file.
BEGIN;

CREATE TABLE bzs_private.staged_upload_attempts_v1 (
 attempt_id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
 session_id TEXT NOT NULL,
 slot INTEGER NOT NULL,
 request_key TEXT NOT NULL CHECK(request_key ~ '^[A-Za-z0-9_.:-]{1,128}$'),
 attempt_no INTEGER NOT NULL CHECK(attempt_no BETWEEN 1 AND 3),
 stage_key TEXT NOT NULL UNIQUE,
 phase TEXT NOT NULL CHECK(phase IN ('OPEN','VERIFIED','PROMOTED','REJECTED')),
 rejection TEXT CHECK(rejection IN ('HASH_MISMATCH','SIZE_MISMATCH','MIME_MISMATCH','ABANDONED','SIZE_LIMIT','EMPTY_OBJECT')),
 created_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
 verified_at TIMESTAMPTZ,
 promoted_at TIMESTAMPTZ,
 FOREIGN KEY(session_id,slot) REFERENCES bzs_private.intake_objects(session_id,slot),
 UNIQUE(session_id,slot,request_key),
 UNIQUE(session_id,slot,attempt_no),
 CHECK((phase='REJECTED')=(rejection IS NOT NULL)),
 CHECK((phase IN ('VERIFIED','PROMOTED'))=(verified_at IS NOT NULL)),
 CHECK((phase='PROMOTED')=(promoted_at IS NOT NULL))
);
-- A rejected attempt remains evidence, but never occupies the active slot.
CREATE UNIQUE INDEX staged_upload_active_v1 ON bzs_private.staged_upload_attempts_v1(session_id,slot)
 WHERE phase IN ('OPEN','VERIFIED','PROMOTED');
ALTER TABLE bzs_private.staged_upload_attempts_v1 ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON bzs_private.staged_upload_attempts_v1 FROM PUBLIC,anon,authenticated,service_role;

-- Reuse the existing immutable raw manifest and consent audit. Do not trust
-- a supplied seller identity. Keep the lock order of the current raw planner:
-- active principal, seller/session privacy lock, shared session manifest lock.
CREATE FUNCTION bzs_private.staged_actor_v1(p_user UUID,p_session TEXT,p_authorization TEXT)
RETURNS TEXT LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE actor TEXT;
BEGIN
 actor:=bzs_private.actor_for_verified_user(p_user);
 PERFORM bzs_private.assert_ai_consent(actor,p_session);
 PERFORM pg_advisory_xact_lock(hashtextextended(p_session,17));
 IF NOT EXISTS(SELECT 1 FROM bzs_private.intake_sessions s
   WHERE s.session_id=p_session AND s.seller_id=actor)
 OR NOT EXISTS(SELECT 1 FROM bzs_private.intake_authorizations a
   WHERE a.attempt_id=p_authorization AND a.session_id=p_session AND a.seller_id=actor
    AND a.notice_version='artisan-intake-v2-storage')
 THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='AI_LISTING_NOT_AUTHORIZED'; END IF;
 RETURN actor;
END $$;

-- Internal projection for a trusted worker, not a phone response. No signed
-- URL, customer story or media data is included. Paths are server allocations.
CREATE FUNCTION bzs_private.staged_projection_v1(p_attempt UUID)
RETURNS JSONB LANGUAGE sql SECURITY DEFINER SET search_path='' AS $$
 SELECT jsonb_build_object('session_id',a.session_id,'slot',a.slot,'attempt_id',a.attempt_id,
 'attempt_no',a.attempt_no,'stage_key',a.stage_key,'canonical_key',o.object_key,
 'expected_sha256',o.sha256,'expected_bytes',o.bytes,'expected_mime','application/octet-stream',
 'phase',a.phase,'rejection',a.rejection)
 FROM bzs_private.staged_upload_attempts_v1 a JOIN bzs_private.intake_objects o
  ON o.session_id=a.session_id AND o.slot=a.slot WHERE a.attempt_id=p_attempt
$$;

-- Recover latest per-file checkpoints after app/worker restart without ever
-- re-creating the manifest or issuing an upload capability.
CREATE FUNCTION bzs_private.staged_snapshot_v1(p_user UUID,p_session TEXT,p_authorization TEXT)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE manifest_phase TEXT; files JSONB;
BEGIN
 PERFORM bzs_private.staged_actor_v1(p_user,p_session,p_authorization);
 SELECT phase INTO manifest_phase FROM bzs_private.intake_sessions WHERE session_id=p_session;
 SELECT jsonb_agg(jsonb_build_object('slot',o.slot,'expected_sha256',o.sha256,
 'expected_bytes',o.bytes,'latest_attempt',bzs_private.staged_projection_v1(a.attempt_id)) ORDER BY o.slot)
 INTO files FROM bzs_private.intake_objects o LEFT JOIN LATERAL
 (SELECT v.attempt_id FROM bzs_private.staged_upload_attempts_v1 v
  WHERE v.session_id=o.session_id AND v.slot=o.slot ORDER BY v.attempt_no DESC LIMIT 1) a ON TRUE
 WHERE o.session_id=p_session;
 RETURN jsonb_build_object('session_id',p_session,'manifest_phase',manifest_phase,'files',files);
END $$;

-- One active attempt per manifest slot, exact request-key replay and a
-- conservative 3-attempt ceiling. A rejected path is never reused/overwritten.
-- The ceiling is NOT a paid quota reservation or a storage cleanup policy.
CREATE FUNCTION bzs_private.staged_plan_slot_v1(p_user UUID,p_session TEXT,p_authorization TEXT,p_slot INTEGER,p_key TEXT)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE actor TEXT; file bzs_private.intake_objects%ROWTYPE; saved bzs_private.staged_upload_attempts_v1%ROWTYPE;
 next_no INTEGER; aid UUID;
BEGIN
 actor:=bzs_private.staged_actor_v1(p_user,p_session,p_authorization);
 IF p_slot IS NULL OR p_key IS NULL OR p_key !~ '^[A-Za-z0-9_.:-]{1,128}$'
 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_STAGING_COMMAND'; END IF;
 SELECT * INTO file FROM bzs_private.intake_objects WHERE session_id=p_session AND slot=p_slot;
 IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_STAGING_SLOT'; END IF;
 SELECT * INTO saved FROM bzs_private.staged_upload_attempts_v1 a
  WHERE a.session_id=p_session AND a.slot=p_slot AND a.request_key=p_key;
 IF FOUND THEN RETURN bzs_private.staged_projection_v1(saved.attempt_id); END IF;
 IF EXISTS(SELECT 1 FROM bzs_private.intake_sessions WHERE session_id=p_session AND phase='ARCHIVED')
 THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='MANIFEST_ALREADY_ARCHIVED'; END IF;
 IF EXISTS(SELECT 1 FROM bzs_private.staged_upload_attempts_v1 a
   WHERE a.session_id=p_session AND a.slot=p_slot AND a.phase IN ('OPEN','VERIFIED','PROMOTED'))
 THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='STAGING_SLOT_ACTIVE'; END IF;
 SELECT coalesce(max(attempt_no),0)+1 INTO next_no FROM bzs_private.staged_upload_attempts_v1
 WHERE session_id=p_session AND slot=p_slot;
 IF next_no>3 THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='STAGING_ATTEMPT_LIMIT'; END IF;
 aid:=gen_random_uuid();
 INSERT INTO bzs_private.staged_upload_attempts_v1(attempt_id,session_id,slot,request_key,attempt_no,stage_key,phase)
 VALUES(aid,p_session,p_slot,p_key,next_no,actor||'/'||p_session||'/'||p_slot||'/'||aid||'/'||file.sha256,'OPEN');
 RETURN bzs_private.staged_projection_v1(aid);
END $$;

-- Explicit closure for a trusted worker after safely diagnosing an unusable
-- OPEN attempt. Preserve its path/evidence; this does not revoke any future
-- signed capability or delete bytes. REJECTED is terminal and replay-safe.
CREATE FUNCTION bzs_private.staged_reject_open_v1(p_user UUID,p_session TEXT,p_authorization TEXT,p_attempt UUID,p_reason TEXT)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE saved bzs_private.staged_upload_attempts_v1%ROWTYPE;
BEGIN
 PERFORM bzs_private.staged_actor_v1(p_user,p_session,p_authorization);
 IF p_reason IS NULL OR p_reason NOT IN ('ABANDONED','MIME_MISMATCH','SIZE_LIMIT','EMPTY_OBJECT')
 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_STAGING_REASON'; END IF;
 SELECT * INTO saved FROM bzs_private.staged_upload_attempts_v1 WHERE session_id=p_session AND attempt_id=p_attempt;
 IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='AI_LISTING_NOT_AUTHORIZED'; END IF;
 IF saved.phase='REJECTED' AND saved.rejection=p_reason THEN RETURN bzs_private.staged_projection_v1(p_attempt); END IF;
 IF saved.phase<>'OPEN' THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='STAGING_STATE_CONFLICT'; END IF;
 UPDATE bzs_private.staged_upload_attempts_v1 SET phase='REJECTED',rejection=p_reason WHERE attempt_id=p_attempt;
 RETURN bzs_private.staged_projection_v1(p_attempt);
END $$;

-- This proof must come from a trusted server reading actual private Storage
-- bytes, NOT a mobile digest or metadata alone. SQL verifies allocation and
-- object presence; hashing and provider I/O happen outside the transaction.
CREATE FUNCTION bzs_private.staged_verify_slot_v1(p_user UUID,p_session TEXT,p_authorization TEXT,p_attempt UUID,
 p_key TEXT,p_sha TEXT,p_bytes INTEGER,p_mime TEXT)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE saved bzs_private.staged_upload_attempts_v1%ROWTYPE; file bzs_private.intake_objects%ROWTYPE; reason TEXT;
BEGIN
 PERFORM bzs_private.staged_actor_v1(p_user,p_session,p_authorization);
 SELECT * INTO saved FROM bzs_private.staged_upload_attempts_v1 WHERE session_id=p_session AND attempt_id=p_attempt;
 IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='AI_LISTING_NOT_AUTHORIZED'; END IF;
 SELECT * INTO file FROM bzs_private.intake_objects WHERE session_id=p_session AND slot=saved.slot;
 IF p_key IS DISTINCT FROM saved.stage_key OR p_sha IS NULL OR p_sha !~ '^[0-9a-f]{64}$'
 OR p_bytes IS NULL OR p_bytes NOT BETWEEN 1 AND 8388608 OR p_mime IS NULL
 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_STAGED_PROOF'; END IF;
 IF NOT EXISTS(SELECT 1 FROM storage.objects o JOIN storage.buckets b ON b.id=o.bucket_id
  WHERE o.bucket_id='bzs-raw-staged' AND o.name=saved.stage_key AND b.public=false)
 THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='STAGED_OBJECT_UNAVAILABLE'; END IF;
 IF p_mime<>'application/octet-stream' THEN reason:='MIME_MISMATCH';
 ELSIF p_bytes<>file.bytes THEN reason:='SIZE_MISMATCH';
 ELSIF p_sha<>file.sha256 THEN reason:='HASH_MISMATCH'; END IF;
 IF saved.phase='REJECTED' THEN
  IF reason=saved.rejection THEN RETURN bzs_private.staged_projection_v1(p_attempt); END IF;
  RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='STAGING_STATE_CONFLICT';
 END IF;
 IF saved.phase IN ('VERIFIED','PROMOTED') THEN
  IF reason IS NULL THEN RETURN bzs_private.staged_projection_v1(p_attempt); END IF;
  RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='STAGING_PROOF_CONFLICT';
 END IF;
 IF reason IS NOT NULL THEN
  UPDATE bzs_private.staged_upload_attempts_v1 SET phase='REJECTED',rejection=reason WHERE attempt_id=p_attempt;
 ELSE
  UPDATE bzs_private.staged_upload_attempts_v1 SET phase='VERIFIED',verified_at=clock_timestamp() WHERE attempt_id=p_attempt;
 END IF;
 RETURN bzs_private.staged_projection_v1(p_attempt);
END $$;

-- Record successful canonical promotion only after a separate exact
-- server-read proof of the immutable raw object. No copy or deletion is done
-- by this function; ambiguous copy ACK can be recovered by the readback.
CREATE FUNCTION bzs_private.staged_promote_slot_v1(p_user UUID,p_session TEXT,p_authorization TEXT,p_attempt UUID,
 p_key TEXT,p_sha TEXT,p_bytes INTEGER,p_mime TEXT)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE saved bzs_private.staged_upload_attempts_v1%ROWTYPE; file bzs_private.intake_objects%ROWTYPE;
BEGIN
 PERFORM bzs_private.staged_actor_v1(p_user,p_session,p_authorization);
 SELECT * INTO saved FROM bzs_private.staged_upload_attempts_v1 WHERE session_id=p_session AND attempt_id=p_attempt;
 IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='AI_LISTING_NOT_AUTHORIZED'; END IF;
 IF saved.phase NOT IN ('VERIFIED','PROMOTED') THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='STAGING_STATE_CONFLICT'; END IF;
 SELECT * INTO file FROM bzs_private.intake_objects WHERE session_id=p_session AND slot=saved.slot;
 IF p_key IS DISTINCT FROM file.object_key OR p_sha IS DISTINCT FROM file.sha256
 OR p_bytes IS DISTINCT FROM file.bytes OR p_mime IS DISTINCT FROM 'application/octet-stream'
 THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='CANONICAL_PROOF_MISMATCH'; END IF;
 IF NOT EXISTS(SELECT 1 FROM storage.objects o JOIN storage.buckets b ON b.id=o.bucket_id
  WHERE o.bucket_id='bzs-raw' AND o.name=file.object_key AND b.public=false)
 THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='RAW_STORAGE_UNAVAILABLE'; END IF;
 IF saved.phase='VERIFIED' THEN
  UPDATE bzs_private.staged_upload_attempts_v1 SET phase='PROMOTED',promoted_at=clock_timestamp() WHERE attempt_id=p_attempt;
 END IF;
 RETURN bzs_private.staged_projection_v1(p_attempt);
END $$;

-- Every original in the exact existing manifest must have been promoted.
-- The old raw finalizer additionally confirms every canonical object exists.
-- No AI dispatch; a future worker must recheck consent and actual bytes before
-- submitting the session. Direct legacy intake is NOT switched to this path.
CREATE FUNCTION bzs_private.staged_finalize_v1(p_user UUID,p_session TEXT,p_authorization TEXT)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN
 PERFORM bzs_private.staged_actor_v1(p_user,p_session,p_authorization);
 IF EXISTS(SELECT 1 FROM bzs_private.intake_objects o WHERE o.session_id=p_session AND NOT EXISTS(
  SELECT 1 FROM bzs_private.staged_upload_attempts_v1 a WHERE a.session_id=o.session_id AND a.slot=o.slot AND a.phase='PROMOTED'))
 THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='STAGING_MANIFEST_INCOMPLETE'; END IF;
 RETURN bzs_private.bzs_trusted_raw_finalize(p_user,p_session,p_authorization);
END $$;

-- No runtime role granted access, including service_role. A disposable test
-- explicitly grants EXECUTE on selected entrypoints to a dedicated TEST role.
REVOKE ALL ON FUNCTION bzs_private.staged_actor_v1(UUID,TEXT,TEXT),
 bzs_private.staged_projection_v1(UUID),bzs_private.staged_snapshot_v1(UUID,TEXT,TEXT),
 bzs_private.staged_plan_slot_v1(UUID,TEXT,TEXT,INTEGER,TEXT),bzs_private.staged_reject_open_v1(UUID,TEXT,TEXT,UUID,TEXT),
 bzs_private.staged_verify_slot_v1(UUID,TEXT,TEXT,UUID,TEXT,TEXT,INTEGER,TEXT),
 bzs_private.staged_promote_slot_v1(UUID,TEXT,TEXT,UUID,TEXT,TEXT,INTEGER,TEXT),
 bzs_private.staged_finalize_v1(UUID,TEXT,TEXT) FROM PUBLIC,anon,authenticated,service_role;

COMMIT;
