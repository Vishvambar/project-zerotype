-- Consent withdrawal records and an immediate gate on new AI intake operations.
-- This is NOT the actual deletion worker. No files, original evidence, financial
-- records or published products are deleted by this migration or request.
BEGIN;
CREATE TABLE bzs_private.intake_privacy_requests(
 request_id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
 seller_id TEXT NOT NULL REFERENCES bzs_private.commerce_enrollments(seller_id),
 session_id TEXT NOT NULL CHECK(session_id ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'),
 requested_at TIMESTAMPTZ NOT NULL DEFAULT current_timestamp,
 status TEXT NOT NULL DEFAULT 'PAUSED_PENDING_REVIEW' CHECK(status='PAUSED_PENDING_REVIEW'),
 UNIQUE(seller_id,session_id)
);
ALTER TABLE bzs_private.intake_privacy_requests ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON bzs_private.intake_privacy_requests FROM PUBLIC,anon,authenticated;

CREATE FUNCTION bzs_private.privacy_lock(p_seller TEXT,p_session TEXT) RETURNS VOID
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN
 IF p_session IS NULL OR p_session !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_INTAKE'; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended(p_seller||':'||p_session,29));
END $$;

CREATE FUNCTION bzs_private.assert_ai_consent(p_seller TEXT,p_session TEXT) RETURNS VOID
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN
 PERFORM bzs_private.privacy_lock(p_seller,p_session);
 IF EXISTS(SELECT 1 FROM bzs_private.intake_privacy_requests r WHERE r.seller_id=p_seller AND r.session_id=p_session)
 THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='AI_CONSENT_WITHDRAWN'; END IF;
END $$;

CREATE FUNCTION public.bzs_intake_privacy_list() RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE actor TEXT; result JSONB;
BEGIN
 actor:=bzs_private.seller_actor();
 -- Minimal list of known consented sessions and the current withdrawal state,
 -- no transcript, original photos, file paths, or other private evidence.
 SELECT coalesce(jsonb_agg(jsonb_build_object('session_id',s.session_id,'seller_id',actor,
  'first_authorized_at',s.first_authorized_at,'request_id',r.request_id,'requested_at',r.requested_at,
  'catalog_id',p.catalog_id,'product_name',p.name,
  'status',coalesce(r.status,'ACTIVE')) ORDER BY s.first_authorized_at DESC,s.session_id),'[]'::jsonb)
 INTO result FROM (
  SELECT session_id,min(authorized_at) AS first_authorized_at
  FROM bzs_private.intake_authorizations WHERE seller_id=actor GROUP BY session_id
 ) s LEFT JOIN bzs_private.intake_privacy_requests r ON r.seller_id=actor AND r.session_id=s.session_id
 LEFT JOIN LATERAL (SELECT cp.catalog_id,cp.name FROM bzs_private.commerce_products cp WHERE cp.seller_id=actor AND cp.source_session_id=s.session_id ORDER BY cp.catalog_id LIMIT 1) p ON TRUE;
 RETURN result;
END $$;

CREATE FUNCTION public.bzs_intake_privacy_withdraw(p_session TEXT,p_confirmed BOOLEAN)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE actor TEXT; request bzs_private.intake_privacy_requests%ROWTYPE;
BEGIN
 actor:=bzs_private.seller_actor();
 IF p_confirmed IS DISTINCT FROM TRUE THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='PRIVACY_CONFIRMATION_REQUIRED'; END IF;
 PERFORM bzs_private.privacy_lock(actor,p_session);
 IF NOT EXISTS(SELECT 1 FROM bzs_private.intake_authorizations a WHERE a.seller_id=actor AND a.session_id=p_session)
 THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='AI_LISTING_NOT_AUTHORIZED'; END IF;
 INSERT INTO bzs_private.intake_privacy_requests(seller_id,session_id) VALUES(actor,p_session)
 ON CONFLICT(seller_id,session_id) DO NOTHING;
 SELECT * INTO request FROM bzs_private.intake_privacy_requests r WHERE r.seller_id=actor AND r.session_id=p_session;
 RETURN to_jsonb(request);
END $$;

CREATE FUNCTION public.bzs_trusted_privacy_check(p_user UUID,p_session TEXT)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE actor TEXT;
BEGIN
 actor:=bzs_private.actor_for_verified_user(p_user);
 PERFORM bzs_private.assert_ai_consent(actor,p_session);
 -- Known sessions cannot be read/routed with another seller's credential.
 IF EXISTS(SELECT 1 FROM bzs_private.intake_sessions s WHERE s.session_id=p_session AND s.seller_id<>actor)
 THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='AI_LISTING_NOT_AUTHORIZED'; END IF;
 RETURN jsonb_build_object('seller_id',actor,'allowed',true);
END $$;

-- Keep tested transactional implementations unchanged as internal functions.
-- Each new service-only public wrapper enforces the same actor and consent
-- gate first. Existing customer APIs and approved commerce ledger unchanged.
ALTER FUNCTION public.bzs_trusted_intake_admit(UUID,TEXT,TEXT,JSONB) SET SCHEMA bzs_private;
ALTER FUNCTION public.bzs_trusted_raw_plan(UUID,TEXT,TEXT,TEXT,JSONB) SET SCHEMA bzs_private;
ALTER FUNCTION public.bzs_trusted_raw_finalize(UUID,TEXT,TEXT) SET SCHEMA bzs_private;
ALTER FUNCTION public.bzs_trusted_receipt_import(UUID,TEXT,BIGINT,TEXT,TEXT) SET SCHEMA bzs_private;
ALTER FUNCTION public.bzs_trusted_media_plan(UUID,TEXT,BIGINT,TEXT) SET SCHEMA bzs_private;
ALTER FUNCTION public.bzs_trusted_media_finalize(UUID,TEXT,BIGINT,TEXT,UUID,TEXT,TEXT,INTEGER,INTEGER,TEXT) SET SCHEMA bzs_private;

CREATE FUNCTION public.bzs_trusted_intake_admit(p_user UUID,p_session TEXT,p_kind TEXT,p_details JSONB DEFAULT '{}'::jsonb)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN
 PERFORM public.bzs_trusted_privacy_check(p_user,p_session);
 RETURN bzs_private.bzs_trusted_intake_admit(p_user,p_session,p_kind,p_details);
END $$;
CREATE FUNCTION public.bzs_trusted_raw_plan(p_user UUID,p_session TEXT,p_attempt TEXT,p_story TEXT,p_files JSONB)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN
 PERFORM public.bzs_trusted_privacy_check(p_user,p_session);
 RETURN bzs_private.bzs_trusted_raw_plan(p_user,p_session,p_attempt,p_story,p_files);
END $$;
CREATE FUNCTION public.bzs_trusted_raw_finalize(p_user UUID,p_session TEXT,p_attempt TEXT)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN
 PERFORM public.bzs_trusted_privacy_check(p_user,p_session);
 RETURN bzs_private.bzs_trusted_raw_finalize(p_user,p_session,p_attempt);
END $$;
CREATE FUNCTION public.bzs_trusted_receipt_import(p_user UUID,p_session TEXT,p_revision BIGINT,p_key TEXT,p_raw_receipt TEXT)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN
 PERFORM public.bzs_trusted_privacy_check(p_user,p_session);
 RETURN bzs_private.bzs_trusted_receipt_import(p_user,p_session,p_revision,p_key,p_raw_receipt);
END $$;
CREATE FUNCTION bzs_private.privacy_for_product(p_user UUID,p_catalog TEXT) RETURNS VOID
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE actor TEXT; sid TEXT;
BEGIN
 actor:=bzs_private.actor_for_verified_user(p_user);
 SELECT source_session_id INTO sid FROM bzs_private.commerce_products WHERE seller_id=actor AND catalog_id=p_catalog;
 -- Legacy records retain the existing migration gate. Unknown products
 -- must fail before doing privileged or upstream work.
 IF sid IS NULL THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='PRODUCT_NOT_FOUND'; END IF;
 IF sid ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
 THEN PERFORM bzs_private.assert_ai_consent(actor,sid); END IF;
END $$;
CREATE FUNCTION public.bzs_trusted_media_plan(p_user UUID,p_catalog TEXT,p_expected BIGINT,p_key TEXT)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN
 PERFORM bzs_private.privacy_for_product(p_user,p_catalog);
 RETURN bzs_private.bzs_trusted_media_plan(p_user,p_catalog,p_expected,p_key);
END $$;
CREATE FUNCTION public.bzs_trusted_media_finalize(p_user UUID,p_catalog TEXT,p_expected BIGINT,p_key TEXT,p_journal UUID,p_sha TEXT,p_mime TEXT,p_width INTEGER,p_height INTEGER,p_validation TEXT)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN
 PERFORM bzs_private.privacy_for_product(p_user,p_catalog);
 RETURN bzs_private.bzs_trusted_media_finalize(p_user,p_catalog,p_expected,p_key,p_journal,p_sha,p_mime,p_width,p_height,p_validation);
END $$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA bzs_private FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.bzs_intake_privacy_list(),public.bzs_intake_privacy_withdraw(TEXT,BOOLEAN) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.bzs_intake_privacy_list(),public.bzs_intake_privacy_withdraw(TEXT,BOOLEAN) TO authenticated;
REVOKE ALL ON FUNCTION public.bzs_trusted_privacy_check(UUID,TEXT),public.bzs_trusted_intake_admit(UUID,TEXT,TEXT,JSONB),public.bzs_trusted_raw_plan(UUID,TEXT,TEXT,TEXT,JSONB),public.bzs_trusted_raw_finalize(UUID,TEXT,TEXT),public.bzs_trusted_receipt_import(UUID,TEXT,BIGINT,TEXT,TEXT),public.bzs_trusted_media_plan(UUID,TEXT,BIGINT,TEXT),public.bzs_trusted_media_finalize(UUID,TEXT,BIGINT,TEXT,UUID,TEXT,TEXT,INTEGER,INTEGER,TEXT) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.bzs_trusted_privacy_check(UUID,TEXT),public.bzs_trusted_intake_admit(UUID,TEXT,TEXT,JSONB),public.bzs_trusted_raw_plan(UUID,TEXT,TEXT,TEXT,JSONB),public.bzs_trusted_raw_finalize(UUID,TEXT,TEXT),public.bzs_trusted_receipt_import(UUID,TEXT,BIGINT,TEXT,TEXT),public.bzs_trusted_media_plan(UUID,TEXT,BIGINT,TEXT),public.bzs_trusted_media_finalize(UUID,TEXT,BIGINT,TEXT,UUID,TEXT,TEXT,INTEGER,INTEGER,TEXT) TO service_role;
COMMIT;
