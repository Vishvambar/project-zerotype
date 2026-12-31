-- Trusted Edge-only bridge, not a client API. A verified Auth user ID must
-- come from Auth /user at the Edge, never from the request body.
BEGIN;
ALTER TABLE bzs_private.commerce_products ADD COLUMN receipt_hash_version TEXT NOT NULL DEFAULT 'legacy-canonical-sha256-v1'
 CHECK(receipt_hash_version IN ('legacy-canonical-sha256-v1','raw-json-sha256-v1'));
CREATE TABLE bzs_private.ai_admission_config(
 singleton BOOLEAN PRIMARY KEY CHECK(singleton),
 seller_limit INTEGER NOT NULL CHECK(seller_limit BETWEEN 1 AND 1000),
 global_limit INTEGER NOT NULL CHECK(global_limit BETWEEN seller_limit AND 1000)
);
INSERT INTO bzs_private.ai_admission_config VALUES(true,4,20);
ALTER TABLE bzs_private.ai_admission_config ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON bzs_private.ai_admission_config FROM PUBLIC,anon,authenticated;

CREATE FUNCTION bzs_private.actor_for_verified_user(p_user UUID) RETURNS TEXT
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE seller TEXT;
BEGIN
 SELECT sp.seller_id INTO seller FROM bzs_private.seller_principals sp
 WHERE sp.user_id=p_user AND sp.active AND NOT EXISTS(SELECT 1 FROM bzs_private.partner_principals pp WHERE pp.user_id=sp.user_id) FOR SHARE;
 IF seller IS NULL OR seller !~ '^[A-Za-z0-9_-]{1,80}$' OR seller='default_artisan'
 THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='SELLER_AUTH_REQUIRED'; END IF;
 RETURN seller;
END $$;

CREATE FUNCTION public.bzs_trusted_intake_admit(p_user UUID,p_session TEXT,p_kind TEXT,p_details JSONB DEFAULT '{}'::jsonb)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE seller TEXT; attempt TEXT; now_epoch BIGINT; total BIGINT; own BIGINT; config bzs_private.ai_admission_config%ROWTYPE; photo_count INTEGER;
BEGIN
 seller:=bzs_private.actor_for_verified_user(p_user);
 IF p_session IS NULL OR p_session !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' OR
    p_kind IS NULL OR p_kind NOT IN ('create','retry') OR jsonb_typeof(p_details) IS DISTINCT FROM 'object'
 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_INTAKE'; END IF;
 IF p_kind='create' THEN
  IF (p_details-ARRAY['notice_version','language','photo_count','includes_story','includes_voice'])<>'{}'::jsonb OR
   p_details->>'notice_version' IS DISTINCT FROM 'artisan-intake-v2-storage'
  THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INTAKE_NOTICE_REQUIRED'; END IF;
  IF jsonb_typeof(p_details->'language') IS DISTINCT FROM 'string' OR p_details->>'language' NOT IN ('en','hi','mr') OR
   jsonb_typeof(p_details->'photo_count') IS DISTINCT FROM 'number' OR (p_details->>'photo_count') !~ '^[1-3]$' OR
   jsonb_typeof(p_details->'includes_story') IS DISTINCT FROM 'boolean' OR jsonb_typeof(p_details->'includes_voice') IS DISTINCT FROM 'boolean'
  THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_INTAKE'; END IF;
  photo_count:=(p_details->>'photo_count')::integer;
 ELSIF p_details<>'{}'::jsonb THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_INTAKE';
 END IF;
 -- Common global audit lock, independent of per-seller commerce locks.
 PERFORM pg_advisory_xact_lock(428193518021::bigint);
 SELECT * INTO config FROM bzs_private.ai_admission_config WHERE singleton;
 IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='INTAKE_AUDIT_UNAVAILABLE'; END IF;
 now_epoch:=floor(extract(epoch FROM clock_timestamp()))::bigint;
 DELETE FROM bzs_private.ai_admission_attempts WHERE created_epoch<=now_epoch-60;
 SELECT count(*),count(*) FILTER(WHERE seller_id=seller) INTO total,own FROM bzs_private.ai_admission_attempts;
 IF total>=config.global_limit OR own>=config.seller_limit THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='AI_ADMISSION_LIMIT'; END IF;
 attempt:=gen_random_uuid()::text;
 INSERT INTO bzs_private.ai_admission_attempts VALUES(attempt,seller,p_kind,now_epoch);
 IF p_kind='create' THEN
  INSERT INTO bzs_private.intake_authorizations(attempt_id,seller_id,session_id,notice_version,language,photo_count,includes_story,includes_voice,authorized_at)
  VALUES(attempt,seller,p_session,'artisan-intake-v2-storage',p_details->>'language',photo_count,(p_details->>'includes_story')::boolean,(p_details->>'includes_voice')::boolean,clock_timestamp());
 END IF;
 RETURN jsonb_build_object('attempt_id',attempt,'seller_id',seller);
END $$;

-- This function only accepts server-read authoritative receipt bytes. A phone
-- cannot invoke it; the Edge verifies the Auth user, signs the fixed receipt
-- request, checks the response, and calls this RPC using its private key.
-- Exact UTF-8 response hash is explicitly versioned; no blind old-pilot import.
CREATE FUNCTION public.bzs_trusted_receipt_import(p_user UUID,p_session TEXT,p_revision BIGINT,p_key TEXT,p_raw_receipt TEXT)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE seller TEXT; partner TEXT; r JSONB; approved JSONB; hash TEXT; price NUMERIC; stock INTEGER;
 catalog TEXT; command_actor TEXT; payload JSONB; prior bzs_private.commerce_commands%ROWTYPE;
 existing bzs_private.commerce_products%ROWTYPE; output JSONB; material JSONB; field TEXT; v JSONB;
BEGIN
 seller:=bzs_private.actor_for_verified_user(p_user);command_actor:='seller:'||seller;
 IF p_session IS NULL OR p_session !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' OR
 p_revision IS NULL OR p_revision NOT BETWEEN 0 AND 1000000000000 OR
 p_key IS NULL OR p_key !~ '^[A-Za-z0-9_.:-]{1,128}$' OR p_raw_receipt IS NULL OR octet_length(p_raw_receipt)>65536
 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_APPROVED_RECEIPT'; END IF;
 BEGIN r:=p_raw_receipt::jsonb; EXCEPTION WHEN invalid_text_representation THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_APPROVED_RECEIPT'; END;
 IF jsonb_typeof(r) IS DISTINCT FROM 'object' OR r->>'seller_id' IS DISTINCT FROM seller OR r->>'source_session_id' IS DISTINCT FROM p_session
 THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='RECEIPT_NOT_AUTHORIZED'; END IF;
 IF r->>'status' IS DISTINCT FROM 'LOCAL_LISTING_SAVED' OR r->>'external_marketplace_status' IS DISTINCT FROM 'NOT_SUBMITTED' OR
 jsonb_typeof(r->'session_revision') IS DISTINCT FROM 'number' OR (r->>'session_revision') !~ '^[0-9]{1,13}$' OR
 jsonb_typeof(r->'draft_version') IS DISTINCT FROM 'number' OR (r->>'draft_version') !~ '^[0-9]{1,13}$' OR
 jsonb_typeof(r->'catalog_id') IS DISTINCT FROM 'string' OR (r->>'catalog_id') !~ '^[A-Za-z0-9_.:-]{1,128}$' OR
 jsonb_typeof(r->'domain_code') IS DISTINCT FROM 'string' OR (r->>'domain_code') !~ '^ONDC:RET[0-9]{2}$' OR
 jsonb_typeof(r->'stock_count') IS DISTINCT FROM 'number' OR (r->>'stock_count') !~ '^[0-9]{1,7}$' OR
 jsonb_typeof(r->'final_price_inr') IS DISTINCT FROM 'number'
 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_APPROVED_RECEIPT'; END IF;
 IF (r->>'session_revision')::bigint<>p_revision THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='RECEIPT_REVISION_MISMATCH'; END IF;
 IF (r->>'draft_version')::bigint>1000000000000 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_APPROVED_RECEIPT'; END IF;
 stock:=(r->>'stock_count')::integer;price:=(r->>'final_price_inr')::numeric*100;
 IF stock NOT BETWEEN 1 AND 1000000 OR price<=0 OR price>10000000000 OR price<>trunc(price)
 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_APPROVED_RECEIPT'; END IF;
 FOREACH field IN ARRAY ARRAY['product_name','description_en','category'] LOOP
  IF jsonb_typeof(r->field) IS DISTINCT FROM 'string' OR length(btrim(r->>field)) NOT BETWEEN 1 AND 1000
  THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_APPROVED_RECEIPT'; END IF;
 END LOOP;
 IF r ? 'materials' THEN
  IF jsonb_typeof(r->'materials') IS DISTINCT FROM 'array' THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_APPROVED_RECEIPT'; END IF;
  IF jsonb_array_length(r->'materials')>20 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_APPROVED_RECEIPT'; END IF;
  FOR material IN SELECT value FROM jsonb_array_elements(r->'materials') LOOP
   IF jsonb_typeof(material) IS DISTINCT FROM 'string' OR length(btrim(material#>>'{}')) NOT BETWEEN 1 AND 1000
   THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_APPROVED_RECEIPT'; END IF;
  END LOOP;
 END IF;
 FOREACH field IN ARRAY ARRAY['dimensions','primary_color','studio_image_url'] LOOP
  v:=r->field;
  IF v IS NOT NULL AND v<>'null'::jsonb AND (jsonb_typeof(v) IS DISTINCT FROM 'string' OR length(v#>>'{}')>
     CASE field WHEN 'dimensions' THEN 500 WHEN 'primary_color' THEN 200 ELSE 2048 END)
  THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_APPROVED_RECEIPT'; END IF;
 END LOOP;
 IF r->>'studio_image_url' IS NOT NULL AND (r->>'studio_image_url'='' OR coalesce(r->>'studio_sha256','') !~ '^[0-9a-f]{64}$')
 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_APPROVED_RECEIPT'; END IF;
 catalog:=r->>'catalog_id';hash:=encode(sha256(convert_to(p_raw_receipt,'UTF8')),'hex');
 -- Keep only reviewed catalogue fields, source pointer/hash; never store
 -- unbounded original seller audio/transcript or arbitrary provider metadata.
 approved:=jsonb_build_object('catalog_id',catalog,'seller_id',seller,'session_revision',p_revision,'draft_version',(r->>'draft_version')::bigint,
 'status','LOCAL_LISTING_SAVED','external_marketplace_status','NOT_SUBMITTED','product_name',btrim(r->>'product_name'),'description_en',btrim(r->>'description_en'),
 'category',btrim(r->>'category'),'domain_code',r->>'domain_code','final_price_inr',r->'final_price_inr','stock_count',stock,
 'studio_image_url',r->'studio_image_url','studio_sha256',r->'studio_sha256','materials',coalesce(r->'materials','[]'::jsonb),'dimensions',r->'dimensions','primary_color',r->'primary_color');
 payload:=jsonb_build_object('op','import','session_id',p_session,'digest',hash,'hash_version','raw-json-sha256-v1');
 SELECT e.partner_id INTO partner FROM bzs_private.commerce_enrollments e WHERE e.seller_id=seller FOR UPDATE;
 IF partner IS NULL THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='SELLER_AUTH_REQUIRED'; END IF;
 SELECT * INTO prior FROM bzs_private.commerce_commands c WHERE c.seller_id=seller AND c.actor=command_actor AND c.command_id=p_key;
 IF FOUND THEN
  IF prior.operation_json::jsonb IS DISTINCT FROM payload THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='IDEMPOTENCY_CONFLICT'; END IF;
  RETURN prior.response_json::jsonb;
 END IF;
 SELECT * INTO existing FROM bzs_private.commerce_products p WHERE p.seller_id=seller AND p.catalog_id=catalog;
 IF FOUND THEN
  IF existing.receipt_hash<>hash OR existing.source_session_id<>p_session OR existing.receipt_hash_version<>'raw-json-sha256-v1'
  THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='RECEIPT_ALREADY_IMPORTED_EDIT_REQUIRED'; END IF;
 ELSE
  INSERT INTO bzs_private.commerce_products(seller_id,catalog_id,partner_id,receipt_json,receipt_hash,receipt_hash_version,source_session_id,source_revision,draft_version,
  name,description,category,domain_code,unit_price_paise,on_hand,status)
  VALUES(seller,catalog,partner,approved::text,hash,'raw-json-sha256-v1',p_session,p_revision,(r->>'draft_version')::bigint,
  approved->>'product_name',approved->>'description_en',approved->>'category',r->>'domain_code',price::bigint,stock,'LOCAL_APPROVED');
 END IF;
 output:=bzs_private.product_projection(seller,catalog);
 INSERT INTO bzs_private.commerce_commands(seller_id,actor,command_id,fingerprint,operation_json,response_json,created_at)
 VALUES(seller,command_actor,p_key,encode(sha256(convert_to(payload::text,'UTF8')),'hex'),payload::text,output::text,bzs_private.utc_stamp());
 RETURN output;
END $$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA bzs_private FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.bzs_trusted_intake_admit(UUID,TEXT,TEXT,JSONB),public.bzs_trusted_receipt_import(UUID,TEXT,BIGINT,TEXT,TEXT) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.bzs_trusted_intake_admit(UUID,TEXT,TEXT,JSONB),public.bzs_trusted_receipt_import(UUID,TEXT,BIGINT,TEXT,TEXT) TO service_role;
COMMIT;
