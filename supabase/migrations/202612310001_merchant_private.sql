-- Stage 1: additive schema only. No legacy tables changed, no user enrollment or live data.
-- Source: verified SQLite schema v3 and support ledger. Prepared bytes temporarily retained
-- for parity; private Storage migration and upload/receipt verification remain separate gates.
BEGIN;
CREATE SCHEMA bzs_private;
REVOKE ALL ON SCHEMA bzs_private FROM PUBLIC, anon, authenticated;

CREATE TABLE bzs_private.commerce_metadata(schema_version INTEGER NOT NULL CHECK(schema_version=3));
CREATE TABLE bzs_private.commerce_enrollments(seller_id TEXT PRIMARY KEY, partner_id TEXT NOT NULL);
CREATE TABLE bzs_private.commerce_products(
 seller_id TEXT NOT NULL, catalog_id TEXT NOT NULL, partner_id TEXT NOT NULL,
 receipt_json TEXT NOT NULL, receipt_hash TEXT NOT NULL, source_session_id TEXT NOT NULL, source_revision BIGINT NOT NULL,
 draft_version BIGINT NOT NULL, name TEXT NOT NULL, description TEXT NOT NULL,
 category TEXT NOT NULL, domain_code TEXT NOT NULL, unit_price_paise BIGINT NOT NULL CHECK(unit_price_paise>0),
 on_hand INTEGER NOT NULL CHECK(on_hand>=0), reserved INTEGER NOT NULL DEFAULT 0 CHECK(reserved>=0 AND reserved<=on_hand),
 status TEXT NOT NULL CHECK(status IN ('LOCAL_APPROVED','SUBMISSION_PENDING','SUBMISSION_ACCEPTED','VISIBLE','REJECTED','UNLIST_PENDING','UNLISTED')),
 external_id TEXT, revision BIGINT NOT NULL DEFAULT 1,
 PRIMARY KEY(seller_id,catalog_id), UNIQUE(partner_id,seller_id,external_id)
);
CREATE TABLE bzs_private.commerce_assets(
 seller_id TEXT NOT NULL, catalog_id TEXT NOT NULL, asset_id TEXT NOT NULL UNIQUE,
 sha256 TEXT NOT NULL, mime_type TEXT NOT NULL, width INTEGER NOT NULL, height INTEGER NOT NULL,
 data BYTEA NOT NULL, receipt_hash TEXT NOT NULL,
 PRIMARY KEY(seller_id,catalog_id),
 FOREIGN KEY(seller_id,catalog_id) REFERENCES bzs_private.commerce_products(seller_id,catalog_id)
);
CREATE TABLE bzs_private.commerce_orders(
 seller_id TEXT NOT NULL, order_id TEXT NOT NULL, partner_id TEXT NOT NULL,
 state TEXT NOT NULL CHECK(state IN ('RESERVED','ACCEPTED','PACKED','HANDED_OVER','DELIVERED','CANCELLED','RETURN_REQUESTED','RETURNED','RETURN_REJECTED')),
 cancel_requested INTEGER NOT NULL DEFAULT 0 CHECK(cancel_requested IN (0,1)),
 revision BIGINT NOT NULL DEFAULT 1, merchandise_total_paise BIGINT NOT NULL CHECK(merchandise_total_paise>0),
 reason TEXT, created_at TEXT NOT NULL,
 PRIMARY KEY(seller_id,order_id)
);
CREATE TABLE bzs_private.commerce_order_lines(
 seller_id TEXT NOT NULL, order_id TEXT NOT NULL, catalog_id TEXT NOT NULL,
 quantity INTEGER NOT NULL CHECK(quantity>0), unit_price_paise BIGINT NOT NULL CHECK(unit_price_paise>0),
 PRIMARY KEY(seller_id,order_id,catalog_id),
 FOREIGN KEY(seller_id,order_id) REFERENCES bzs_private.commerce_orders(seller_id,order_id),
 FOREIGN KEY(seller_id,catalog_id) REFERENCES bzs_private.commerce_products(seller_id,catalog_id)
);
CREATE TABLE bzs_private.commerce_commands(
 seller_id TEXT NOT NULL, actor TEXT NOT NULL, command_id TEXT NOT NULL,
 fingerprint TEXT NOT NULL, operation_json TEXT NOT NULL, response_json TEXT NOT NULL, created_at TEXT NOT NULL,
 PRIMARY KEY(seller_id,actor,command_id)
);
CREATE TABLE bzs_private.commerce_outbox(
 event_seq BIGINT GENERATED ALWAYS AS IDENTITY UNIQUE, event_id TEXT PRIMARY KEY, seller_id TEXT NOT NULL, partner_id TEXT NOT NULL,
 kind TEXT NOT NULL, entity_id TEXT NOT NULL, payload_json TEXT NOT NULL,
 state TEXT NOT NULL DEFAULT 'PENDING' CHECK(state IN ('PENDING','ACKNOWLEDGED','REJECTED')),
 created_at TEXT NOT NULL
);
CREATE INDEX commerce_outbox_scope ON bzs_private.commerce_outbox(partner_id,seller_id,state);
CREATE TABLE bzs_private.commerce_statements(
 seller_id TEXT NOT NULL, order_id TEXT NOT NULL, partner_id TEXT NOT NULL,
 statement_revision BIGINT NOT NULL, statement_ref TEXT NOT NULL, lines_json TEXT NOT NULL,
 order_revision_at_report INTEGER NOT NULL, order_state_at_report TEXT NOT NULL,
 expected_net_paise BIGINT NOT NULL, reported_payout_paise BIGINT, payout_ref TEXT,
 status TEXT NOT NULL CHECK(status IN ('AWAITING_PARTNER_PAYOUT','PARTNER_REPORTED_MATCH','PARTNER_REPORTED_MISMATCH')),
 created_at TEXT NOT NULL,
 PRIMARY KEY(seller_id,order_id,statement_revision), UNIQUE(seller_id,order_id,statement_ref),
 FOREIGN KEY(seller_id,order_id) REFERENCES bzs_private.commerce_orders(seller_id,order_id)
);

CREATE TABLE bzs_private.commerce_return_cases(
 seller_id TEXT NOT NULL, order_id TEXT NOT NULL, case_id TEXT NOT NULL, partner_id TEXT NOT NULL,
 state TEXT NOT NULL CHECK(state IN ('REQUESTED','RECEIVED','INSPECTED','COMPLETED','REJECTED')),
 reason TEXT NOT NULL, resolution_reason TEXT, revision BIGINT NOT NULL DEFAULT 1,
 created_at TEXT NOT NULL, updated_at TEXT NOT NULL,
 PRIMARY KEY(seller_id,order_id,case_id),
 FOREIGN KEY(seller_id,order_id) REFERENCES bzs_private.commerce_orders(seller_id,order_id)
);
CREATE TABLE bzs_private.commerce_return_lines(
 seller_id TEXT NOT NULL, order_id TEXT NOT NULL, case_id TEXT NOT NULL, catalog_id TEXT NOT NULL,
 quantity INTEGER NOT NULL CHECK(quantity>0),
 sellable_quantity INTEGER CHECK(sellable_quantity>=0 AND sellable_quantity<=quantity),
 PRIMARY KEY(seller_id,order_id,case_id,catalog_id),
 FOREIGN KEY(seller_id,order_id,case_id) REFERENCES bzs_private.commerce_return_cases(seller_id,order_id,case_id),
 FOREIGN KEY(seller_id,order_id,catalog_id) REFERENCES bzs_private.commerce_order_lines(seller_id,order_id,catalog_id)
);

CREATE TABLE bzs_private.commerce_cancel_cases(
 seller_id TEXT NOT NULL, order_id TEXT NOT NULL, case_id TEXT NOT NULL, partner_id TEXT NOT NULL,
 initiator TEXT NOT NULL CHECK(initiator IN ('seller','partner')),
 state TEXT NOT NULL CHECK(state IN ('REQUESTED','CONFIRMED','REJECTED')),
 reason TEXT NOT NULL, resolution_reason TEXT, revision BIGINT NOT NULL DEFAULT 1,
 created_at TEXT NOT NULL, updated_at TEXT NOT NULL,
 PRIMARY KEY(seller_id,order_id,case_id),
 FOREIGN KEY(seller_id,order_id) REFERENCES bzs_private.commerce_orders(seller_id,order_id)
);
CREATE TABLE bzs_private.commerce_cancel_lines(
 seller_id TEXT NOT NULL, order_id TEXT NOT NULL, case_id TEXT NOT NULL, catalog_id TEXT NOT NULL,
 quantity INTEGER NOT NULL CHECK(quantity>0),
 PRIMARY KEY(seller_id,order_id,case_id,catalog_id),
 FOREIGN KEY(seller_id,order_id,case_id) REFERENCES bzs_private.commerce_cancel_cases(seller_id,order_id,case_id),
 FOREIGN KEY(seller_id,order_id,catalog_id) REFERENCES bzs_private.commerce_order_lines(seller_id,order_id,catalog_id)
);

CREATE TABLE bzs_private.support_cases(
 seller_id TEXT NOT NULL, case_id TEXT NOT NULL, partner_id TEXT NOT NULL,
 category TEXT NOT NULL, summary TEXT NOT NULL, order_id TEXT, catalog_id TEXT,
 state TEXT NOT NULL CHECK(state IN ('OPEN','IN_REVIEW','WAITING_SELLER','PROPOSED','CLOSED')),
 escalation_requested INTEGER NOT NULL DEFAULT 0 CHECK(escalation_requested IN (0,1)),
 partner_reported_reference TEXT, revision BIGINT NOT NULL DEFAULT 1,
 created_at TEXT NOT NULL, updated_at TEXT NOT NULL,
 PRIMARY KEY(seller_id,case_id)
);
CREATE TABLE bzs_private.support_actions(
 action_id TEXT PRIMARY KEY, seller_id TEXT NOT NULL, case_id TEXT NOT NULL,
 actor TEXT NOT NULL CHECK(actor IN ('seller','partner')), action TEXT NOT NULL,
 note TEXT, revision BIGINT NOT NULL, created_at TEXT NOT NULL,
 FOREIGN KEY(seller_id,case_id) REFERENCES bzs_private.support_cases(seller_id,case_id),
 UNIQUE(seller_id,case_id,revision)
);
CREATE TABLE bzs_private.support_commands(
 seller_id TEXT NOT NULL, actor TEXT NOT NULL, command_id TEXT NOT NULL,
 fingerprint TEXT NOT NULL, response_json TEXT NOT NULL,
 PRIMARY KEY(seller_id,actor,command_id)
);

INSERT INTO bzs_private.commerce_metadata VALUES (3);
CREATE TABLE bzs_private.seller_principals(
 user_id UUID PRIMARY KEY REFERENCES auth.users(id),
 seller_id TEXT NOT NULL UNIQUE REFERENCES bzs_private.commerce_enrollments(seller_id),
 active BOOLEAN NOT NULL DEFAULT TRUE
);
CREATE TABLE bzs_private.intake_authorizations(
 attempt_id TEXT PRIMARY KEY, seller_id TEXT NOT NULL REFERENCES bzs_private.commerce_enrollments(seller_id),
 session_id TEXT NOT NULL, notice_version TEXT NOT NULL, language TEXT NOT NULL,
 photo_count INTEGER NOT NULL CHECK(photo_count>=0), includes_story BOOLEAN NOT NULL,
 includes_voice BOOLEAN NOT NULL, authorized_at TIMESTAMPTZ NOT NULL
);
CREATE TABLE bzs_private.ai_admission_attempts(
 attempt_id TEXT PRIMARY KEY, seller_id TEXT NOT NULL REFERENCES bzs_private.commerce_enrollments(seller_id),
 kind TEXT NOT NULL CHECK(kind IN ('create','retry')), created_epoch BIGINT NOT NULL
);
CREATE INDEX ai_admissions_window ON bzs_private.ai_admission_attempts(created_epoch,seller_id);
-- Private tables remain inaccessible to phone users; only explicit audited RPCs can mutate.
DO $$
DECLARE t RECORD;
BEGIN
 FOR t IN SELECT tablename FROM pg_catalog.pg_tables WHERE schemaname='bzs_private' LOOP
   EXECUTE pg_catalog.format('ALTER TABLE bzs_private.%I ENABLE ROW LEVEL SECURITY',t.tablename);
 END LOOP;
END $$;
REVOKE ALL ON ALL TABLES IN SCHEMA bzs_private FROM PUBLIC, anon, authenticated;
REVOKE ALL ON ALL SEQUENCES IN SCHEMA bzs_private FROM PUBLIC, anon, authenticated;
ALTER DEFAULT PRIVILEGES IN SCHEMA bzs_private REVOKE ALL ON TABLES FROM PUBLIC, anon, authenticated;
ALTER DEFAULT PRIVILEGES IN SCHEMA bzs_private REVOKE EXECUTE ON FUNCTIONS FROM PUBLIC, anon, authenticated;
COMMIT;
