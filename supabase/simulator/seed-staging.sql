-- RUN ONLY after creating a dedicated, empty, synthetic staging project and
-- applying the migrations. This file deliberately fails until an operator
-- replaces all three placeholders and changes the explicit confirmation.
-- Create three TEST users manually in that project's Auth UI first.
-- Never copy actual seller IDs, passwords, phone numbers, addresses or money.
BEGIN;
DO $fixture$
DECLARE
 seller_clay UUID := '00000000-0000-0000-0000-000000000000';
 seller_textile UUID := '00000000-0000-0000-0000-000000000000';
 partner UUID := '00000000-0000-0000-0000-000000000000';
 confirmation TEXT := 'NOT_CONFIRMED';
BEGIN
 IF confirmation<>'DEDICATED_SYNTHETIC_PROJECT_CONFIRMED' OR
    seller_clay=seller_textile OR seller_clay=partner OR seller_textile=partner OR
    (SELECT count(*) FROM auth.users WHERE id IN (seller_clay,seller_textile,partner))<>3
 THEN RAISE EXCEPTION 'Staging fixture confirmation and three distinct existing test users required.'; END IF;
 -- Never seed alongside pre-existing commerce data or active principals.
 IF EXISTS(SELECT 1 FROM bzs_private.commerce_enrollments) OR
    EXISTS(SELECT 1 FROM bzs_private.seller_principals) OR
    EXISTS(SELECT 1 FROM bzs_private.partner_principals) OR
    EXISTS(SELECT 1 FROM bzs_private.commerce_products) OR
    EXISTS(SELECT 1 FROM bzs_private.commerce_orders)
 THEN RAISE EXCEPTION 'Fixture seed requires an empty commerce staging database; no overwrite or deletion.'; END IF;
 INSERT INTO bzs_private.commerce_enrollments VALUES ('sim-clay','sim-market'),('sim-textile','sim-market');
 INSERT INTO bzs_private.seller_principals(user_id,seller_id) VALUES (seller_clay,'sim-clay'),(seller_textile,'sim-textile');
 INSERT INTO bzs_private.partner_principals(user_id,partner_id) VALUES (partner,'sim-market');
 INSERT INTO bzs_private.simulator_fixtures VALUES ('sim-clay','sim-market'),('sim-textile','sim-market');
 -- These are explicitly synthetic commerce-only starter products, not AI approvals,
 -- uploaded images, real publications, or network results. For image/voice/AI testing,
 -- create a fresh listing through the actual seller app and its approved AI bridge.
 INSERT INTO bzs_private.commerce_products(seller_id,catalog_id,partner_id,receipt_json,receipt_hash,source_session_id,source_revision,draft_version,name,description,category,domain_code,unit_price_paise,on_hand,status,external_id)
 VALUES
 ('sim-clay','sim-pot','sim-market','{"final_price_inr":150.25,"materials":["Clay"],"synthetic_fixture":true}','sim-fixture-pot','sim-seed-pot',1,1,'TEST clay pot','Synthetic catalogue starter only','Pottery & Claycraft','ONDC:RET16',15025,20,'VISIBLE','sim-external-pot'),
 ('sim-textile','sim-scarf','sim-market','{"final_price_inr":99.01,"materials":["Textile"],"synthetic_fixture":true}','sim-fixture-scarf','sim-seed-scarf',1,1,'TEST scarf','Synthetic catalogue starter only','Textiles','ONDC:RET12',9901,20,'VISIBLE','sim-external-scarf');
 UPDATE bzs_private.simulator_settings SET enabled=TRUE WHERE singleton;
END $fixture$;
COMMIT;
-- To stop simulation (DB operator only), explicitly execute:
-- UPDATE bzs_private.simulator_settings SET enabled=FALSE WHERE singleton;
-- This does not erase the test audit or disable independent normal merchant actors.
