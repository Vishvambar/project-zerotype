import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { randomUUID } from 'node:crypto';
import pg from 'pg';

// This test deliberately supports only a disposable local CI PostgreSQL server.
// It never reads a production DSN, project URL, or personal credentials.
const enabled = process.env.BZS_LOCAL_PG_TEST === '1';
const password = process.env.BZS_LOCAL_PG_PASSWORD;
const P='44444444-4444-4444-8444-444444444444';
const S='11111111-1111-4111-8111-111111111111';
const database='bzs_ci_'+randomUUID().replaceAll('-','');

async function connect(dbname) {
 const c=new pg.Client({host:'127.0.0.1',port:5432,user:'postgres',database:dbname,password,connectionTimeoutMillis:5000,statement_timeout:15000});
 await c.connect();return c;
}
async function setUser(c,user) {
 await c.query("SELECT set_config('request.jwt.claim.sub',$1,false)",[user]);
 await c.query('SET ROLE authenticated');
}
async function reserve(c,key,order,qty=1) {
 return (await c.query("SELECT bzs_reserve_order('s1',$1,$2::jsonb) AS value",[key,JSON.stringify({order_id:order,lines:[{catalog_id:'pot',quantity:qty,unit_price_paise:15025}]})])).rows[0].value;
}

test('native PostgreSQL: eight concurrent partner reservations, stable replay and stock protection',{skip:!enabled,timeout:60000},async t=>{
 assert.ok(password,'local fixture password is required');
 const admin=await connect('postgres');
 await admin.query("DO $$ BEGIN IF NOT EXISTS(SELECT 1 FROM pg_roles WHERE rolname='anon') THEN CREATE ROLE anon NOLOGIN; END IF; IF NOT EXISTS(SELECT 1 FROM pg_roles WHERE rolname='authenticated') THEN CREATE ROLE authenticated NOLOGIN; END IF; IF NOT EXISTS(SELECT 1 FROM pg_roles WHERE rolname='service_role') THEN CREATE ROLE service_role NOLOGIN; END IF; END $$;");
 await admin.query('CREATE DATABASE '+database);
 const connections=[];
 t.after(async()=>{
  await Promise.allSettled(connections.map(c=>c.end()));
  // Exclusively the random database created above; never remove a pre-existing project.
  try { await admin.query('DROP DATABASE '+database+' WITH (FORCE)'); } finally { await admin.end(); }
 });
 const setup=await connect(database);connections.push(setup);
 await setup.query(`CREATE SCHEMA storage; CREATE TABLE storage.buckets(id TEXT PRIMARY KEY,name TEXT NOT NULL,public BOOLEAN NOT NULL,file_size_limit BIGINT,allowed_mime_types TEXT[]);
 CREATE TABLE storage.objects(id UUID DEFAULT gen_random_uuid(),bucket_id TEXT REFERENCES storage.buckets(id),name TEXT,UNIQUE(bucket_id,name));
 ALTER TABLE storage.buckets ENABLE ROW LEVEL SECURITY; ALTER TABLE storage.objects ENABLE ROW LEVEL SECURITY;
 GRANT USAGE ON SCHEMA storage TO anon,authenticated; GRANT SELECT,INSERT,UPDATE,DELETE ON ALL TABLES IN SCHEMA storage TO anon,authenticated;
 CREATE POLICY fixture_broad_objects ON storage.objects FOR ALL TO authenticated USING(true) WITH CHECK(true);
 CREATE POLICY fixture_broad_buckets ON storage.buckets FOR ALL TO authenticated USING(true) WITH CHECK(true);
 CREATE SCHEMA auth; CREATE TABLE auth.users(id UUID PRIMARY KEY);
 CREATE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS
 $$ SELECT nullif(current_setting('request.jwt.claim.sub', true),'')::uuid $$;
 INSERT INTO auth.users VALUES ('${S}'),('${P}');`);
 for (const file of ['202612310001_merchant_private.sql','202612310002_catalogue_rpc.sql','202612310003_reservations.sql','202612310004_order_lifecycle.sql','202612310005_item_cases.sql','202612310006_publication_outbox.sql','202612310007_settlements.sql','202612310008_support.sql','202612310009_reconciliation.sql','202612310010_verified_intake_receipt.sql','202612310011_private_media.sql','202612310012_raw_intake_storage.sql','202612310013_simulator_guard.sql','20261231163152_privacy_intake_withdrawal.sql']) {
  await setup.query(await readFile(new URL('../migrations/'+file,import.meta.url),'utf8'));
 }
 await setup.query(`INSERT INTO bzs_private.commerce_enrollments VALUES ('s1','p1');
 INSERT INTO bzs_private.seller_principals(user_id,seller_id) VALUES ('${S}','s1');
 INSERT INTO bzs_private.partner_principals(user_id,partner_id) VALUES ('${P}','p1');
 INSERT INTO bzs_private.commerce_products(seller_id,catalog_id,partner_id,receipt_json,receipt_hash,source_session_id,source_revision,draft_version,name,description,category,domain_code,unit_price_paise,on_hand,status,external_id)
 VALUES('s1','pot','p1','{"final_price_inr":150.25}','hash','session',3,4,'Clay pot','Handmade','Pottery','ONDC:RET16',15025,1,'VISIBLE','ext');`);
 const workers=await Promise.all(Array.from({length:8},()=>connect(database)));connections.push(...workers);
 await Promise.all(workers.map(c=>setUser(c,P)));
 const results=await Promise.allSettled(workers.map((c,i)=>reserve(c,'cmd'+i,'order'+i)));
 const successes=results.filter(x=>x.status==='fulfilled');
 assert.equal(successes.length,1);
 for(const r of results.filter(x=>x.status==='rejected')) assert.match(r.reason.message,/INSUFFICIENT_STOCK/);
 const win=results.findIndex(r=>r.status==='fulfilled');
 const replay=await Promise.all(workers.map(c=>reserve(c,'cmd'+win,'order'+win)));
 for(const r of replay) assert.deepEqual(r,successes[0].value);
 const counts=(await setup.query(`SELECT (SELECT count(*) FROM bzs_private.commerce_orders)::int AS orders,
 (SELECT count(*) FROM bzs_private.commerce_commands)::int AS commands,
 (SELECT count(*) FROM bzs_private.commerce_outbox)::int AS events,
 (SELECT reserved FROM bzs_private.commerce_products)::int AS reserved`)).rows[0];
 assert.deepEqual(counts,{orders:1,commands:1,events:1,reserved:1});
 const seller=await connect(database);connections.push(seller);await setUser(seller,S);
 await assert.rejects(seller.query("SELECT bzs_catalogue_command('pot','lower','stock','{\"expected_revision\":2,\"on_hand\":0}'::jsonb)"),/STOCK_BELOW_RESERVED/);
 // Exercise the newly ported state machine against native PostgreSQL too.
 const order='order'+win;
 const sell=(key,body)=>seller.query('SELECT bzs_seller_order_action($1,$2,$3::jsonb)',[order,key,JSON.stringify(body)]);
 const event=(key,body)=>workers[0].query("SELECT bzs_partner_order_event('s1',$1,$2,$3::jsonb)",[order,key,JSON.stringify(body)]);
 await sell('accept',{expected_revision:1,action:'accept'});
 await sell('pack',{expected_revision:2,action:'pack'});
 await event('handoff',{expected_revision:3,event:'handoff'});
 await event('deliver',{expected_revision:4,event:'deliver'});
 const partnerCase=(key,action,body)=>workers[0].query("SELECT bzs_partner_case_command('s1',$1,'return1',$2,$3,$4::jsonb)",[order,key,action,JSON.stringify(body)]);
 await partnerCase('return-request','return_request',{expected_order_revision:5,reason:'fixture',lines:[{catalog_id:'pot',quantity:1}]});
 await partnerCase('return-receive','return_event',{expected_revision:1,event:'received'});
 await seller.query("SELECT bzs_seller_case_command($1,'return1','inspect','return_inspect',$2::jsonb)",[order,JSON.stringify({expected_revision:2,lines:[{catalog_id:'pot',sellable_quantity:1}]})]);
 const returns=await Promise.all(workers.map(c=>c.query("SELECT bzs_partner_case_command('s1',$1,'return1','complete','return_event',$2::jsonb) AS value",[order,JSON.stringify({expected_revision:3,event:'complete'})])));
 for(const r of returns) assert.equal(r.rows[0].value.state,'COMPLETED');
 const final=(await setup.query("SELECT on_hand,reserved FROM bzs_private.commerce_products")).rows[0];
 assert.deepEqual(final,{on_hand:1,reserved:0});

 // Native PostgreSQL also executes the publication, reconciliation, reporting
 // and support paths; these are partner fixture outcomes, never live ONDC.
 let report=await seller.query("SELECT bzs_operations() AS value");
 assert.equal(report.rows[0].value.reservation_mismatch_count,0);
 const statement={statement_ref:'native-fixture',expected_statement_revision:0,lines:[{reference:'gross',kind:'MERCHANDISE',amount_paise:15025},{reference:'fee',kind:'FEE',amount_paise:-500}],reported_payout_paise:14000,payout_ref:'fixture-payout'};
 const recorded=await workers[0].query("SELECT bzs_report_statement('s1',$1,'statement1',$2::jsonb) AS value",[order,JSON.stringify(statement)]);
 assert.equal(recorded.rows[0].value.variance_paise,-525);
 const earn=await seller.query("SELECT bzs_earnings() AS value");assert.equal(earn.rows[0].value[0].status,'PARTNER_REPORTED_MISMATCH');
 const ticket=await seller.query("SELECT bzs_support_open('ticket1',$1::jsonb) AS value",[JSON.stringify({category:'settlement',summary:'fixture report differs',order_id:order})]);
 const caseId=ticket.rows[0].value.case_id;
 await workers[0].query("SELECT bzs_partner_support_action('s1',$1,'propose',$2::jsonb)",[caseId,JSON.stringify({expected_revision:1,action:'propose_resolution',note:'fixture correction'})]);
 const closed=await seller.query("SELECT bzs_support_action($1,'close',$2::jsonb) AS value",[caseId,JSON.stringify({expected_revision:2,action:'accept_resolution'})]);
 assert.equal(closed.rows[0].value.state,'CLOSED');
 const product=(await seller.query("SELECT bzs_get_product('pot') AS value")).rows[0].value;
 const unlist=(await seller.query("SELECT bzs_visibility_request('pot','unlist',$1::jsonb) AS value",[JSON.stringify({expected_revision:product.revision,visible:false})])).rows[0].value;
 const unlisted=(await workers[0].query("SELECT bzs_visibility_result('s1','pot','unlisted',$1::jsonb) AS value",[JSON.stringify({event_id:unlist.event_id,visible:false,outcome:'UNLISTED'})])).rows[0].value;
 assert.equal(unlisted.status,'UNLISTED');
 await assert.rejects(workers[0].query("SELECT bzs_partner_product('s1','pot')"),/PRODUCT_NOT_AUTHORIZED/);

 // The new privileged bridge is tested against native PostgreSQL as well.
 const session='aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
 await Promise.all(workers.map(async c=>{await c.query('RESET ROLE');await c.query('SET ROLE service_role');}));
 const details={notice_version:'artisan-intake-v2-storage',language:'mr',photo_count:1,includes_story:false,includes_voice:false};
 const admissions=await Promise.allSettled(workers.map(c=>c.query("SELECT bzs_trusted_intake_admit($1::uuid,$2,'create',$3::jsonb) AS value",[S,session,JSON.stringify(details)])));
 assert.equal(admissions.filter(x=>x.status==='fulfilled').length,4);
 for(const failed of admissions.filter(x=>x.status==='rejected'))assert.match(failed.reason.message,/AI_ADMISSION_LIMIT/);
 const receipt={catalog_id:'native-new',seller_id:'s1',source_session_id:session,session_revision:4,draft_version:3,status:'LOCAL_LISTING_SAVED',external_marketplace_status:'NOT_SUBMITTED',product_name:'Fixture',description_en:'Fixture',category:'Pottery',domain_code:'ONDC:RET16',final_price_inr:100.50,stock_count:3,studio_image_url:'/private/fixture.png',studio_sha256:'a'.repeat(64)};
 const imported=(await workers[0].query("SELECT bzs_trusted_receipt_import($1::uuid,$2,4,'trusted-import',$3) AS value",[S,session,JSON.stringify(receipt)])).rows[0].value;
 assert.equal(imported.unit_price_paise,10050);
 const plan=(await workers[0].query("SELECT bzs_trusted_media_plan($1::uuid,'native-new',1,'media') AS value",[S])).rows[0].value;
 await setup.query("INSERT INTO storage.objects(bucket_id,name) VALUES('bzs-prepared',$1)",[plan.object_key]);
 const prepared=(await workers[0].query("SELECT bzs_trusted_media_finalize($1::uuid,'native-new',1,'media',$2::uuid,$3,'image/png',40,32,'decoded-no-private-metadata-v1') AS value",[S,plan.journal_id,'a'.repeat(64)])).rows[0].value;
 assert.equal(prepared.prepared_asset.sha256,'a'.repeat(64));
 const intent=(await seller.query("SELECT bzs_visibility_request('native-new','publish','{\"expected_revision\":2,\"visible\":true}'::jsonb) AS value")).rows[0].value;
 assert.equal(intent.product.status,'SUBMISSION_PENDING');
 const served=(await workers[0].query("SELECT bzs_trusted_partner_asset($1::uuid,'s1',$2) AS value",[P,prepared.prepared_asset.asset_id])).rows[0].value;
 assert.equal(served.object_key,plan.object_key);
 await assert.rejects(seller.query("SELECT bzs_trusted_media_plan($1::uuid,'native-new',1,'attack')",[S]),/permission denied/);
 // Test simulator gate on real PostgreSQL, same private schema as mobile reads.
 const SS='77777777-7777-4777-8777-777777777777',SP='88888888-8888-4888-8888-888888888888';
 await setup.query(`INSERT INTO auth.users VALUES ('${SS}'),('${SP}');
 INSERT INTO bzs_private.commerce_enrollments VALUES ('sim-native','sim-market');
 INSERT INTO bzs_private.seller_principals(user_id,seller_id) VALUES ('${SS}','sim-native');
 INSERT INTO bzs_private.partner_principals(user_id,partner_id) VALUES ('${SP}','sim-market');
 INSERT INTO bzs_private.simulator_fixtures VALUES ('sim-native','sim-market');
 INSERT INTO bzs_private.commerce_products(seller_id,catalog_id,partner_id,receipt_json,receipt_hash,source_session_id,source_revision,draft_version,name,description,category,domain_code,unit_price_paise,on_hand,status,external_id)
 VALUES ('sim-native','sim-pot','sim-market','{"final_price_inr":150.25}','sim-hash','sim-session',1,1,'Synthetic pot','Fixture','Pottery','ONDC:RET16',15025,2,'VISIBLE','sim-ext');`);
 const simOperator=await connect(database);connections.push(simOperator);await setUser(simOperator,SP);
 await assert.rejects(simOperator.query('SELECT bzs_simulator_scope()'),/SIMULATOR_DISABLED/);
 await setup.query('UPDATE bzs_private.simulator_settings SET enabled=TRUE');
 const scope=(await simOperator.query('SELECT bzs_simulator_scope() AS value')).rows[0].value;
 assert.deepEqual(scope.sellers,['sim-native']);
 await assert.rejects(simOperator.query("SELECT bzs_simulator_action('s1','orders',null,null,null,'{}')"),/SIMULATOR_FIXTURE_REQUIRED/);
 const cmd={order_id:'sim-native-order',lines:[{catalog_id:'sim-pot',quantity:1,unit_price_paise:15025}]};
 const simReserve=()=>simOperator.query("SELECT bzs_simulator_action('sim-native','reserve',null,null,'sim-native-cmd',$1::jsonb) AS value",[JSON.stringify(cmd)]);
 const simFirst=(await simReserve()).rows[0].value;
 assert.equal(simFirst.state,'RESERVED');assert.deepEqual((await simReserve()).rows[0].value,simFirst);
 const simSeller=await connect(database);connections.push(simSeller);await setUser(simSeller,SS);
 assert.equal((await simSeller.query("SELECT bzs_get_order('sim-native-order') AS value")).rows[0].value.state,'RESERVED');
 assert.equal((await simSeller.query("SELECT bzs_get_product('sim-pot') AS value")).rows[0].value.reserved,1);
 const raceOperators=await Promise.all([connect(database),connect(database)]);connections.push(...raceOperators);
 await Promise.all(raceOperators.map(c=>setUser(c,SP)));
 const simRace=await Promise.allSettled(raceOperators.map((c,i)=>c.query("SELECT bzs_simulator_action('sim-native','reserve',null,null,$1,$2::jsonb) AS value",['sim-race-'+i,JSON.stringify({order_id:'sim-race-order-'+i,lines:[{catalog_id:'sim-pot',quantity:1,unit_price_paise:15025}]})])));
 assert.equal(simRace.filter(x=>x.status==='fulfilled').length,1);
 assert.match(simRace.find(x=>x.status==='rejected').reason.message,/INSUFFICIENT_STOCK/);
 assert.equal((await simSeller.query("SELECT bzs_get_product('sim-pot') AS value")).rows[0].value.reserved,2);

 await setup.query('UPDATE bzs_private.simulator_settings SET enabled=FALSE');
 await assert.rejects(simReserve(),/SIMULATOR_DISABLED/);
 const auditSql=await readFile(new URL('../ops/recovery_audit.sql',import.meta.url),'utf8');
 const audit=(await setup.query(auditSql)).rows[0];
 assert.equal(audit.metadata_integrity_pass,true,JSON.stringify(audit));
 assert.equal(audit.reservation_mismatches,0);
 // Consent withdrawal must work on native PostgreSQL too. The receipt is
 // already approved and remains readable; new AI processing is blocked.
 const withdrawal=(await seller.query("SELECT bzs_intake_privacy_withdraw($1,true) AS value",[session])).rows[0].value;
 assert.equal(withdrawal.status,'PAUSED_PENDING_REVIEW');
 assert.deepEqual((await seller.query("SELECT bzs_intake_privacy_withdraw($1,true) AS value",[session])).rows[0].value,withdrawal);
 await assert.rejects(workers[0].query("SELECT bzs_trusted_privacy_check($1::uuid,$2)",[S,session]),/AI_CONSENT_WITHDRAWN/);
 await assert.rejects(workers[0].query("SELECT bzs_trusted_intake_admit($1::uuid,$2,'retry','{}')",[S,session]),/AI_CONSENT_WITHDRAWN/);
 assert.equal((await seller.query("SELECT bzs_get_product('native-new') AS value")).rows[0].value.catalog_id,'native-new');




});
