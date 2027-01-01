-- FIXTURE ONLY: independently connected PostgreSQL exposed a consent race:
-- an advisory lock does not refresh a REPEATABLE READ MVCC snapshot.
-- This proposal keeps the existing lock order and makes known-session
-- consent checks and withdrawals versioned writers. Not a migration.
BEGIN;
DO $$ BEGIN
 IF NOT EXISTS(SELECT 1 FROM pg_roles WHERE rolname='bzs_checkpoint_fixture_worker' AND NOT rolcanlogin)
 THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='FIXTURE_ONLY_PROPOSAL'; END IF;
END $$;

CREATE TABLE bzs_private.intake_privacy_fence_v1(
 seller_id TEXT NOT NULL REFERENCES bzs_private.commerce_enrollments(seller_id),
 session_id TEXT NOT NULL,
 revision BIGINT NOT NULL DEFAULT 1 CHECK(revision>0),
 PRIMARY KEY(seller_id,session_id)
);
ALTER TABLE bzs_private.intake_privacy_fence_v1 ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON bzs_private.intake_privacy_fence_v1 FROM PUBLIC,anon,authenticated,service_role,bzs_checkpoint_fixture_worker;

-- Pre-existing authorization audit rows are the only backfill source.
INSERT INTO bzs_private.intake_privacy_fence_v1(seller_id,session_id)
 SELECT DISTINCT seller_id,session_id FROM bzs_private.intake_authorizations;

CREATE OR REPLACE FUNCTION bzs_private.privacy_lock(p_seller TEXT,p_session TEXT) RETURNS VOID
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN
 IF p_session IS NULL OR p_session !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_INTAKE'; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended(p_seller||':'||p_session,29));
 -- Unknown sessions allocate no fence row. The existing immutable admission
 -- audit must be visible before this transaction may use any staged evidence.
 -- The first known-session operation creates a fence; every later one writes
 -- it. Concurrent stale snapshots must fail 40001 rather than authorize on
 -- old consent. A fresh complete-command retry sees the withdrawal.
 INSERT INTO bzs_private.intake_privacy_fence_v1(seller_id,session_id)
 SELECT p_seller,p_session WHERE EXISTS(
  SELECT 1 FROM bzs_private.intake_authorizations a
  WHERE a.session_id=p_session AND a.seller_id=p_seller)
 ON CONFLICT(seller_id,session_id) DO UPDATE SET revision=bzs_private.intake_privacy_fence_v1.revision+1;
END $$;
REVOKE ALL ON FUNCTION bzs_private.privacy_lock(TEXT,TEXT) FROM PUBLIC,anon,authenticated,service_role,bzs_checkpoint_fixture_worker;
COMMIT;
