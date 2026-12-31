-- Private raw evidence archive. Deliberately separate from prepared images.
-- Never publish raw objects, expose them to partners or auto-delete evidence.
BEGIN;
INSERT INTO storage.buckets(id,name,public,file_size_limit,allowed_mime_types)
VALUES('bzs-raw','bzs-raw',false,8388608,ARRAY['application/octet-stream']);
CREATE POLICY bzs_raw_no_client_objects ON storage.objects AS RESTRICTIVE FOR ALL TO anon,authenticated
 USING(bucket_id<>'bzs-raw') WITH CHECK(bucket_id<>'bzs-raw');
CREATE POLICY bzs_raw_no_client_bucket ON storage.buckets AS RESTRICTIVE FOR ALL TO anon,authenticated
 USING(id<>'bzs-raw') WITH CHECK(id<>'bzs-raw');
CREATE TABLE bzs_private.intake_sessions(
 session_id TEXT PRIMARY KEY, seller_id TEXT NOT NULL REFERENCES bzs_private.commerce_enrollments(seller_id),
 notice_version TEXT NOT NULL, language TEXT NOT NULL, story_text TEXT NOT NULL,
 manifest JSONB NOT NULL, phase TEXT NOT NULL CHECK(phase IN ('PLANNED','ARCHIVED')),
 created_at TIMESTAMPTZ NOT NULL DEFAULT current_timestamp, archived_at TIMESTAMPTZ
);
CREATE TABLE bzs_private.intake_objects(
 session_id TEXT NOT NULL REFERENCES bzs_private.intake_sessions(session_id), slot INTEGER NOT NULL CHECK(slot BETWEEN 0 AND 3),
 kind TEXT NOT NULL CHECK(kind IN ('photos','voice')), sha256 TEXT NOT NULL CHECK(sha256 ~ '^[0-9a-f]{64}$'),
 bytes INTEGER NOT NULL CHECK(bytes BETWEEN 1 AND 8388608), suffix TEXT NOT NULL, object_key TEXT NOT NULL UNIQUE,
 PRIMARY KEY(session_id,slot)
);
ALTER TABLE bzs_private.intake_sessions ENABLE ROW LEVEL SECURITY;
ALTER TABLE bzs_private.intake_objects ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON bzs_private.intake_sessions,bzs_private.intake_objects FROM PUBLIC,anon,authenticated;

CREATE FUNCTION public.bzs_trusted_raw_plan(p_user UUID,p_session TEXT,p_attempt TEXT,p_story TEXT,p_files JSONB)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE seller TEXT; audit bzs_private.intake_authorizations%ROWTYPE; saved bzs_private.intake_sessions%ROWTYPE;
 line JSONB; sorted JSONB; result JSONB; slot_number INTEGER; total_bytes BIGINT:=0; photos INTEGER:=0; voice_count INTEGER:=0;
BEGIN
 seller:=bzs_private.actor_for_verified_user(p_user);
 IF p_session IS NULL OR p_session !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' OR
 p_story IS NULL OR length(p_story)>2000 OR jsonb_typeof(p_files) IS DISTINCT FROM 'array'
 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_INTAKE'; END IF;
 IF jsonb_array_length(p_files) NOT BETWEEN 1 AND 4 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_INTAKE'; END IF;
 SELECT * INTO audit FROM bzs_private.intake_authorizations a WHERE a.attempt_id=p_attempt AND a.seller_id=seller AND a.session_id=p_session AND a.notice_version='artisan-intake-v2-storage';
 IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='INTAKE_NOTICE_REQUIRED'; END IF;
 FOR line IN SELECT value FROM jsonb_array_elements(p_files) LOOP
  IF jsonb_typeof(line) IS DISTINCT FROM 'object' OR (line-ARRAY['slot','kind','sha256','bytes','suffix'])<>'{}'::jsonb OR
   jsonb_typeof(line->'slot') IS DISTINCT FROM 'number' OR (line->>'slot') !~ '^[0-3]$' OR
   jsonb_typeof(line->'kind') IS DISTINCT FROM 'string' OR line->>'kind' NOT IN ('photos','voice') OR
   jsonb_typeof(line->'sha256') IS DISTINCT FROM 'string' OR (line->>'sha256') !~ '^[0-9a-f]{64}$' OR
   jsonb_typeof(line->'bytes') IS DISTINCT FROM 'number' OR (line->>'bytes') !~ '^[0-9]{1,7}$' OR
   jsonb_typeof(line->'suffix') IS DISTINCT FROM 'string' OR (line->>'bytes')::integer NOT BETWEEN 1 AND 8388608
  THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_INTAKE_FILE'; END IF;
  slot_number:=(line->>'slot')::integer;
  IF line->>'kind'='photos' THEN
   IF slot_number NOT BETWEEN 0 AND 2 OR line->>'suffix' NOT IN ('.jpg','.jpeg','.png','.webp')
   THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='UNSUPPORTED_INTAKE_FILE'; END IF;
   photos:=photos+1;
  ELSE
   IF slot_number<>3 OR line->>'suffix' NOT IN ('.wav','.m4a','.ogg','.mp3')
   THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='UNSUPPORTED_INTAKE_FILE'; END IF;
   voice_count:=voice_count+1;
  END IF;
  total_bytes:=total_bytes+(line->>'bytes')::integer;
 END LOOP;
 IF total_bytes>28*1024*1024 OR photos NOT BETWEEN 1 AND 3 OR voice_count NOT BETWEEN 0 AND 1 OR
 photos<>audit.photo_count OR (voice_count=1)<>audit.includes_voice OR (length(p_story)>0)<>audit.includes_story OR
 (SELECT count(DISTINCT v->>'slot') FROM jsonb_array_elements(p_files) v)<>jsonb_array_length(p_files)
 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_INTAKE'; END IF;
 SELECT jsonb_agg(v ORDER BY (v->>'slot')::integer) INTO sorted FROM jsonb_array_elements(p_files) v;
 -- Serialize races for the globally unique private AI session ID, preventing
 -- two tenants from binding a single upstream session with different evidence.
 PERFORM pg_advisory_xact_lock(hashtextextended(p_session,17));
 SELECT * INTO saved FROM bzs_private.intake_sessions s WHERE s.session_id=p_session;
 IF FOUND THEN
  IF saved.seller_id<>seller THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='AI_LISTING_NOT_AUTHORIZED'; END IF;
  IF saved.story_text<>p_story OR saved.language<>audit.language OR saved.manifest IS DISTINCT FROM sorted
  THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='INTAKE_SESSION_CONFLICT'; END IF;
 ELSE
  INSERT INTO bzs_private.intake_sessions(session_id,seller_id,notice_version,language,story_text,manifest,phase)
  VALUES(p_session,seller,audit.notice_version,audit.language,p_story,sorted,'PLANNED');
  INSERT INTO bzs_private.intake_objects(session_id,slot,kind,sha256,bytes,suffix,object_key)
  SELECT p_session,(v->>'slot')::integer,v->>'kind',v->>'sha256',(v->>'bytes')::integer,v->>'suffix',
   seller||'/'||p_session||'/'||(v->>'slot')||'/'||(v->>'sha256') FROM jsonb_array_elements(sorted) v;
 END IF;
 SELECT jsonb_agg(jsonb_build_object('slot',o.slot,'sha256',o.sha256,'object_key',o.object_key,'bytes',o.bytes) ORDER BY o.slot)
 INTO result FROM bzs_private.intake_objects o WHERE o.session_id=p_session;
 RETURN jsonb_build_object('files',result);
END $$;
CREATE FUNCTION public.bzs_trusted_raw_finalize(p_user UUID,p_session TEXT,p_attempt TEXT)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE seller TEXT; saved bzs_private.intake_sessions%ROWTYPE;
BEGIN
 seller:=bzs_private.actor_for_verified_user(p_user);
 IF NOT EXISTS(SELECT 1 FROM bzs_private.intake_authorizations a WHERE a.attempt_id=p_attempt AND a.seller_id=seller AND a.session_id=p_session AND a.notice_version='artisan-intake-v2-storage')
 THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='INTAKE_NOTICE_REQUIRED'; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended(p_session,17));
 SELECT * INTO saved FROM bzs_private.intake_sessions s WHERE s.session_id=p_session AND s.seller_id=seller;
 IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='AI_LISTING_NOT_AUTHORIZED'; END IF;
 IF EXISTS(SELECT 1 FROM bzs_private.intake_objects i WHERE i.session_id=p_session AND NOT EXISTS(
 SELECT 1 FROM storage.objects o JOIN storage.buckets b ON b.id=o.bucket_id
 WHERE o.bucket_id='bzs-raw' AND o.name=i.object_key AND b.public=false))
 THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='RAW_STORAGE_UNAVAILABLE'; END IF;
 UPDATE bzs_private.intake_sessions SET phase='ARCHIVED',archived_at=coalesce(archived_at,current_timestamp) WHERE session_id=p_session;
 RETURN jsonb_build_object('session_id',p_session,'phase','ARCHIVED');
END $$;
REVOKE ALL ON FUNCTION public.bzs_trusted_raw_plan(UUID,TEXT,TEXT,TEXT,JSONB),public.bzs_trusted_raw_finalize(UUID,TEXT,TEXT) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.bzs_trusted_raw_plan(UUID,TEXT,TEXT,TEXT,JSONB),public.bzs_trusted_raw_finalize(UUID,TEXT,TEXT) TO service_role;
COMMIT;
