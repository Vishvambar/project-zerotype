-- Staged private bucket and two-phase immutable prepared-media bridge.
-- No real objects are created by this migration. Existing byte fixtures remain
-- readable for baseline tests; new verified Storage objects are never public.
BEGIN;
INSERT INTO storage.buckets(id,name,public,file_size_limit,allowed_mime_types)
VALUES('bzs-prepared','bzs-prepared',false,8388608,ARRAY['image/jpeg','image/png','image/webp']);
-- Restrictive policies protect these project objects even if another migration
-- already created a broad permissive client policy.
CREATE POLICY bzs_prepared_no_client_objects ON storage.objects AS RESTRICTIVE FOR ALL TO anon,authenticated
 USING(bucket_id<>'bzs-prepared') WITH CHECK(bucket_id<>'bzs-prepared');
CREATE POLICY bzs_prepared_no_client_bucket ON storage.buckets AS RESTRICTIVE FOR ALL TO anon,authenticated
 USING(id<>'bzs-prepared') WITH CHECK(id<>'bzs-prepared');
ALTER TABLE bzs_private.commerce_assets ALTER COLUMN data DROP NOT NULL;
ALTER TABLE bzs_private.commerce_assets ADD COLUMN storage_key TEXT UNIQUE;
ALTER TABLE bzs_private.commerce_assets ADD COLUMN storage_verified_at TIMESTAMPTZ;
ALTER TABLE bzs_private.commerce_assets ADD COLUMN validation_version TEXT;
ALTER TABLE bzs_private.commerce_assets ADD CONSTRAINT bzs_asset_one_storage CHECK(
 (data IS NOT NULL AND storage_key IS NULL AND storage_verified_at IS NULL AND validation_version IS NULL)
 OR (data IS NULL AND storage_key IS NOT NULL AND storage_verified_at IS NOT NULL AND validation_version='decoded-no-private-metadata-v1'));
CREATE TABLE bzs_private.media_journal(
 journal_id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
 seller_id TEXT NOT NULL, catalog_id TEXT NOT NULL, receipt_hash TEXT NOT NULL,
 expected_sha TEXT NOT NULL, object_key TEXT NOT NULL UNIQUE,
 phase TEXT NOT NULL CHECK(phase IN ('PLANNED','COMMITTED')),
 created_at TIMESTAMPTZ NOT NULL DEFAULT current_timestamp,
 committed_at TIMESTAMPTZ,
 FOREIGN KEY(seller_id,catalog_id) REFERENCES bzs_private.commerce_products(seller_id,catalog_id),
 UNIQUE(seller_id,catalog_id,receipt_hash,expected_sha)
);
ALTER TABLE bzs_private.media_journal ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON bzs_private.media_journal FROM PUBLIC,anon,authenticated;

CREATE FUNCTION bzs_private.media_payload(p_catalog TEXT,p_expected BIGINT,p_receipt_hash TEXT,p_sha TEXT) RETURNS JSONB
LANGUAGE sql IMMUTABLE SET search_path='' AS $$
 SELECT jsonb_build_object('op','stage_media','catalog',p_catalog,'expected',p_expected,'receipt_hash',p_receipt_hash,'sha256',p_sha)
$$;
CREATE FUNCTION public.bzs_trusted_media_plan(p_user UUID,p_catalog TEXT,p_expected BIGINT,p_key TEXT)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE seller TEXT; actor_id TEXT; partner TEXT; p bzs_private.commerce_products%ROWTYPE; receipt JSONB; sha TEXT;
 object_path TEXT; prior bzs_private.commerce_commands%ROWTYPE; journal bzs_private.media_journal%ROWTYPE; product JSONB;
BEGIN
 seller:=bzs_private.actor_for_verified_user(p_user);actor_id:='seller:'||seller;
 IF p_catalog IS NULL OR p_catalog !~ '^[A-Za-z0-9_.:-]{1,128}$' OR p_key IS NULL OR p_key !~ '^[A-Za-z0-9_.:-]{1,128}$' OR
 p_expected IS NULL OR p_expected NOT BETWEEN 0 AND 1000000000000 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_COMMAND'; END IF;
 SELECT e.partner_id INTO partner FROM bzs_private.commerce_enrollments e WHERE e.seller_id=seller FOR UPDATE;
 IF partner IS NULL THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='SELLER_AUTH_REQUIRED'; END IF;
 product:=bzs_private.product_projection(seller,p_catalog);
 SELECT * INTO p FROM bzs_private.commerce_products WHERE seller_id=seller AND catalog_id=p_catalog;
 IF p.receipt_hash_version<>'raw-json-sha256-v1' THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='LEGACY_RECEIPT_MIGRATION_REQUIRED'; END IF;
 receipt:=p.receipt_json::jsonb;sha:=receipt->>'studio_sha256';
 IF nullif(receipt->>'studio_image_url','') IS NULL OR coalesce(sha,'') !~ '^[0-9a-f]{64}$'
 THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='APPROVED_STUDIO_IMAGE_MISSING'; END IF;
 SELECT * INTO prior FROM bzs_private.commerce_commands c WHERE c.seller_id=seller AND c.actor=actor_id AND c.command_id=p_key;
 IF FOUND THEN
  IF prior.operation_json::jsonb IS DISTINCT FROM bzs_private.media_payload(p_catalog,p_expected,p.receipt_hash,sha)
  THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='IDEMPOTENCY_CONFLICT'; END IF;
  RETURN jsonb_build_object('replay',true,'product',prior.response_json::jsonb);
 END IF;
 IF product->'prepared_asset'<>'null'::jsonb THEN
  IF product->'prepared_asset'->>'sha256' IS DISTINCT FROM sha THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='PREPARED_IMAGE_ALREADY_BOUND'; END IF;
 ELSE
  IF p.revision<>p_expected THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='STALE_REVISION'; END IF;
  IF p.status NOT IN ('LOCAL_APPROVED','REJECTED','UNLISTED') THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='MEDIA_STATE_CONFLICT'; END IF;
 END IF;
 IF p.source_session_id !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' OR p.receipt_hash !~ '^[0-9a-f]{64}$'
 THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='INVALID_APPROVED_RECEIPT'; END IF;
 -- No caller-defined URL or catalog ID in the object path; exact seller/session/receipt/hash.
 object_path:=seller||'/'||p.source_session_id||'/'||p.receipt_hash||'/'||sha;
 INSERT INTO bzs_private.media_journal(seller_id,catalog_id,receipt_hash,expected_sha,object_key,phase)
 VALUES(seller,p_catalog,p.receipt_hash,sha,object_path,'PLANNED')
 ON CONFLICT(seller_id,catalog_id,receipt_hash,expected_sha) DO NOTHING;
 SELECT * INTO journal FROM bzs_private.media_journal j WHERE j.seller_id=seller AND j.catalog_id=p_catalog AND j.receipt_hash=p.receipt_hash AND j.expected_sha=sha;
 RETURN jsonb_build_object('replay',false,'seller_id',seller,'catalog_id',p_catalog,'session_id',p.source_session_id,
 'source_revision',p.source_revision,'receipt_hash',p.receipt_hash,'source_ref',receipt->>'studio_image_url','expected_sha',sha,'object_key',journal.object_key,'journal_id',journal.journal_id);
END $$;

CREATE FUNCTION public.bzs_trusted_media_finalize(p_user UUID,p_catalog TEXT,p_expected BIGINT,p_key TEXT,p_journal UUID,p_sha TEXT,p_mime TEXT,p_width INTEGER,p_height INTEGER,p_validation TEXT)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE seller TEXT; actor_id TEXT; partner TEXT; p bzs_private.commerce_products%ROWTYPE; journal bzs_private.media_journal%ROWTYPE;
 existing bzs_private.commerce_assets%ROWTYPE; prior bzs_private.commerce_commands%ROWTYPE; payload JSONB; result JSONB;
BEGIN
 seller:=bzs_private.actor_for_verified_user(p_user);actor_id:='seller:'||seller;
 IF p_key IS NULL OR p_key !~ '^[A-Za-z0-9_.:-]{1,128}$' OR p_expected IS NULL OR p_expected NOT BETWEEN 0 AND 1000000000000 OR
 p_sha IS NULL OR p_sha !~ '^[0-9a-f]{64}$' OR p_mime IS NULL OR p_mime NOT IN ('image/png','image/jpeg','image/webp') OR
 p_width IS NULL OR p_height IS NULL OR p_width NOT BETWEEN 1 AND 6000 OR p_height NOT BETWEEN 1 AND 6000 OR p_width::bigint*p_height>12000000 OR
 p_validation IS DISTINCT FROM 'decoded-no-private-metadata-v1'
 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_PREPARED_IMAGE'; END IF;
 SELECT e.partner_id INTO partner FROM bzs_private.commerce_enrollments e WHERE e.seller_id=seller FOR UPDATE;
 IF partner IS NULL THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='SELLER_AUTH_REQUIRED'; END IF;
 PERFORM bzs_private.product_projection(seller,p_catalog);
 SELECT * INTO p FROM bzs_private.commerce_products WHERE seller_id=seller AND catalog_id=p_catalog;
 SELECT * INTO journal FROM bzs_private.media_journal j WHERE j.journal_id=p_journal AND j.seller_id=seller AND j.catalog_id=p_catalog;
 IF NOT FOUND OR journal.receipt_hash<>p.receipt_hash OR journal.expected_sha<>p_sha OR (p.receipt_json::jsonb->>'studio_sha256') IS DISTINCT FROM p_sha
 THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='MEDIA_RECEIPT_MISMATCH'; END IF;
 payload:=bzs_private.media_payload(p_catalog,p_expected,p.receipt_hash,p_sha);
 SELECT * INTO prior FROM bzs_private.commerce_commands c WHERE c.seller_id=seller AND c.actor=actor_id AND c.command_id=p_key;
 IF FOUND THEN
  IF prior.operation_json::jsonb IS DISTINCT FROM payload THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='IDEMPOTENCY_CONFLICT'; END IF;
  RETURN prior.response_json::jsonb;
 END IF;
 -- This is the server-only completion of a verified upload/readback, never
 -- proof from phone data. Storage metadata must also identify a private object.
 IF NOT EXISTS(SELECT 1 FROM storage.objects o JOIN storage.buckets b ON b.id=o.bucket_id
 WHERE o.bucket_id='bzs-prepared' AND o.name=journal.object_key AND b.public=false)
 THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='PREPARED_STORAGE_UNAVAILABLE'; END IF;
 SELECT * INTO existing FROM bzs_private.commerce_assets a WHERE a.seller_id=seller AND a.catalog_id=p_catalog;
 IF FOUND THEN
  IF existing.sha256<>p_sha OR existing.receipt_hash<>p.receipt_hash OR existing.storage_key IS DISTINCT FROM journal.object_key
  THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='PREPARED_IMAGE_ALREADY_BOUND'; END IF;
 ELSE
  IF p.revision<>p_expected THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='STALE_REVISION'; END IF;
  IF p.status NOT IN ('LOCAL_APPROVED','REJECTED','UNLISTED') THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='MEDIA_STATE_CONFLICT'; END IF;
  INSERT INTO bzs_private.commerce_assets(seller_id,catalog_id,asset_id,sha256,mime_type,width,height,data,receipt_hash,storage_key,storage_verified_at,validation_version)
  VALUES(seller,p_catalog,replace(gen_random_uuid()::text,'-',''),p_sha,p_mime,p_width,p_height,NULL,p.receipt_hash,journal.object_key,current_timestamp,p_validation);
  UPDATE bzs_private.commerce_products SET revision=revision+1 WHERE seller_id=seller AND catalog_id=p_catalog;
 END IF;
 UPDATE bzs_private.media_journal SET phase='COMMITTED',committed_at=coalesce(committed_at,current_timestamp) WHERE journal_id=p_journal;
 result:=bzs_private.product_projection(seller,p_catalog);
 INSERT INTO bzs_private.commerce_commands(seller_id,actor,command_id,fingerprint,operation_json,response_json,created_at)
 VALUES(seller,actor_id,p_key,encode(sha256(convert_to(payload::text,'UTF8')),'hex'),payload::text,result::text,bzs_private.utc_stamp());
 RETURN result;
END $$;
CREATE FUNCTION public.bzs_trusted_partner_asset(p_user UUID,p_seller TEXT,p_asset TEXT)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE partner TEXT; a bzs_private.commerce_assets%ROWTYPE; product JSONB;
BEGIN
 SELECT pp.partner_id INTO partner FROM bzs_private.partner_principals pp
 WHERE pp.user_id=p_user AND pp.active AND NOT EXISTS(SELECT 1 FROM bzs_private.seller_principals sp WHERE sp.user_id=pp.user_id) FOR SHARE;
 PERFORM bzs_private.require_partner(p_seller,partner);
 SELECT * INTO a FROM bzs_private.commerce_assets WHERE seller_id=p_seller AND asset_id=p_asset;
 IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='ASSET_NOT_FOUND'; END IF;
 product:=bzs_private.product_projection(p_seller,a.catalog_id);
 IF product->>'status' NOT IN ('SUBMISSION_PENDING','SUBMISSION_ACCEPTED','VISIBLE','UNLIST_PENDING')
 THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='ASSET_NOT_AUTHORIZED'; END IF;
 IF a.storage_key IS NULL OR a.receipt_hash IS DISTINCT FROM product->>'receipt_hash' OR NOT EXISTS(
 SELECT 1 FROM storage.objects o JOIN storage.buckets b ON b.id=o.bucket_id
 WHERE o.bucket_id='bzs-prepared' AND o.name=a.storage_key AND b.public=false)
 THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='PREPARED_STORAGE_UNAVAILABLE'; END IF;
 RETURN jsonb_build_object('object_key',a.storage_key,'sha256',a.sha256,'mime_type',a.mime_type,'width',a.width,'height',a.height);
END $$;

CREATE FUNCTION bzs_private.prepared_media_bound(p_seller TEXT,p_catalog TEXT,p_hash TEXT) RETURNS BOOLEAN
LANGUAGE sql STABLE SECURITY DEFINER SET search_path='' AS $$
 SELECT EXISTS(
 SELECT 1 FROM bzs_private.commerce_assets a JOIN bzs_private.commerce_products cp ON cp.seller_id=a.seller_id AND cp.catalog_id=a.catalog_id
 WHERE a.seller_id=p_seller AND a.catalog_id=p_catalog AND a.receipt_hash=p_hash
 AND nullif(cp.receipt_json::jsonb->>'studio_image_url','') IS NOT NULL
 AND ((a.data IS NOT NULL AND a.sha256=encode(sha256(a.data),'hex')) OR
 (a.storage_key IS NOT NULL AND a.validation_version='decoded-no-private-metadata-v1' AND a.sha256=cp.receipt_json::jsonb->>'studio_sha256'
 AND EXISTS(SELECT 1 FROM bzs_private.media_journal j JOIN storage.objects o ON o.bucket_id='bzs-prepared' AND o.name=j.object_key
 JOIN storage.buckets b ON b.id=o.bucket_id AND b.public=false
 WHERE j.seller_id=a.seller_id AND j.catalog_id=a.catalog_id AND j.receipt_hash=a.receipt_hash AND j.expected_sha=a.sha256 AND j.object_key=a.storage_key AND j.phase='COMMITTED')))
 )
$$;
CREATE OR REPLACE FUNCTION bzs_private.publication_command(p_seller TEXT,p_partner TEXT,p_is_partner BOOLEAN,
 p_catalog TEXT,p_key TEXT,p_action TEXT,p_body JSONB) RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE assigned TEXT; command_actor TEXT; product JSONB; updated JSONB; payload JSONB; result JSONB; scope JSONB;
 prior bzs_private.commerce_commands%ROWTYPE; existing bzs_private.commerce_outbox%ROWTYPE;
 expected BIGINT; visible BOOLEAN; outcome TEXT; external_ref TEXT; event_ref TEXT; event_kind TEXT; new_state TEXT;
BEGIN
 IF p_catalog IS NULL OR p_catalog !~ '^[A-Za-z0-9_.:-]{1,128}$' OR p_key IS NULL OR p_key !~ '^[A-Za-z0-9_.:-]{1,128}$' OR
 jsonb_typeof(p_body) IS DISTINCT FROM 'object' OR octet_length(p_body::text)>4096
 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_COMMAND'; END IF;
 IF p_action='request' AND NOT p_is_partner THEN
  IF (p_body-ARRAY['expected_revision','visible'])<>'{}'::jsonb OR jsonb_typeof(p_body->'visible') IS DISTINCT FROM 'boolean' OR
  jsonb_typeof(p_body->'expected_revision') IS DISTINCT FROM 'number' OR (p_body->>'expected_revision') !~ '^[0-9]{1,13}$'
  THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_COMMAND'; END IF;
  expected:=(p_body->>'expected_revision')::bigint;
  IF expected>1000000000000 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_COMMAND'; END IF;
  visible:=(p_body->>'visible')::boolean;
  payload:=jsonb_build_object('op','visibility','catalog',p_catalog,'expected',expected,'visible',visible);
 ELSIF p_action='result' AND p_is_partner THEN
  IF (p_body-ARRAY['event_id','visible','outcome','external_id'])<>'{}'::jsonb OR jsonb_typeof(p_body->'visible') IS DISTINCT FROM 'boolean' OR
     jsonb_typeof(p_body->'event_id') IS DISTINCT FROM 'string' OR (p_body->>'event_id') !~ '^[A-Za-z0-9_.:-]{1,128}$' OR jsonb_typeof(p_body->'outcome') IS DISTINCT FROM 'string'
  THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_COMMAND'; END IF;
  IF p_body ? 'external_id' AND p_body->'external_id'<>'null'::jsonb AND
     (jsonb_typeof(p_body->'external_id') IS DISTINCT FROM 'string' OR (p_body->>'external_id') !~ '^[A-Za-z0-9_.:-]{1,128}$')
  THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_COMMAND'; END IF;
  visible:=(p_body->>'visible')::boolean;outcome:=p_body->>'outcome';external_ref:=p_body->>'external_id';event_ref:=p_body->>'event_id';
  payload:=jsonb_build_object('op','visibility_result','catalog',p_catalog,'event',event_ref,'visible',visible,'outcome',outcome,'external',external_ref);
 ELSIF p_action='ack' AND p_is_partner THEN
  IF p_body<>'{}'::jsonb THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_COMMAND'; END IF;
  event_ref:=p_catalog;payload:=jsonb_build_object('op','ack','event',event_ref);
 ELSE RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='NOT_FOUND_OR_NOT_AUTHORIZED'; END IF;
 command_actor:=CASE WHEN p_is_partner THEN 'partner:'||p_partner ELSE 'seller:'||p_seller END;
 SELECT e.partner_id INTO assigned FROM bzs_private.commerce_enrollments e WHERE e.seller_id=p_seller FOR UPDATE;
 IF assigned IS NULL OR (p_is_partner AND assigned IS DISTINCT FROM p_partner)
 THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='NOT_FOUND_OR_NOT_AUTHORIZED'; END IF;
 SELECT * INTO prior FROM bzs_private.commerce_commands c WHERE c.seller_id=p_seller AND c.actor=command_actor AND c.command_id=p_key;
 IF FOUND THEN
  IF prior.operation_json::jsonb IS DISTINCT FROM payload THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='IDEMPOTENCY_CONFLICT'; END IF;
  RETURN prior.response_json::jsonb;
 END IF;
 IF p_action='ack' THEN
  SELECT * INTO existing FROM bzs_private.commerce_outbox e WHERE e.seller_id=p_seller AND e.partner_id=assigned AND e.event_id=event_ref;
  IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='EVENT_NOT_FOUND'; END IF;
  IF existing.kind IN ('PUBLISH','UNLIST') THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='VISIBILITY_RESULT_REQUIRED'; END IF;
  IF existing.state<>'PENDING' THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='EVENT_NOT_PENDING'; END IF;
  UPDATE bzs_private.commerce_outbox SET state='ACKNOWLEDGED' WHERE event_id=event_ref;
  result:=jsonb_build_object('event_id',event_ref,'state','ACKNOWLEDGED');
 ELSE
  product:=bzs_private.product_projection(p_seller,p_catalog);
  IF p_action='request' THEN
   IF (product->>'revision')::bigint<>expected THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='STALE_REVISION'; END IF;
   IF visible THEN
    IF product->>'status' NOT IN ('LOCAL_APPROVED','REJECTED','UNLISTED') OR (product->>'available')::integer<=0
    THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='NOT_PUBLISHABLE'; END IF;
    -- Temporary staging bytes only: verify exact approved receipt hash and file hash.
    IF NOT bzs_private.prepared_media_bound(p_seller,p_catalog,product->>'receipt_hash')
    THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='PREPARED_MEDIA_REQUIRED'; END IF;
    new_state:='SUBMISSION_PENDING';event_kind:='PUBLISH';
   ELSE
    IF product->>'status'<>'VISIBLE' THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='NOT_VISIBLE'; END IF;
    new_state:='UNLIST_PENDING';event_kind:='UNLIST';
   END IF;
   UPDATE bzs_private.commerce_products SET status=new_state,revision=revision+1 WHERE seller_id=p_seller AND catalog_id=p_catalog;
   updated:=bzs_private.product_projection(p_seller,p_catalog);
   SELECT jsonb_object_agg(k,updated->k) INTO scope FROM unnest(ARRAY['catalog_id','name','description','category','domain_code','materials','dimensions','primary_color','unit_price_paise','available','status','revision','external_id','prepared_asset']) k;
   event_ref:=replace(gen_random_uuid()::text,'-','');
   INSERT INTO bzs_private.commerce_outbox(event_id,seller_id,partner_id,kind,entity_id,payload_json,state,created_at)
   VALUES(event_ref,p_seller,assigned,event_kind,p_catalog,scope::text,'PENDING',bzs_private.utc_stamp());
   result:=jsonb_build_object('product',updated,'event_id',event_ref);
  ELSE
   event_kind:=CASE WHEN visible THEN 'PUBLISH' ELSE 'UNLIST' END;
   SELECT * INTO existing FROM bzs_private.commerce_outbox e WHERE e.seller_id=p_seller AND e.partner_id=assigned AND e.event_id=event_ref AND e.kind=event_kind AND e.entity_id=p_catalog AND e.state='PENDING';
   IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='EVENT_NOT_PENDING'; END IF;
   IF visible AND product->>'status' NOT IN ('SUBMISSION_PENDING','SUBMISSION_ACCEPTED') OR NOT visible AND product->>'status'<>'UNLIST_PENDING'
   THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='PUBLICATION_STATE_CONFLICT'; END IF;
   IF visible THEN
    IF outcome NOT IN ('ACCEPTED','VISIBLE','REJECTED') THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_VISIBILITY_OUTCOME'; END IF;
    IF outcome IN ('ACCEPTED','VISIBLE') AND external_ref IS NULL THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='EXTERNAL_ID_REQUIRED'; END IF;
    IF outcome='REJECTED' AND external_ref IS NOT NULL THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='UNEXPECTED_EXTERNAL_ID'; END IF;
    IF product->>'external_id' IS NOT NULL AND external_ref IS NOT NULL AND product->>'external_id'<>external_ref
    THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='EXTERNAL_ID_CONFLICT'; END IF;
    IF outcome='ACCEPTED' AND product->>'status'='SUBMISSION_ACCEPTED' THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='PUBLICATION_ALREADY_ACCEPTED'; END IF;
    new_state:=CASE WHEN outcome='ACCEPTED' THEN 'SUBMISSION_ACCEPTED' ELSE outcome END;
    external_ref:=coalesce(external_ref,product->>'external_id');
   ELSE
    IF outcome NOT IN ('UNLISTED','REJECTED') OR external_ref IS NOT NULL THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='INVALID_VISIBILITY_OUTCOME'; END IF;
    new_state:=CASE WHEN outcome='UNLISTED' THEN 'UNLISTED' ELSE 'VISIBLE' END;external_ref:=product->>'external_id';
   END IF;
   BEGIN
    UPDATE bzs_private.commerce_products SET status=new_state,external_id=external_ref,revision=revision+1 WHERE seller_id=p_seller AND catalog_id=p_catalog;
   EXCEPTION WHEN unique_violation THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='EXTERNAL_ID_CONFLICT'; END;
   IF outcome<>'ACCEPTED' THEN UPDATE bzs_private.commerce_outbox SET state=CASE WHEN outcome='REJECTED' THEN 'REJECTED' ELSE 'ACKNOWLEDGED' END WHERE event_id=event_ref; END IF;
   result:=bzs_private.product_projection(p_seller,p_catalog);
  END IF;
 END IF;
 INSERT INTO bzs_private.commerce_commands(seller_id,actor,command_id,fingerprint,operation_json,response_json,created_at)
 VALUES(p_seller,command_actor,p_key,encode(sha256(convert_to(payload::text,'UTF8')),'hex'),payload::text,result::text,bzs_private.utc_stamp());
 RETURN result;
END $$;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA bzs_private FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.bzs_trusted_media_plan(UUID,TEXT,BIGINT,TEXT),public.bzs_trusted_media_finalize(UUID,TEXT,BIGINT,TEXT,UUID,TEXT,TEXT,INTEGER,INTEGER,TEXT),public.bzs_trusted_partner_asset(UUID,TEXT,TEXT) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.bzs_trusted_media_plan(UUID,TEXT,BIGINT,TEXT),public.bzs_trusted_media_finalize(UUID,TEXT,BIGINT,TEXT,UUID,TEXT,TEXT,INTEGER,INTEGER,TEXT),public.bzs_trusted_partner_asset(UUID,TEXT,TEXT) TO service_role;
COMMIT;
