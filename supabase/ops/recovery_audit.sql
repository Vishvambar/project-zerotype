-- Operator-only read-only verification after an authorized isolated restore.
-- Returns aggregate counts only. Does NOT inspect Storage bytes, alter grants,
-- delete objects, restore data, repair counters, or expose seller evidence.
WITH
cancelled AS (
 SELECT l.seller_id,l.order_id,l.catalog_id,sum(l.quantity) AS qty
 FROM bzs_private.commerce_cancel_lines l JOIN bzs_private.commerce_cancel_cases c
 ON (l.seller_id,l.order_id,l.case_id)=(c.seller_id,c.order_id,c.case_id)
 WHERE c.state='CONFIRMED' GROUP BY l.seller_id,l.order_id,l.catalog_id
),
reserved AS (
 SELECT l.seller_id,l.catalog_id,sum(l.quantity-coalesce(c.qty,0)) AS qty
 FROM bzs_private.commerce_order_lines l JOIN bzs_private.commerce_orders o
 ON (l.seller_id,l.order_id)=(o.seller_id,o.order_id)
 LEFT JOIN cancelled c ON (l.seller_id,l.order_id,l.catalog_id)=(c.seller_id,c.order_id,c.catalog_id)
 WHERE o.state IN ('RESERVED','ACCEPTED','PACKED')
 GROUP BY l.seller_id,l.catalog_id
),
checks AS (
 SELECT
  (SELECT count(*) FROM bzs_private.commerce_products p LEFT JOIN reserved r ON (p.seller_id,p.catalog_id)=(r.seller_id,r.catalog_id)
   WHERE p.reserved<>coalesce(r.qty,0))::int AS reservation_mismatches,
  -- The raw digest is of the exact upstream response. receipt_json is the
  -- deliberately redacted projection, so hashing it as raw bytes is wrong.
  (SELECT count(*) FROM bzs_private.commerce_products p WHERE p.receipt_hash_version='raw-json-sha256-v1'
   AND (p.receipt_hash !~ '^[0-9a-f]{64}$' OR NOT EXISTS(
    SELECT 1 FROM bzs_private.commerce_commands c
    WHERE c.seller_id=p.seller_id AND c.actor='seller:'||p.seller_id
      AND c.operation_json::jsonb->>'op'='import'
      AND c.operation_json::jsonb->>'session_id'=p.source_session_id
      AND c.operation_json::jsonb->>'digest'=p.receipt_hash
      AND c.operation_json::jsonb->>'hash_version'='raw-json-sha256-v1'
      AND c.response_json::jsonb->>'catalog_id'=p.catalog_id
      AND c.response_json::jsonb->>'receipt_hash'=p.receipt_hash
   )))::int AS raw_receipt_binding_mismatches,
  (SELECT count(*) FROM bzs_private.commerce_assets a JOIN bzs_private.commerce_products p USING(seller_id,catalog_id)
   WHERE a.receipt_hash<>p.receipt_hash OR (a.data IS NOT NULL AND a.sha256<>encode(sha256(a.data),'hex'))
   OR (a.storage_key IS NOT NULL AND a.sha256 IS DISTINCT FROM p.receipt_json::jsonb->>'studio_sha256'))::int AS prepared_binding_mismatches,
  (SELECT count(*) FROM bzs_private.commerce_assets a WHERE a.storage_key IS NOT NULL
   AND NOT EXISTS(SELECT 1 FROM storage.objects o WHERE o.bucket_id='bzs-prepared' AND o.name=a.storage_key))::int AS missing_prepared_metadata,
  (SELECT count(*) FROM bzs_private.media_journal j WHERE j.phase='COMMITTED' AND NOT EXISTS(
   SELECT 1 FROM bzs_private.commerce_assets a WHERE a.seller_id=j.seller_id AND a.catalog_id=j.catalog_id AND a.storage_key=j.object_key AND a.sha256=j.expected_sha AND a.receipt_hash=j.receipt_hash))::int AS committed_media_without_binding,
  (SELECT count(*) FROM bzs_private.intake_objects i JOIN bzs_private.intake_sessions s USING(session_id)
   WHERE s.phase='ARCHIVED' AND NOT EXISTS(SELECT 1 FROM storage.objects o WHERE o.bucket_id='bzs-raw' AND o.name=i.object_key))::int AS missing_archived_raw_metadata,
  (SELECT count(*) FROM storage.objects o WHERE (o.bucket_id='bzs-prepared' AND NOT EXISTS(
   SELECT 1 FROM bzs_private.media_journal j WHERE j.object_key=o.name)) OR
   (o.bucket_id='bzs-raw' AND NOT EXISTS(SELECT 1 FROM bzs_private.intake_objects i WHERE i.object_key=o.name)))::int AS orphan_storage_metadata,
  (SELECT count(*) FROM storage.buckets WHERE id IN ('bzs-raw','bzs-prepared') AND public=false)::int AS private_bucket_count,
  (SELECT count(*) FROM pg_policies WHERE schemaname='storage' AND policyname IN (
   'bzs_prepared_no_client_objects','bzs_prepared_no_client_bucket','bzs_raw_no_client_objects','bzs_raw_no_client_bucket')
   AND permissive='RESTRICTIVE')::int AS restrictive_storage_policy_count,
  (SELECT count(*) FROM bzs_private.media_journal WHERE phase='PLANNED')::int AS planned_media,
  (SELECT count(*) FROM bzs_private.intake_sessions WHERE phase='PLANNED')::int AS planned_intake,
  (SELECT count(*) FROM bzs_private.commerce_products WHERE receipt_hash_version='legacy-canonical-sha256-v1')::int AS legacy_receipts
)
SELECT *,
 (reservation_mismatches+raw_receipt_binding_mismatches+prepared_binding_mismatches+
 missing_prepared_metadata+committed_media_without_binding+missing_archived_raw_metadata+orphan_storage_metadata=0
 AND private_bucket_count=2 AND restrictive_storage_policy_count=4) AS metadata_integrity_pass
FROM checks;
