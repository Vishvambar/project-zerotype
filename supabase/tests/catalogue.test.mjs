import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { PGlite } from '@electric-sql/pglite';

const S1 = '11111111-1111-4111-8111-111111111111';
const S2 = '22222222-2222-4222-8222-222222222222';
const P1='44444444-4444-4444-8444-444444444444';
const P2='55555555-5555-4555-8555-555555555555';
const UNKNOWN = '33333333-3333-4333-8333-333333333333';

/** Simulate the hosted Auth schema and request claim boundary, not a real auth server. */
async function fixture(seed=true) {
  const db = new PGlite();
  await db.exec(`CREATE ROLE anon NOLOGIN; CREATE ROLE authenticated NOLOGIN; CREATE ROLE service_role NOLOGIN;
  CREATE SCHEMA storage; CREATE TABLE storage.buckets(id TEXT PRIMARY KEY,name TEXT NOT NULL,public BOOLEAN NOT NULL,file_size_limit BIGINT,allowed_mime_types TEXT[]);
 CREATE TABLE storage.objects(id UUID DEFAULT gen_random_uuid(),bucket_id TEXT REFERENCES storage.buckets(id),name TEXT,UNIQUE(bucket_id,name));
 ALTER TABLE storage.buckets ENABLE ROW LEVEL SECURITY; ALTER TABLE storage.objects ENABLE ROW LEVEL SECURITY;
 GRANT USAGE ON SCHEMA storage TO anon,authenticated; GRANT SELECT,INSERT,UPDATE,DELETE ON ALL TABLES IN SCHEMA storage TO anon,authenticated;
 CREATE POLICY fixture_broad_objects ON storage.objects FOR ALL TO authenticated USING(true) WITH CHECK(true);
 CREATE POLICY fixture_broad_buckets ON storage.buckets FOR ALL TO authenticated USING(true) WITH CHECK(true);
 CREATE SCHEMA auth; CREATE TABLE auth.users(id UUID PRIMARY KEY);
  CREATE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS
    $$ SELECT nullif(current_setting('request.jwt.claim.sub', true),'')::uuid $$;
  INSERT INTO auth.users VALUES ('${S1}'),('${S2}'),('${UNKNOWN}'),('${P1}'),('${P2}');`);
  for (const f of ['202612310001_merchant_private.sql','202612310002_catalogue_rpc.sql','202612310003_reservations.sql','202612310004_order_lifecycle.sql','202612310005_item_cases.sql','202612310006_publication_outbox.sql','202612310007_settlements.sql','202612310008_support.sql','202612310009_reconciliation.sql','202612310010_verified_intake_receipt.sql','202612310011_private_media.sql','202612310012_raw_intake_storage.sql','202612310013_simulator_guard.sql','20261231163152_privacy_intake_withdrawal.sql']) {
    await db.exec(await readFile(new URL('../migrations/'+f,import.meta.url),'utf8'));
  }
  if(seed) await db.exec(`INSERT INTO bzs_private.commerce_enrollments VALUES ('s1','p1'),('s2','p2');
    INSERT INTO bzs_private.seller_principals(user_id,seller_id) VALUES ('${S1}','s1'),('${S2}','s2');
    INSERT INTO bzs_private.partner_principals(user_id,partner_id) VALUES ('${P1}','p1'),('${P2}','p2');
    INSERT INTO bzs_private.commerce_products(seller_id,catalog_id,partner_id,receipt_json,receipt_hash,source_session_id,source_revision,draft_version,name,description,category,domain_code,unit_price_paise,on_hand,status)
    VALUES ('s1','pot','p1','{"final_price_inr":150.25,"materials":["Clay"],"dimensions":null,"primary_color":null}','hash1','session1',3,4,'Clay pot','Handmade clay pot','Pottery & Claycraft','ONDC:RET16',15025,5,'LOCAL_APPROVED'),
      ('s2','pot','p2','{"final_price_inr":99.01}','hash2','session2',3,4,'Other pot','Other seller','Pottery','ONDC:RET16',9901,8,'LOCAL_APPROVED');`);
  return db;
}
/** Assume the API role and the simulated issuer-provided subject. Never do this in production client code. */
async function login(db, subject, role='authenticated') {
  await db.exec('RESET ROLE');
  await db.query("SELECT set_config('request.jwt.claim.sub',$1,false)",[subject]);
  await db.exec('SET ROLE '+role);
}
async function value(db, sql, args=[]) {return (await db.query(sql,args)).rows[0].value;}
async function command(db, key, op, body, id='pot') {
  return value(db,'SELECT public.bzs_catalogue_command($1,$2,$3,$4::jsonb) AS value',[id,key,op,JSON.stringify(body)]);
}

test('private schema permissions, distinct seller identity, no self-enrollment', async t=>{
 const db=await fixture();t.after(()=>db.close());
 await login(db,S1);
 assert.deepEqual(await value(db,'SELECT bzs_me() AS value'),{seller_id:'s1'});
 const list=await value(db,'SELECT bzs_catalogue() AS value');
 assert.equal(list.length,1);assert.equal(list[0].seller_id,'s1');
 assert.equal(list[0].receipt_json,undefined);assert.equal(list[0].original_approved_price_paise,15025);
 await assert.rejects(db.query('SELECT * FROM bzs_private.commerce_products'),/permission denied/);
 await assert.rejects(db.query("UPDATE bzs_private.seller_principals SET seller_id='s2'"),/permission denied/);
 await assert.rejects(db.query("SELECT bzs_private.product_projection('s2','pot')"),/permission denied/);
 await login(db,S2);
 assert.equal((await value(db,"SELECT bzs_get_product('pot') AS value")).seller_id,'s2');
 await login(db,UNKNOWN);
 await assert.rejects(db.query('SELECT bzs_me()'),/SELLER_AUTH_REQUIRED/);
 await login(db,'','anon');
 await assert.rejects(db.query('SELECT bzs_catalogue()'),/permission denied/);
});

test('price confirmation is strict; receipt and stock immutable, exact replay',async t=>{
 const db=await fixture();t.after(()=>db.close());await login(db,S1);
 for (const confirmed of [false,1,'true',null]) {
  await assert.rejects(command(db,'bad','price',{expected_revision:1,price_paise:18000,confirmed}),/PRICE_CONFIRMATION_REQUIRED/);
 }
 await assert.rejects(command(db,'bad','price',{expected_revision:1,price_paise:'18000',confirmed:true}),/INVALID_PRICE/);
 await assert.rejects(command(db,'bad','price',{expected_revision:1,price_paise:18000,confirmed:true,seller_id:'s2'}),/INVALID_PRICE/);
 const body={expected_revision:1,price_paise:10000000000,confirmed:true};
 const first=await command(db,'price1','price',body);
 assert.equal(first.unit_price_paise,10000000000);assert.equal(first.revision,2);assert.equal(first.on_hand,5);
 assert.equal(first.original_approved_price_paise,15025);assert.equal(first.receipt_hash,'hash1');
 assert.deepEqual(await command(db,'price1','price',body),first);
 await assert.rejects(command(db,'price1','price',{...body,price_paise:1}),/IDEMPOTENCY_CONFLICT/);
 await assert.rejects(command(db,'different','price',body),/STALE_REVISION/);
 const unchanged=await command(db,'unchanged','price',{...body,expected_revision:2});
 assert.deepEqual(unchanged,first);
 await login(db,S2);
 assert.equal((await value(db,"SELECT bzs_get_product('pot') AS value")).unit_price_paise,9901);
});

test('stock never falls below reserved; outbox emitted once; pending publication blocked',async t=>{
 const db=await fixture();t.after(()=>db.close());
 await db.exec("UPDATE bzs_private.commerce_products SET reserved=3,status='VISIBLE',external_id='external1' WHERE seller_id='s1'");
 await login(db,S1);
 await assert.rejects(command(db,'low','stock',{expected_revision:1,on_hand:2}),/STOCK_BELOW_RESERVED/);
 await assert.rejects(command(db,'price','price',{expected_revision:1,price_paise:2,confirmed:true}),/PRICE_REQUIRES_CONFIRMED_UNLISTING/);
 const first=await command(db,'stock1','stock',{expected_revision:1,on_hand:7});
 assert.equal(first.available,4);assert.equal(first.revision,2);assert.equal(first.reserved,3);
 assert.deepEqual(await command(db,'stock1','stock',{expected_revision:1,on_hand:7}),first);
 await assert.rejects(command(db,'stock1','stock',{expected_revision:1,on_hand:8}),/IDEMPOTENCY_CONFLICT/);
 await db.exec('RESET ROLE');
 assert.equal(Number(await value(db,"SELECT count(*) AS value FROM bzs_private.commerce_outbox")),1);
 const event=await value(db,"SELECT payload_json::jsonb AS value FROM bzs_private.commerce_outbox");
 assert.deepEqual(event,{available:4,revision:2,external_id:'external1'});
 await db.exec("UPDATE bzs_private.commerce_products SET status='SUBMISSION_PENDING' WHERE seller_id='s1'");
 await login(db,S1);
 await assert.rejects(command(db,'pending','stock',{expected_revision:2,on_hand:8}),/PUBLICATION_PENDING/);
 await db.exec('RESET ROLE');
 assert.equal(Number(await value(db,'SELECT count(*) AS value FROM bzs_private.commerce_commands')),1);
});

test('deactivated seller cannot read or mutate; all private tables have RLS',async t=>{
 const db=await fixture();t.after(()=>db.close());
 await db.exec("UPDATE bzs_private.seller_principals SET active=false WHERE seller_id='s1'");
 await login(db,S1);
 await assert.rejects(command(db,'blocked','stock',{expected_revision:1,on_hand:100}),/SELLER_AUTH_REQUIRED/);
 await assert.rejects(db.query("SELECT bzs_get_product('pot')"),/SELLER_AUTH_REQUIRED/);
 await db.exec('RESET ROLE');
 for (const row of (await db.query("SELECT relrowsecurity AS active FROM pg_class JOIN pg_namespace n ON n.oid=relnamespace WHERE n.nspname='bzs_private' AND relkind='r'")).rows) assert.equal(row.active,true);
});

async function reserve(db,key,body,seller='s1') {
 return value(db,'SELECT bzs_reserve_order($1,$2,$3::jsonb) AS value',[seller,key,JSON.stringify(body)]);
}
test('assigned partner only; quote, visibility, multi-line atomicity and exact replay',async t=>{
 const db=await fixture();t.after(()=>db.close());
 const one={catalog_id:'pot',quantity:3,unit_price_paise:15025};
 const body={order_id:'order1',lines:[one]};
 await login(db,S1);
 await assert.rejects(reserve(db,'r',body),/PARTNER_AUTH_REQUIRED/);
 await login(db,P2);
 await assert.rejects(reserve(db,'r',body),/NOT_FOUND_OR_NOT_AUTHORIZED/);
 await login(db,P1);
 await assert.rejects(reserve(db,'r',body),/PRODUCT_NOT_VISIBLE/);
 await db.exec('RESET ROLE');
 await db.exec("UPDATE bzs_private.commerce_products SET status='VISIBLE',external_id='ext1' WHERE seller_id='s1'");
 await login(db,P1);
 await assert.rejects(reserve(db,'wrong-quote',{order_id:'bad',lines:[{...one,unit_price_paise:100}]}),/QUOTE_PRICE_CHANGED/);
 await assert.rejects(reserve(db,'duplicate-lines',{order_id:'bad',lines:[one,one]}),/INVALID_ORDER_LINES/);
 await assert.rejects(reserve(db,'missing-line',{order_id:'bad',lines:[one,{catalog_id:'zzz',quantity:1,unit_price_paise:1}]}),/PRODUCT_NOT_FOUND/);
 await login(db,S1);
 assert.equal((await value(db,"SELECT bzs_get_product('pot') AS value")).reserved,0);
 await login(db,P1);
 const res=await reserve(db,'r',body);
 assert.equal(res.state,'RESERVED');assert.equal(res.merchandise_total_paise,45075);
 assert.deepEqual(res.lines,[one]);assert.deepEqual(await reserve(db,'r',body),res);
 await assert.rejects(reserve(db,'r',{...body,lines:[{...one,quantity:2}]}),/IDEMPOTENCY_CONFLICT/);
 await assert.rejects(reserve(db,'second',{order_id:'order2',lines:[one]}),/INSUFFICIENT_STOCK/);
 await assert.rejects(reserve(db,'different-key',body),/ORDER_ALREADY_EXISTS/);
 await login(db,S1);
 assert.deepEqual(await value(db,"SELECT bzs_get_reserved_order('order1') AS value"),res);
 const item=await value(db,"SELECT bzs_get_product('pot') AS value");
 assert.equal(item.available,2);assert.equal(item.reserved,3);
 await login(db,S2);
 await assert.rejects(db.query("SELECT bzs_get_reserved_order('order1')"),/ORDER_NOT_FOUND/);
 await db.exec('RESET ROLE');
 assert.equal(Number(await value(db,"SELECT count(*) AS value FROM bzs_private.commerce_orders")),1);
 assert.equal(Number(await value(db,"SELECT count(*) AS value FROM bzs_private.commerce_outbox")),1);
 assert.equal(Number(await value(db,"SELECT count(*) AS value FROM bzs_private.commerce_commands")),1);
 // Misconfigured dual enrollment fails closed for both roles.
 await db.exec(`INSERT INTO bzs_private.partner_principals VALUES ('${S1}','p1',true)`);
 await login(db,S1);
 await assert.rejects(db.query('SELECT bzs_me()'),/SELLER_AUTH_REQUIRED/);
 await assert.rejects(reserve(db,'dual',body),/PARTNER_AUTH_REQUIRED/);
});

test('two equivalent line orders reserve once, sorted exact paise and original receipt retained',async t=>{
 const db=await fixture();t.after(()=>db.close());
 await db.exec(`UPDATE bzs_private.commerce_products SET status='VISIBLE',external_id='ext1' WHERE seller_id='s1';
 INSERT INTO bzs_private.commerce_products(seller_id,catalog_id,partner_id,receipt_json,receipt_hash,source_session_id,source_revision,draft_version,name,description,category,domain_code,unit_price_paise,on_hand,status,external_id)
 VALUES('s1','vase','p1','{"final_price_inr":50.50}','hash3','session3',3,4,'Vase','Clay vase','Pottery','ONDC:RET16',5050,2,'VISIBLE','ext3');`);
 await login(db,P1);
 const pot={catalog_id:'pot',quantity:2,unit_price_paise:15025};
 const vase={catalog_id:'vase',quantity:1,unit_price_paise:5050};
 const original=await reserve(db,'multi',{order_id:'multi',lines:[vase,pot]});
 assert.deepEqual(original.lines,[pot,vase]);assert.equal(original.merchandise_total_paise,35100);
 assert.deepEqual(await reserve(db,'multi',{order_id:'multi',lines:[pot,vase]}),original);
 await login(db,S1);
 const list=await value(db,'SELECT bzs_catalogue() AS value');
 assert.deepEqual(list.map(x=>[x.catalog_id,x.reserved,x.available]),[['pot',2,3],['vase',1,1]]);
 await db.exec('RESET ROLE');
 assert.equal(Number(await value(db,'SELECT count(*) AS value FROM bzs_private.commerce_outbox')),2);
});

async function sellerAction(db,key,order,body) {
 return value(db,'SELECT bzs_seller_order_action($1,$2,$3::jsonb) AS value',[order,key,JSON.stringify(body)]);
}
async function partnerEvent(db,key,order,body,seller='s1') {
 return value(db,'SELECT bzs_partner_order_event($1,$2,$3,$4::jsonb) AS value',[seller,order,key,JSON.stringify(body)]);
}
test('whole-order delivery consumes stock once; aggregate return cannot bypass inspection',async t=>{
 const db=await fixture();t.after(()=>db.close());
 await db.exec("UPDATE bzs_private.commerce_products SET status='VISIBLE',external_id='ext' WHERE seller_id='s1'");
 const order='delivery';await login(db,P1);await reserve(db,'reserve',{order_id:order,lines:[{catalog_id:'pot',quantity:2,unit_price_paise:15025}]});
 await assert.rejects(partnerEvent(db,'early',order,{expected_revision:1,event:'handoff'}),/INVALID_ORDER_TRANSITION/);
 await login(db,S1);await sellerAction(db,'accept',order,{expected_revision:1,action:'accept'});
 const packed=await sellerAction(db,'pack',order,{expected_revision:2,action:'pack'});
 assert.equal(packed.state,'PACKED');
 await assert.rejects(partnerEvent(db,'seller-handoff',order,{expected_revision:3,event:'handoff'}),/PARTNER_AUTH_REQUIRED/);
 await login(db,P2);await assert.rejects(partnerEvent(db,'foreign',order,{expected_revision:3,event:'handoff'}),/NOT_FOUND_OR_NOT_AUTHORIZED/);
 await login(db,P1);
 const body={expected_revision:3,event:'handoff'};
 const handoff=await partnerEvent(db,'handoff',order,body);
 assert.equal(handoff.state,'HANDED_OVER');
 assert.deepEqual(await partnerEvent(db,'handoff',order,body),handoff);
 const completed=await partnerEvent(db,'deliver',order,{expected_revision:4,event:'deliver'});
 assert.equal(completed.state,'DELIVERED');assert.equal(completed.merchandise_total_paise,30050);
 await assert.rejects(partnerEvent(db,'return',order,{expected_revision:5,event:'return_request',reason:'Buyer request'}),/USE_ITEM_RETURN_WORKFLOW/);
 await assert.rejects(partnerEvent(db,'legacy-return',order,{expected_revision:5,event:'return_complete',sellable_return:true}),/USE_ITEM_RETURN_WORKFLOW/);
 await login(db,S1);
 const p=await value(db,"SELECT bzs_get_product('pot') AS value");
 assert.equal(p.on_hand,3);assert.equal(p.reserved,0);
 assert.deepEqual(await value(db,'SELECT bzs_orders() AS value'),[completed]);
 await login(db,S2);await assert.rejects(db.query("SELECT bzs_get_order('delivery')"),/ORDER_NOT_FOUND/);
 await db.exec('RESET ROLE');
 // Two stock events (reserve, handoff) and two seller events (accept, pack).
 assert.equal(Number(await value(db,'SELECT count(*) AS value FROM bzs_private.commerce_outbox')),4);
});

test('cancel intent holds stock until partner confirms; rejection clears intent, immutable order remains',async t=>{
 const db=await fixture();t.after(()=>db.close());
 await db.exec("UPDATE bzs_private.commerce_products SET status='VISIBLE',external_id='ext' WHERE seller_id='s1'");
 await login(db,P1);await reserve(db,'reserve',{order_id:'cancel',lines:[{catalog_id:'pot',quantity:3,unit_price_paise:15025}]});
 await login(db,S1);
 const intent=await sellerAction(db,'cancel1','cancel',{expected_revision:1,action:'request_cancel',reason:'No pickup'});
 assert.equal(intent.cancel_requested,true);
 assert.equal((await value(db,"SELECT bzs_get_product('pot') AS value")).reserved,3);
 await assert.rejects(sellerAction(db,'accept','cancel',{expected_revision:2,action:'accept'}),/CANCELLATION_PENDING/);
 await login(db,P1);
 const declined=await partnerEvent(db,'decline','cancel',{expected_revision:2,event:'cancel_rejected',reason:'Partner declined'});
 assert.equal(declined.cancel_requested,false);assert.equal(declined.state,'RESERVED');
 await login(db,S1);await sellerAction(db,'cancel2','cancel',{expected_revision:3,action:'request_cancel',reason:'Retry'});
 await login(db,P1);
 const body={expected_revision:4,event:'cancel',reason:'Confirmed'};
 const done=await partnerEvent(db,'confirmed','cancel',body);
 assert.equal(done.state,'CANCELLED');assert.equal(done.merchandise_total_paise,45075);
 assert.equal(done.lines[0].quantity,3);
 assert.deepEqual(await partnerEvent(db,'confirmed','cancel',body),done);
 await login(db,S1);
 const p=await value(db,"SELECT bzs_get_product('pot') AS value");
 assert.equal(p.on_hand,5);assert.equal(p.reserved,0);
});

async function sellerCase(db,key,order,id,action,body) {
 return value(db,'SELECT bzs_seller_case_command($1,$2,$3,$4,$5::jsonb) AS value',[order,id,key,action,JSON.stringify(body)]);
}
async function partnerCase(db,key,order,id,action,body,seller='s1') {
 return value(db,'SELECT bzs_partner_case_command($1,$2,$3,$4,$5,$6::jsonb) AS value',[seller,order,id,key,action,JSON.stringify(body)]);
}
test('partial cancellation + delivery + inspected return: original order invariant and actor checks',async t=>{
 const db=await fixture();t.after(()=>db.close());await db.exec("UPDATE bzs_private.commerce_products SET status='VISIBLE',external_id='ext' WHERE seller_id='s1'");
 const order='partial';await login(db,P1);await reserve(db,'reserve',{order_id:order,lines:[{catalog_id:'pot',quantity:3,unit_price_paise:15025}]});
 await login(db,S1);
 const cancel=await sellerCase(db,'c-request',order,'c1','cancel_request',{expected_order_revision:1,reason:'One unavailable',lines:[{catalog_id:'pot',quantity:1}]});
 assert.equal(cancel.state,'REQUESTED');assert.equal(cancel.initiator,'seller');
 assert.equal((await value(db,"SELECT bzs_get_product('pot') AS value")).reserved,3);
 await assert.rejects(sellerCase(db,'fake',order,'c1','cancel_resolve',{expected_revision:1,confirmed:true,reason:'fake'}),/NOT_FOUND_OR_NOT_AUTHORIZED/);
 await assert.rejects(sellerCase(db,'too-many',order,'c2','cancel_request',{expected_order_revision:2,reason:'Too many',lines:[{catalog_id:'pot',quantity:3}]}),/CANCEL_QUANTITY_EXCEEDED/);
 await assert.rejects(sellerAction(db,'accept-early',order,{expected_revision:2,action:'accept'}),/CANCELLATION_PENDING/);
 await login(db,P2);await assert.rejects(partnerCase(db,'foreign',order,'c1','cancel_resolve',{expected_revision:1,confirmed:true,reason:'fake'}),/NOT_FOUND_OR_NOT_AUTHORIZED/);
 await login(db,P1);
 const resolved=await partnerCase(db,'confirm',order,'c1','cancel_resolve',{expected_revision:1,confirmed:true,reason:'Confirmed'});
 assert.equal(resolved.state,'CONFIRMED');
 assert.deepEqual(await partnerCase(db,'confirm',order,'c1','cancel_resolve',{expected_revision:1,confirmed:true,reason:'Confirmed'}),resolved);
 await login(db,S1);
 const afterCancel=await value(db,"SELECT bzs_get_order('partial') AS value");
 assert.equal(afterCancel.cancellation_summary.active_units,2);
 assert.equal(afterCancel.cancellation_summary.cancelled_units,1);assert.equal(afterCancel.merchandise_total_paise,45075);
 assert.equal((await value(db,"SELECT bzs_get_product('pot') AS value")).reserved,2);
 await sellerAction(db,'accept',order,{expected_revision:3,action:'accept'});
 await sellerAction(db,'pack',order,{expected_revision:4,action:'pack'});
 await login(db,P1);await partnerEvent(db,'handoff',order,{expected_revision:5,event:'handoff'});
 await partnerEvent(db,'deliver',order,{expected_revision:6,event:'deliver'});
 await assert.rejects(partnerCase(db,'return-too-large',order,'r2','return_request',{expected_order_revision:7,reason:'Too many',lines:[{catalog_id:'pot',quantity:3}]}),/RETURN_QUANTITY_EXCEEDED/);
 const ret=await partnerCase(db,'return-request',order,'r1','return_request',{expected_order_revision:7,reason:'Buyer requested',lines:[{catalog_id:'pot',quantity:1}]});
 assert.equal(ret.state,'REQUESTED');
 await assert.rejects(partnerCase(db,'too-early',order,'r1','return_event',{expected_revision:1,event:'complete'}),/INVALID_ITEM_RETURN_TRANSITION/);
 await partnerCase(db,'received',order,'r1','return_event',{expected_revision:1,event:'received'});
 await login(db,S1);
 await assert.rejects(sellerCase(db,'null-action',order,'r1',null,{expected_revision:2,event:'complete'}),/NOT_FOUND_OR_NOT_AUTHORIZED/);
 await assert.rejects(sellerCase(db,'wrong','partial','r1','return_inspect',{expected_revision:2,lines:[{catalog_id:'pot',sellable_quantity:2}]}),/INSPECTION_QUANTITY_EXCEEDED/);
 await sellerCase(db,'inspect',order,'r1','return_inspect',{expected_revision:2,lines:[{catalog_id:'pot',sellable_quantity:1}]});
 const before=(await value(db,"SELECT bzs_get_product('pot') AS value"));
 assert.equal(before.on_hand,3);assert.equal(before.reserved,0);
 await login(db,P1);
 const completed=await partnerCase(db,'complete','partial','r1','return_event',{expected_revision:3,event:'complete'});
 assert.equal(completed.state,'COMPLETED');
 assert.deepEqual(await partnerCase(db,'complete','partial','r1','return_event',{expected_revision:3,event:'complete'}),completed);
 await login(db,S1);
 const final=await value(db,"SELECT bzs_get_order('partial') AS value");
 assert.equal(final.state,'DELIVERED');assert.equal(final.merchandise_total_paise,45075);
 assert.deepEqual(final.return_summary,{case_count:1,returned_units:1,restocked_units:1,pending_units:0,ordered_units:3,eligible_units:2});
 assert.equal((await value(db,"SELECT bzs_get_product('pot') AS value")).on_hand,4);
 assert.equal((await value(db,"SELECT bzs_seller_cases('partial','return') AS value")).length,1);
 await login(db,S2);await assert.rejects(db.query("SELECT bzs_seller_cases('partial','return')"),/ORDER_NOT_FOUND/);
});

test('rejected item cancellation retains reservations; full confirmation closes order and refunds are not invented',async t=>{
 const db=await fixture();t.after(()=>db.close());await db.exec("UPDATE bzs_private.commerce_products SET status='VISIBLE',external_id='ext' WHERE seller_id='s1'");
 await login(db,P1);await reserve(db,'reserve',{order_id:'all-cancel',lines:[{catalog_id:'pot',quantity:2,unit_price_paise:15025}]});
 await login(db,S1);
 await sellerCase(db,'request1','all-cancel','c1','cancel_request',{expected_order_revision:1,reason:'all',lines:[{catalog_id:'pot',quantity:2}]});
 await login(db,P1);
 await partnerCase(db,'reject','all-cancel','c1','cancel_resolve',{expected_revision:1,confirmed:false,reason:'Declined'});
 await login(db,S1);
 assert.equal((await value(db,"SELECT bzs_get_product('pot') AS value")).reserved,2);
 await sellerCase(db,'request2','all-cancel','c2','cancel_request',{expected_order_revision:3,reason:'all again',lines:[{catalog_id:'pot',quantity:2}]});
 await login(db,P1);
 await partnerCase(db,'confirm2','all-cancel','c2','cancel_resolve',{expected_revision:1,confirmed:true,reason:'Confirmed'});
 await login(db,S1);
 const order=await value(db,"SELECT bzs_get_order('all-cancel') AS value");
 assert.equal(order.state,'CANCELLED');assert.equal(order.merchandise_total_paise,30050);
 assert.equal(order.cancellation_summary.active_units,0);
 assert.equal(order.refund,undefined);
 const product=await value(db,"SELECT bzs_get_product('pot') AS value");assert.equal(product.reserved,0);assert.equal(product.on_hand,5);
});

test('damaged return never increases stock; rejected request permits later eligible claim',async t=>{
 const db=await fixture();t.after(()=>db.close());await db.exec("UPDATE bzs_private.commerce_products SET status='VISIBLE',external_id='ext' WHERE seller_id='s1'");
 await login(db,P1);await reserve(db,'reserve',{order_id:'damaged',lines:[{catalog_id:'pot',quantity:1,unit_price_paise:15025}]});
 await login(db,S1);await sellerAction(db,'accept','damaged',{expected_revision:1,action:'accept'});await sellerAction(db,'pack','damaged',{expected_revision:2,action:'pack'});
 await login(db,P1);await partnerEvent(db,'handoff','damaged',{expected_revision:3,event:'handoff'});await partnerEvent(db,'deliver','damaged',{expected_revision:4,event:'deliver'});
 const lines=[{catalog_id:'pot',quantity:1}];
 await partnerCase(db,'request','damaged','r1','return_request',{expected_order_revision:5,reason:'claim',lines});
 await partnerCase(db,'reject','damaged','r1','return_event',{expected_revision:1,event:'reject',reason:'not authorized'});
 await partnerCase(db,'request2','damaged','r2','return_request',{expected_order_revision:7,reason:'new eligible claim',lines});
 await partnerCase(db,'received','damaged','r2','return_event',{expected_revision:1,event:'received'});
 await assert.rejects(partnerCase(db,'late-reject','damaged','r2','return_event',{expected_revision:2,event:'reject',reason:'late'}),/INVALID_ITEM_RETURN_TRANSITION/);
 await login(db,S1);await sellerCase(db,'inspect','damaged','r2','return_inspect',{expected_revision:2,lines:[{catalog_id:'pot',sellable_quantity:0}]});
 await login(db,P1);await partnerCase(db,'complete','damaged','r2','return_event',{expected_revision:3,event:'complete'});
 await login(db,S1);
 assert.equal((await value(db,"SELECT bzs_get_product('pot') AS value")).on_hand,4);
 const order=await value(db,"SELECT bzs_get_order('damaged') AS value");
 assert.equal(order.return_summary.returned_units,1);assert.equal(order.return_summary.restocked_units,0);
});

async function visibility(db,key,body) {return value(db,"SELECT bzs_visibility_request('pot',$1,$2::jsonb) AS value",[key,JSON.stringify(body)]);}
async function visibilityResult(db,key,body,seller='s1') {return value(db,"SELECT bzs_visibility_result($1,'pot',$2,$3::jsonb) AS value",[seller,key,JSON.stringify(body)]);}
test('publication intent needs exact prepared bytes; ACCEPTED is not VISIBLE; unlisting revokes partner product read',async t=>{
 const db=await fixture();t.after(()=>db.close());await login(db,S1);
 await assert.rejects(visibility(db,'missing',{expected_revision:1,visible:true}),/PREPARED_MEDIA_REQUIRED/);
 await login(db,P1);await assert.rejects(db.query("SELECT bzs_partner_product('s1','pot')"),/PRODUCT_NOT_AUTHORIZED/);
 await db.exec('RESET ROLE');
 const bytes=Uint8Array.from(Buffer.from('iVBORw0KGgoAAAANSUhEUgAAACgAAAAoCAIAAAADnC86AAAAL0lEQVR4nO3NAQ0AAAQAMMTRW08xbPYXeE53XKiTVSwWi8VisVgsFovFYrFY/DReapQBSSK965AAAAAASUVORK5CYII=','base64'));
 // Operator-seeded actual synthetic PNG, not a live private AI receipt import.
 await db.query("INSERT INTO bzs_private.commerce_assets(seller_id,catalog_id,asset_id,sha256,mime_type,width,height,data,receipt_hash) VALUES ('s1','pot','asset1',encode(sha256($1::bytea),'hex'),'image/png',40,40,$1::bytea,'hash1')",[bytes]);
 await login(db,S1);
 await assert.rejects(visibility(db,'missing-ref',{expected_revision:1,visible:true}),/PREPARED_MEDIA_REQUIRED/);
 await db.exec('RESET ROLE');
 await db.exec(`UPDATE bzs_private.commerce_products SET receipt_json=(receipt_json::jsonb||'{"studio_image_url":"/private/fixture/prepared.png"}'::jsonb)::text WHERE seller_id='s1'`);
 await db.query("UPDATE bzs_private.commerce_assets SET data=$1::bytea WHERE asset_id='asset1'",[new Uint8Array([1,2,3])]);
 await login(db,S1);
 await assert.rejects(visibility(db,'tampered',{expected_revision:1,visible:true}),/PREPARED_MEDIA_REQUIRED/);
 await db.exec('RESET ROLE');
 await db.query("UPDATE bzs_private.commerce_assets SET data=$1::bytea WHERE asset_id='asset1'",[bytes]);
 await login(db,S1);
 const intent=await visibility(db,'publish',{expected_revision:1,visible:true});
 assert.equal(intent.product.status,'SUBMISSION_PENDING');assert.deepEqual(await visibility(db,'publish',{expected_revision:1,visible:true}),intent);
 await login(db,P1);
 const page=await value(db,"SELECT bzs_partner_events('s1') AS value");assert.equal(page.items.length,1);
 assert.equal(page.items[0].event_id,intent.event_id);assert.equal(page.items[0].payload.receipt_hash,undefined);
 assert.equal(page.items[0].event_seq,undefined);
 const publicRecord=await value(db,"SELECT bzs_partner_product('s1','pot') AS value");
 assert.equal(publicRecord.source_session_id,undefined);assert.equal(publicRecord.receipt_hash,undefined);
 await assert.rejects(db.query("SELECT bzs_ack_event('s1',$1,'ack')",[intent.event_id]),/VISIBILITY_RESULT_REQUIRED/);
 await login(db,P2);await assert.rejects(visibilityResult(db,'foreign',{event_id:intent.event_id,visible:true,outcome:'VISIBLE',external_id:'ext'}),/NOT_FOUND_OR_NOT_AUTHORIZED/);
 await login(db,P1);
 const accepted=await visibilityResult(db,'accepted',{event_id:intent.event_id,visible:true,outcome:'ACCEPTED',external_id:'ext'});
 assert.equal(accepted.status,'SUBMISSION_ACCEPTED');
 await assert.rejects(reserve(db,'early',{order_id:'early',lines:[{catalog_id:'pot',quantity:1,unit_price_paise:15025}]}),/PRODUCT_NOT_VISIBLE/);
 assert.equal((await value(db,"SELECT bzs_partner_events('s1') AS value")).items.length,1);
 const approved=await visibilityResult(db,'visible',{event_id:intent.event_id,visible:true,outcome:'VISIBLE',external_id:'ext'});
 assert.equal(approved.status,'VISIBLE');assert.equal((await value(db,"SELECT bzs_partner_events('s1') AS value")).items.length,0);
 await login(db,S1);
 const unlist=await visibility(db,'unlist',{expected_revision:approved.revision,visible:false});
 assert.equal(unlist.product.status,'UNLIST_PENDING');
 await login(db,P1);
 await visibilityResult(db,'unlisted',{event_id:unlist.event_id,visible:false,outcome:'UNLISTED'});
 await assert.rejects(db.query("SELECT bzs_partner_product('s1','pot')"),/PRODUCT_NOT_AUTHORIZED/);
 assert.equal((await value(db,"SELECT bzs_partner_records('s1','catalogue') AS value")).records.length,0);
});

test('outbox cursor survives ack and is bound to seller; bounded pages and exact event replay',async t=>{
 const db=await fixture();t.after(()=>db.close());await db.exec("UPDATE bzs_private.commerce_products SET status='VISIBLE',external_id='ext' WHERE seller_id='s1'");
 await login(db,S1);
 await command(db,'s1','stock',{expected_revision:1,on_hand:6});
 await command(db,'s2','stock',{expected_revision:2,on_hand:7});
 await command(db,'s3','stock',{expected_revision:3,on_hand:8});
 await login(db,P1);
 const p1=await value(db,"SELECT bzs_partner_events('s1',null,2) AS value");
 assert.equal(p1.items.length,2);assert.equal(p1.next_cursor,p1.items[1].event_id);
 const ack=await value(db,"SELECT bzs_ack_event('s1',$1,'ack') AS value",[p1.next_cursor]);
 assert.deepEqual(await value(db,"SELECT bzs_ack_event('s1',$1,'ack') AS value",[p1.next_cursor]),ack);
 const p2=await value(db,"SELECT bzs_partner_events('s1',$1,2) AS value",[p1.next_cursor]);
 assert.equal(p2.items.length,1);assert.equal(p2.items[0].payload.available,8);assert.equal(p2.next_cursor,null);
 await assert.rejects(db.query("SELECT bzs_partner_events('s1','random',2)"),/EVENT_CURSOR_NOT_FOUND/);
 await login(db,P2);await assert.rejects(db.query("SELECT bzs_partner_events('s1',null,2)"),/NOT_FOUND_OR_NOT_AUTHORIZED/);
});

async function statement(db,key,order,body,seller='s1'){
 return value(db,'SELECT bzs_report_statement($1,$2,$3,$4::jsonb) AS value',[seller,order,key,JSON.stringify(body)]);
}
test('exact append-only statements: mismatch visibility, corrected revision, no bank payout assertion',async t=>{
 const db=await fixture();t.after(()=>db.close());await db.exec("UPDATE bzs_private.commerce_products SET status='VISIBLE',external_id='ext' WHERE seller_id='s1'");
 await login(db,P1);await reserve(db,'reserve',{order_id:'earn',lines:[{catalog_id:'pot',quantity:2,unit_price_paise:15025}]});
 const lines=[{reference:'merch',kind:'MERCHANDISE',amount_paise:30050},{reference:'fee',kind:'FEE',amount_paise:-500}];
 const body={statement_ref:'stmt1',expected_statement_revision:0,lines,reported_payout_paise:29000,payout_ref:'synthetic-payout-ref'};
 await assert.rejects(statement(db,'premature','earn',body),/ORDER_NOT_READY_FOR_STATEMENT/);
 await login(db,S1);await sellerAction(db,'accept','earn',{expected_revision:1,action:'accept'});await sellerAction(db,'pack','earn',{expected_revision:2,action:'pack'});
 await assert.rejects(statement(db,'self-report','earn',body),/PARTNER_AUTH_REQUIRED/);
 await login(db,P1);await partnerEvent(db,'hand','earn',{expected_revision:3,event:'handoff'});await partnerEvent(db,'deliver','earn',{expected_revision:4,event:'deliver'});
 await assert.rejects(statement(db,'wrong-gross','earn',{...body,lines:[{...lines[0],amount_paise:1}]}),/STATEMENT_MERCHANDISE_MISMATCH/);
 await assert.rejects(statement(db,'missing-ref','earn',{...body,payout_ref:null}),/PAYOUT_REFERENCE_REQUIRED/);
 const first=await statement(db,'report1','earn',body);
 assert.equal(first.status,'PARTNER_REPORTED_MISMATCH');assert.equal(first.expected_net_paise,29550);assert.equal(first.variance_paise,-550);assert.equal(first.currency,'INR');
 assert.deepEqual(await statement(db,'report1','earn',{...body,lines:[...lines].reverse()}),first);
 await assert.rejects(statement(db,'stale','earn',{...body,statement_ref:'stmt2'}),/STALE_STATEMENT_REVISION/);
 const correction={...body,statement_ref:'stmt2',expected_statement_revision:1,reported_payout_paise:29550,payout_ref:'corrected-report'};
 const corrected=await statement(db,'report2','earn',correction);
 assert.equal(corrected.status,'PARTNER_REPORTED_MATCH');assert.equal(corrected.variance_paise,0);
 assert.equal(corrected.statement_revision,2);assert.equal(corrected.bank_verified,undefined);
 await login(db,S1);
 assert.deepEqual(await value(db,'SELECT bzs_earnings() AS value'),[corrected]);
 assert.deepEqual(await value(db,"SELECT bzs_seller_statements('earn') AS value"),[first,corrected]);
 await login(db,P1);assert.deepEqual(await value(db,"SELECT bzs_partner_statements('s1','earn') AS value"),[first,corrected]);
 await partnerCase(db,'return','earn','r1','return_request',{expected_order_revision:5,reason:'return',lines:[{catalog_id:'pot',quantity:1}]});
 await login(db,S1);
 const updated=await value(db,'SELECT bzs_earnings() AS value');
 assert.equal(updated[0].order_changed_since_report,true);assert.equal(updated[0].expected_net_paise,29550);
 await login(db,S2);assert.deepEqual(await value(db,'SELECT bzs_earnings() AS value'),[]);
});

async function supportOpen(db,key,body){return value(db,'SELECT bzs_support_open($1,$2::jsonb) AS value',[key,JSON.stringify(body)]);}
async function supportSeller(db,id,key,body){return value(db,'SELECT bzs_support_action($1,$2,$3::jsonb) AS value',[id,key,JSON.stringify(body)]);}
async function supportPartner(db,id,key,body,seller='s1'){return value(db,'SELECT bzs_partner_support_action($1,$2,$3,$4::jsonb) AS value',[seller,id,key,JSON.stringify(body)]);}
test('support intent ID, exact replay, independent ticket and seller-only closure; stock untouched',async t=>{
 const db=await fixture();t.after(()=>db.close());await login(db,S1);
 const original={category:'listing',summary:'Need help with my pot',catalog_id:'pot'};
 const first=await supportOpen(db,'ticket1',original);assert.equal(first.state,'OPEN');
 assert.deepEqual(await supportOpen(db,'ticket1',original),first);
 const second=await supportOpen(db,'ticket2',original);assert.notEqual(first.case_id,second.case_id);
 await assert.rejects(supportOpen(db,'ticket1',{...original,summary:'Changed'}),/IDEMPOTENCY_CONFLICT/);
 await assert.rejects(supportSeller(db,first.case_id,'early',{expected_revision:1,action:'accept_resolution'}),/INVALID_SUPPORT_TRANSITION/);
 await login(db,P2);await assert.rejects(supportPartner(db,first.case_id,'foreign',{expected_revision:1,action:'acknowledge'}),/NOT_FOUND_OR_NOT_AUTHORIZED/);
 await login(db,P1);
 await supportPartner(db,first.case_id,'ack',{expected_revision:1,action:'acknowledge'});
 await supportPartner(db,first.case_id,'link',{expected_revision:2,action:'link_partner_reference',reference:'fixture-igm-ref'});
 const proposed=await supportPartner(db,first.case_id,'propose',{expected_revision:3,action:'propose_resolution',note:'Proposed fix'});
 assert.equal(proposed.state,'PROPOSED');assert.equal(proposed.partner_reported_reference,'fixture-igm-ref');
 await assert.rejects(supportPartner(db,first.case_id,'bad-close',{expected_revision:4,action:'accept_resolution'}),/INVALID_SUPPORT_TRANSITION/);
 await login(db,S1);
 const closed=await supportSeller(db,first.case_id,'close',{expected_revision:4,action:'accept_resolution'});
 assert.equal(closed.state,'CLOSED');assert.equal(closed.actions.length,5);
 assert.deepEqual(await supportSeller(db,first.case_id,'close',{expected_revision:4,action:'accept_resolution'}),closed);
 await assert.rejects(supportSeller(db,first.case_id,'closed',{expected_revision:5,action:'request_escalation',note:'late'}),/SUPPORT_CASE_CLOSED/);
 assert.equal((await value(db,'SELECT bzs_support_list() AS value')).length,2);
 const product=await value(db,"SELECT bzs_get_product('pot') AS value");assert.equal(product.on_hand,5);assert.equal(product.reserved,0);
 await login(db,S2);await assert.rejects(db.query('SELECT bzs_support_get($1)',[first.case_id]),/SUPPORT_CASE_NOT_FOUND/);
});

test('reconciliation exposes stale/mismatched state without releasing stock; tenant scope',async t=>{
 const db=await fixture();t.after(()=>db.close());await db.exec("UPDATE bzs_private.commerce_products SET status='VISIBLE',external_id='ext' WHERE seller_id='s1'");
 await login(db,P1);await reserve(db,'reserve',{order_id:'reconcile',lines:[{catalog_id:'pot',quantity:2,unit_price_paise:15025}]});
 await login(db,S1);assert.equal((await value(db,'SELECT bzs_operations() AS value')).requires_attention,false);
 await db.exec('RESET ROLE');
 await db.exec("UPDATE bzs_private.commerce_products SET reserved=1 WHERE seller_id='s1'; UPDATE bzs_private.commerce_orders SET created_at='2020-01-01T00:00:00+00:00' WHERE seller_id='s1'; UPDATE bzs_private.commerce_outbox SET created_at='2020-01-01T00:00:00+00:00' WHERE seller_id='s1'");
 await login(db,S1);
 const report=await value(db,'SELECT bzs_operations(24) AS value');
 assert.equal(report.reservation_mismatch_count,1);assert.deepEqual(report.reservation_mismatches,[{catalog_id:'pot',on_hand:5,reserved:1,expected_reserved:2}]);assert.equal(report.aged_open_order_count,1);assert.equal(report.aged_pending_event_count,1);assert.equal(report.requires_attention,true);
 assert.equal((await value(db,"SELECT bzs_get_product('pot') AS value")).reserved,1);
 await login(db,P1);assert.equal((await value(db,"SELECT bzs_partner_operations('s1') AS value")).reservation_mismatch_count,1);
 await login(db,S2);assert.equal((await value(db,'SELECT bzs_operations() AS value')).requires_attention,false);
});

const AI_SESSION='aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
async function importReceipt(db,key,body,user=S1,rev=4,session=AI_SESSION){
 return value(db,'SELECT bzs_trusted_receipt_import($1::uuid,$2,$3,$4,$5) AS value',[user,session,rev,key,JSON.stringify(body)]);
}
const sourceReceipt={
 catalog_id:'new-pot',seller_id:'s1',source_session_id:AI_SESSION,session_revision:4,draft_version:3,status:'LOCAL_LISTING_SAVED',
 external_marketplace_status:'NOT_SUBMITTED',product_name:'Clay pot',description_en:'Handmade clay pot',category:'Pottery',domain_code:'ONDC:RET16',
 final_price_inr:100.50,stock_count:3,studio_image_url:'/private/source.png',studio_sha256:'a'.repeat(64),materials:['Clay'],private_story:'do not persist arbitrary provider payload'
};
test('trusted receipt import uses Auth actor, exact response hash and safe projection; phone cannot invoke privileged RPC',async t=>{
 const db=await fixture();t.after(()=>db.close());await login(db,S1);
 await assert.rejects(importReceipt(db,'import',sourceReceipt),/permission denied/);
 await db.exec('RESET ROLE; SET ROLE service_role');
 await assert.rejects(importReceipt(db,'wrong-owner',sourceReceipt,S2),/RECEIPT_NOT_AUTHORIZED/);
 await assert.rejects(importReceipt(db,'wrong-revision',sourceReceipt,S1,5),/RECEIPT_REVISION_MISMATCH/);
 await assert.rejects(importReceipt(db,'wrong-scope',{...sourceReceipt,source_session_id:'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb'}),/RECEIPT_NOT_AUTHORIZED/);
 await assert.rejects(importReceipt(db,'bad-price',{...sourceReceipt,final_price_inr:100.501}),/INVALID_APPROVED_RECEIPT/);
 await assert.rejects(importReceipt(db,'bad-stock',{...sourceReceipt,stock_count:0}),/INVALID_APPROVED_RECEIPT/);
 await assert.rejects(importReceipt(db,'bad-proof',{...sourceReceipt,studio_sha256:null}),/INVALID_APPROVED_RECEIPT/);
 const imported=await importReceipt(db,'import',sourceReceipt);
 assert.equal(imported.unit_price_paise,10050);assert.equal(imported.on_hand,3);assert.equal(imported.status,'LOCAL_APPROVED');assert.equal(imported.receipt_hash_version,'raw-json-sha256-v1');
 assert.equal(imported.private_story,undefined);
 assert.deepEqual(await importReceipt(db,'import',sourceReceipt),imported);
 await assert.rejects(importReceipt(db,'import',{...sourceReceipt,description_en:'changed'}),/IDEMPOTENCY_CONFLICT/);
 await login(db,S1);
 const changed=await command(db,'stock-after-import','stock',{expected_revision:1,on_hand:2},'new-pot');
 assert.equal(changed.on_hand,2);
 await db.exec('RESET ROLE; SET ROLE service_role');
 const same=await importReceipt(db,'import-new-intent',sourceReceipt);
 assert.equal(same.on_hand,2);assert.equal(same.receipt_hash,imported.receipt_hash);
 await assert.rejects(importReceipt(db,'changed-receipt',{...sourceReceipt,description_en:'changed'}),/RECEIPT_ALREADY_IMPORTED_EDIT_REQUIRED/);
 await db.exec('RESET ROLE');
 const saved=await value(db,"SELECT receipt_json::jsonb AS value FROM bzs_private.commerce_products WHERE catalog_id='new-pot'");
 assert.equal(saved.private_story,undefined);
 assert.equal(saved.studio_sha256,'a'.repeat(64));
 const auditSql=await readFile(new URL('../ops/recovery_audit.sql',import.meta.url),'utf8');
 const audit=(await db.query(auditSql)).rows[0];
 // Raw upstream receipt includes private_story; redacted projection must
 // not be hashed as if it were the exact original response.
 assert.equal(audit.raw_receipt_binding_mismatches,0);
 assert.equal(audit.metadata_integrity_pass,true);
});

test('trusted admission is durable, per-seller and global quota, minimal audit; direct phone denied',async t=>{
 const db=await fixture();t.after(()=>db.close());
 const details={notice_version:'artisan-intake-v2-storage',language:'mr',photo_count:2,includes_story:true,includes_voice:false};
 const admit=(user,kind='create',body=details)=>value(db,'SELECT bzs_trusted_intake_admit($1::uuid,$2,$3,$4::jsonb) AS value',[user,AI_SESSION,kind,JSON.stringify(body)]);
 await login(db,S1);await assert.rejects(admit(S1),/permission denied/);
 await db.exec('RESET ROLE');
 await db.exec('UPDATE bzs_private.ai_admission_config SET seller_limit=2,global_limit=3');
 await db.exec('SET ROLE service_role');
 await assert.rejects(admit(UNKNOWN),/SELLER_AUTH_REQUIRED/);
 await assert.rejects(admit(S1,'create',{...details,notice_version:'unknown'}),/INTAKE_NOTICE_REQUIRED/);
 const a=await admit(S1),b=await admit(S1,'retry',{});assert.equal(a.seller_id,'s1');assert.notEqual(a.attempt_id,b.attempt_id);
 await assert.rejects(admit(S1),/AI_ADMISSION_LIMIT/);
 await admit(S2);await assert.rejects(admit(S2),/AI_ADMISSION_LIMIT/);
 await db.exec('RESET ROLE');
 assert.equal(Number(await value(db,'SELECT count(*) AS value FROM bzs_private.intake_authorizations')),2);
 assert.equal(Number(await value(db,'SELECT count(*) AS value FROM bzs_private.ai_admission_attempts')),3);
 const audit=await value(db,"SELECT to_jsonb(a) AS value FROM bzs_private.intake_authorizations a WHERE seller_id='s1'");
 assert.equal(audit.language,'mr');assert.equal(audit.includes_story,true);assert.equal(audit.story_text,undefined);
 await db.exec("UPDATE bzs_private.ai_admission_attempts SET created_epoch=0; SET ROLE service_role");
 await admit(S1);
});

test('private media journal: no client storage access, no premature publication, exact storage binding and partner revocation',async t=>{
 const db=await fixture();t.after(()=>db.close());
 const plan=(key='media',user=S1,exp=1)=>value(db,'SELECT bzs_trusted_media_plan($1::uuid,$2,$3,$4) AS value',[user,'new-pot',exp,key]);
 const finish=(p,key='media',user=S1,sha='a'.repeat(64),validation='decoded-no-private-metadata-v1')=>value(db,'SELECT bzs_trusted_media_finalize($1::uuid,$2,$3,$4,$5::uuid,$6,$7,$8,$9,$10) AS value',[user,'new-pot',1,key,p.journal_id,sha,'image/png',40,32,validation]);
 await db.exec('SET ROLE service_role');await importReceipt(db,'import',sourceReceipt);
 await login(db,S1);
 await assert.rejects(plan(),/permission denied/);
 await assert.rejects(db.query("INSERT INTO storage.objects(bucket_id,name) VALUES('bzs-prepared','attack')"),/row-level security/);
 assert.equal(Number(await value(db,"SELECT count(*) AS value FROM storage.buckets WHERE id='bzs-prepared'")),0);
 await assert.rejects(value(db,"SELECT bzs_visibility_request('new-pot','too-soon','{\"expected_revision\":1,\"visible\":true}'::jsonb) AS value"),/PREPARED_MEDIA_REQUIRED/);
 await db.exec('RESET ROLE; SET ROLE service_role');
 const p=await plan();assert.equal(p.replay,false);
 assert.deepEqual(await plan(),p);
 assert.match(p.object_key,/^s1\/[0-9a-f-]{36}\/[0-9a-f]{64}\/a{64}$/);
 await assert.rejects(finish(p,'media',S1,'b'.repeat(64)),/MEDIA_RECEIPT_MISMATCH/);
 await assert.rejects(finish(p,'media',S1,'a'.repeat(64),'unverified'),/INVALID_PREPARED_IMAGE/);
 await assert.rejects(finish(p),/PREPARED_STORAGE_UNAVAILABLE/);
 await assert.rejects(finish(p,'media',S2),/PRODUCT_NOT_FOUND/);
 // Simulated provider metadata write. Production bytes are uploaded/verified
 // by the Edge, never by this SQL test or directly by a phone.
 await db.exec('RESET ROLE');await db.query("INSERT INTO storage.objects(bucket_id,name) VALUES('bzs-prepared',$1)",[p.object_key]);
 await login(db,S1);
 assert.equal(Number(await value(db,"SELECT count(*) AS value FROM storage.objects WHERE bucket_id='bzs-prepared'")),0);
 await db.exec('RESET ROLE; SET ROLE service_role');
 const done=await finish(p);assert.equal(done.revision,2);assert.equal(done.prepared_asset.sha256,'a'.repeat(64));assert.equal(done.prepared_asset.storage_key,undefined);
 assert.deepEqual(await finish(p),done);
 assert.deepEqual(await plan(),{replay:true,product:done});
 await assert.rejects(value(db,"SELECT bzs_trusted_partner_asset($1::uuid,'s1',$2) AS value",[P1,done.prepared_asset.asset_id]),/ASSET_NOT_AUTHORIZED/);
 await login(db,S1);
 const intent=await value(db,"SELECT bzs_visibility_request('new-pot','publish','{\"expected_revision\":2,\"visible\":true}'::jsonb) AS value");
 assert.equal(intent.product.status,'SUBMISSION_PENDING');
 await db.exec('RESET ROLE; SET ROLE service_role');
 const asset=await value(db,"SELECT bzs_trusted_partner_asset($1::uuid,'s1',$2) AS value",[P1,done.prepared_asset.asset_id]);
 assert.equal(asset.object_key,p.object_key);
 await assert.rejects(value(db,"SELECT bzs_trusted_partner_asset($1::uuid,'s1',$2) AS value",[P2,done.prepared_asset.asset_id]),/NOT_FOUND_OR_NOT_AUTHORIZED/);
 await db.exec('RESET ROLE');
 assert.equal(Number(await value(db,"SELECT count(*) AS value FROM bzs_private.media_journal WHERE phase='COMMITTED'")),1);
 // Missing storage invalidates partner retrieval; no fake data returned.
 await db.query("DELETE FROM storage.objects WHERE name=$1",[p.object_key]);await db.exec('SET ROLE service_role');
 await assert.rejects(value(db,"SELECT bzs_trusted_partner_asset($1::uuid,'s1',$2) AS value",[P1,done.prepared_asset.asset_id]),/PREPARED_STORAGE_UNAVAILABLE/);
});

test('private raw archive is consent-bound and immutable across retries; only completed storage plan can finalize',async t=>{
 const db=await fixture();t.after(()=>db.close());await db.exec('SET ROLE service_role');
 const details={notice_version:'artisan-intake-v2-storage',language:'mr',photo_count:1,includes_story:true,includes_voice:true};
 const a=await value(db,'SELECT bzs_trusted_intake_admit($1::uuid,$2,$3,$4::jsonb) AS value',[S1,AI_SESSION,'create',JSON.stringify(details)]);
 const files=[{slot:0,kind:'photos',sha256:'a'.repeat(64),bytes:10,suffix:'.jpg'},{slot:3,kind:'voice',sha256:'b'.repeat(64),bytes:9,suffix:'.wav'}];
 const plan=(story='A real craft story',attempt=a.attempt_id,user=S1)=>value(db,'SELECT bzs_trusted_raw_plan($1::uuid,$2,$3,$4,$5::jsonb) AS value',[user,AI_SESSION,attempt,story,JSON.stringify(files)]);
 await assert.rejects(plan('story','unverified'),/INTAKE_NOTICE_REQUIRED/);
 const raw=await plan();assert.deepEqual(await plan(),raw);
 await assert.rejects(plan('changed story'),/INTAKE_SESSION_CONFLICT/);
 await assert.rejects(value(db,'SELECT bzs_trusted_raw_finalize($1::uuid,$2,$3) AS value',[S1,AI_SESSION,a.attempt_id]),/RAW_STORAGE_UNAVAILABLE/);
 await db.exec('RESET ROLE');
 for(const file of raw.files)await db.query("INSERT INTO storage.objects(bucket_id,name) VALUES('bzs-raw',$1)",[file.object_key]);
 await login(db,S1);
 assert.equal(Number(await value(db,"SELECT count(*) AS value FROM storage.objects WHERE bucket_id='bzs-raw'")),0);
 await assert.rejects(plan(),/permission denied/);
 await db.exec('RESET ROLE; SET ROLE service_role');
 const saved=await value(db,'SELECT bzs_trusted_raw_finalize($1::uuid,$2,$3) AS value',[S1,AI_SESSION,a.attempt_id]);
 assert.equal(saved.phase,'ARCHIVED');assert.deepEqual(await value(db,'SELECT bzs_trusted_raw_finalize($1::uuid,$2,$3) AS value',[S1,AI_SESSION,a.attempt_id]),saved);
 await assert.rejects(value(db,'SELECT bzs_trusted_raw_finalize($1::uuid,$2,$3) AS value',[S2,AI_SESSION,a.attempt_id]),/AI_LISTING_NOT_AUTHORIZED/);
});

const SIM_S='66333333-3333-4333-8333-333333333333';
const SIM_S2='77333333-3333-4333-8333-333333333333';
const SIM_P='88333333-3333-4333-8333-333333333333';
const SIM='sim-clay';
async function simFixture() {
 const db=await fixture();
 await db.exec(`INSERT INTO auth.users VALUES ('${SIM_S}'),('${SIM_S2}'),('${SIM_P}');
 INSERT INTO bzs_private.commerce_enrollments VALUES ('sim-clay','sim-market'),('sim-textile','sim-market');
 INSERT INTO bzs_private.seller_principals(user_id,seller_id) VALUES ('${SIM_S}','sim-clay'),('${SIM_S2}','sim-textile');
 INSERT INTO bzs_private.partner_principals(user_id,partner_id) VALUES ('${SIM_P}','sim-market');
 INSERT INTO bzs_private.simulator_fixtures VALUES ('sim-clay','sim-market'),('sim-textile','sim-market');
 INSERT INTO bzs_private.commerce_products(seller_id,catalog_id,partner_id,receipt_json,receipt_hash,source_session_id,source_revision,draft_version,name,description,category,domain_code,unit_price_paise,on_hand,status,external_id)
 VALUES ('sim-clay','pot','sim-market','{"final_price_inr":150.25}','sim-hash','sim-session',3,4,'Fixture clay pot','Synthetic catalogue','Pottery','ONDC:RET16',15025,5,'VISIBLE','sim-ext'),
 ('sim-textile','scarf','sim-market','{"final_price_inr":99.01}','sim-hash-2','sim-session-2',3,4,'Fixture scarf','Synthetic catalogue','Textile','ONDC:RET12',9901,8,'VISIBLE','sim-ext-2');`);
 return db;
}
const sim=(db,action,{seller=SIM,target=null,caseId=null,key=null,body={}}={})=>value(db,
 'SELECT bzs_simulator_action($1,$2,$3,$4,$5,$6::jsonb) AS value',[seller,action,target,caseId,key,JSON.stringify(body)]);

test('simulator: default off; strict synthetic partner, actor and scope; no direct mutation/reset',async t=>{
 const db=await simFixture();t.after(()=>db.close());
 await login(db,SIM_P);
 await assert.rejects(db.query('SELECT bzs_simulator_scope()'),/SIMULATOR_DISABLED/);
 await assert.rejects(db.query("UPDATE bzs_private.simulator_settings SET enabled=TRUE"),/permission denied/);
 await db.exec('RESET ROLE');await db.exec('UPDATE bzs_private.simulator_settings SET enabled=TRUE');
 await login(db,P1);await assert.rejects(db.query('SELECT bzs_simulator_scope()'),/SIMULATOR_FIXTURE_REQUIRED/);
 await login(db,SIM_S);await assert.rejects(db.query('SELECT bzs_simulator_scope()'),/PARTNER_AUTH_REQUIRED/);
 await login(db,'','anon');await assert.rejects(db.query('SELECT bzs_simulator_scope()'),/permission denied/);
 await login(db,SIM_P);
 assert.deepEqual(await value(db,'SELECT bzs_simulator_scope() AS value'),{mode:'SYNTHETIC_ONLY',partner_id:'sim-market',sellers:['sim-clay','sim-textile']});
 await assert.rejects(sim(db,'catalogue',{seller:'s1'}),/SIMULATOR_FIXTURE_REQUIRED/);
 await assert.rejects(sim(db,'reset',{target:'pot',key:'sim-reset'}),/SIMULATOR_ACTION_NOT_ALLOWED/);
 await assert.rejects(sim(db,'reserve',{key:'no-prefix',body:{order_id:'sim-order',lines:[]}}),/SIMULATOR_COMMAND_PREFIX_REQUIRED/);
 await db.exec('RESET ROLE'); await db.exec("INSERT INTO bzs_private.commerce_enrollments VALUES ('not-a-fixture','sim-market')");
 await login(db,SIM_P);await assert.rejects(db.query('SELECT bzs_simulator_scope()'),/SIMULATOR_FIXTURE_REQUIRED/);
});

test('simulator: real seller workflow, duplicate response, stock, partial cancel, damaged return and scope',async t=>{
 const db=await simFixture();t.after(()=>db.close());
 await db.exec('UPDATE bzs_private.simulator_settings SET enabled=TRUE');await login(db,SIM_P);
 const products=await sim(db,'catalogue');assert.equal(products.records[0].available,5);
 const order='sim-test-order',body={order_id:order,lines:[{catalog_id:'pot',quantity:3,unit_price_paise:15025}]};
 const first=await sim(db,'reserve',{key:'sim-reserve',body});
 assert.equal(first.state,'RESERVED');assert.deepEqual(await sim(db,'reserve',{key:'sim-reserve',body}),first);
 await assert.rejects(sim(db,'reserve',{key:'sim-reserve',body:{...body,lines:[{catalog_id:'pot',quantity:2,unit_price_paise:15025}]}}),/IDEMPOTENCY_CONFLICT/);
 await assert.rejects(sim(db,'reserve',{key:'sim-too-many',body:{...body,order_id:'sim-bad',lines:[{catalog_id:'pot',quantity:3,unit_price_paise:15025}]}}),/INSUFFICIENT_STOCK/);
 await assert.rejects(sim(db,'order_event',{target:order,key:'sim-early',body:{expected_revision:1,event:'deliver'}}),/INVALID_ORDER_TRANSITION/);
 await sim(db,'cancel_request',{target:order,caseId:'sim-c1',key:'sim-cancel',body:{expected_order_revision:1,reason:'Synthetic partial cancellation',lines:[{catalog_id:'pot',quantity:1}]}});
 await sim(db,'cancel_resolve',{target:order,caseId:'sim-c1',key:'sim-confirm',body:{expected_revision:1,confirmed:true,reason:'Synthetic confirmed'}});
 await login(db,SIM_S2);await assert.rejects(db.query("SELECT bzs_get_order('sim-test-order')"),/ORDER_NOT_FOUND/);
 await login(db,SIM_S);
 assert.equal((await value(db,"SELECT bzs_get_product('pot') AS value")).reserved,2);
 assert.equal((await value(db,"SELECT bzs_get_order('sim-test-order') AS value")).state,'RESERVED');
 await sellerAction(db,'accept',order,{expected_revision:3,action:'accept'});
 await sellerAction(db,'pack',order,{expected_revision:4,action:'pack'});
 await login(db,SIM_P);
 const delivery=await sim(db,'order_event',{target:order,key:'sim-handoff',body:{expected_revision:5,event:'handoff'}});
 assert.equal(delivery.state,'HANDED_OVER');
 await sim(db,'order_event',{target:order,key:'sim-deliver',body:{expected_revision:6,event:'deliver'}});
 await sim(db,'return_request',{target:order,caseId:'sim-r1',key:'sim-ret',body:{expected_order_revision:7,reason:'Synthetic broken item',lines:[{catalog_id:'pot',quantity:1}]}});
 await sim(db,'return_event',{target:order,caseId:'sim-r1',key:'sim-received',body:{expected_revision:1,event:'received'}});
 await login(db,SIM_S);
 await sellerCase(db,'inspection',order,'sim-r1','return_inspect',{expected_revision:2,lines:[{catalog_id:'pot',sellable_quantity:0}]});
 await login(db,SIM_P);
 const result=await sim(db,'return_event',{target:order,caseId:'sim-r1',key:'sim-complete',body:{expected_revision:3,event:'complete'}});
 assert.equal(result.state,'COMPLETED');
 assert.deepEqual(await sim(db,'return_event',{target:order,caseId:'sim-r1',key:'sim-complete',body:{expected_revision:3,event:'complete'}}),result);
 const final=await sim(db,'order',{target:order});
 assert.equal(final.return_summary.returned_units,1);assert.equal(final.return_summary.restocked_units,0);
 assert.equal((await sim(db,'catalogue')).records[0].available,3);
 assert.equal((await sim(db,'orders',{seller:'sim-textile'})).records.length,0);
 await login(db,SIM_S);assert.equal((await value(db,"SELECT bzs_get_product('pot') AS value")).on_hand,3);
 await db.exec('RESET ROLE');await db.exec('UPDATE bzs_private.simulator_settings SET enabled=FALSE');
 await login(db,SIM_P);await assert.rejects(sim(db,'orders'),/SIMULATOR_DISABLED/);
});

test('staging seed is opt-in, requires empty ledger and does not overwrite existing fixtures',async t=>{
 const db=await fixture(false);t.after(()=>db.close());
 const script=await readFile(new URL('../simulator/seed-staging.sql',import.meta.url),'utf8');
 await assert.rejects(db.exec(script),/Staging fixture confirmation/);await db.exec('ROLLBACK');
 let idx=0;const ids=[S1,S2,P1];
 const enabled=script.replaceAll('00000000-0000-0000-0000-000000000000',()=>ids[idx++]).replace('NOT_CONFIRMED','DEDICATED_SYNTHETIC_PROJECT_CONFIRMED');
 await db.exec(enabled);
 await login(db,P1);
 assert.deepEqual((await value(db,'SELECT bzs_simulator_scope() AS value')).sellers,['sim-clay','sim-textile']);
 assert.equal((await sim(db,'catalogue')).records[0].name,'TEST clay pot');
 await db.exec('RESET ROLE');
 await assert.rejects(db.exec(enabled),/empty commerce staging database/);await db.exec('ROLLBACK');
 await login(db,S1);assert.equal((await value(db,'SELECT bzs_catalogue() AS value')).length,1);
});

test('simulator: actual publication results, partner-reported statement correction and seller-owned support',async t=>{
 const db=await simFixture();t.after(()=>db.close());await db.exec('UPDATE bzs_private.simulator_settings SET enabled=TRUE');
 // Simulate precisely a pending event already created by the real merchant
 // publication path. Its receipt/media validation is independently exercised
 // in the existing private Storage bridge test, not bypassed for actual users.
 await db.exec("UPDATE bzs_private.commerce_products SET status='SUBMISSION_PENDING',external_id=NULL WHERE seller_id='sim-clay'; INSERT INTO bzs_private.commerce_outbox(event_id,seller_id,partner_id,kind,entity_id,payload_json,state,created_at) VALUES ('sim-event','sim-clay','sim-market','PUBLISH','pot','{}','PENDING',bzs_private.utc_stamp())");
 await login(db,SIM_P);
 const visibility={event_id:'sim-event',visible:true,outcome:'ACCEPTED',external_id:'sim-published'};
 await assert.rejects(sim(db,'visibility_result',{target:'pot',key:'sim-real-ref',body:{...visibility,external_id:'real-network-ref'}}),/INVALID_COMMAND/);
 const accepted=await sim(db,'visibility_result',{target:'pot',key:'sim-accept',body:visibility});
 assert.equal(accepted.status,'SUBMISSION_ACCEPTED');
 const order='sim-statement-order',orderBody={order_id:order,lines:[{catalog_id:'pot',quantity:1,unit_price_paise:15025}]};
 await assert.rejects(sim(db,'reserve',{key:'sim-not-visible',body:orderBody}),/PRODUCT_NOT_VISIBLE/);
 const visible=await sim(db,'visibility_result',{target:'pot',key:'sim-visible',body:{...visibility,outcome:'VISIBLE'}});
 assert.equal(visible.status,'VISIBLE');
 await sim(db,'reserve',{key:'sim-reserve',body:orderBody});
 await login(db,SIM_S);
 await sellerAction(db,'accept',order,{expected_revision:1,action:'accept'});
 await sellerAction(db,'pack',order,{expected_revision:2,action:'pack'});
 const ticket=await supportOpen(db,'support-fixture',{category:'pickup',summary:'Synthetic delivery issue',order_id:order});
 await login(db,SIM_P);
 await sim(db,'order_event',{target:order,key:'sim-handoff',body:{expected_revision:3,event:'handoff'}});
 await sim(db,'order_event',{target:order,key:'sim-deliver',body:{expected_revision:4,event:'deliver'}});
 const statement={statement_ref:'sim-first',expected_statement_revision:0,lines:[{reference:'sim-merch',kind:'MERCHANDISE',amount_paise:15025}],reported_payout_paise:14925,payout_ref:'sim-reported'};
 await assert.rejects(sim(db,'statement',{target:order,key:'sim-invalid-statement',body:{...statement,payout_ref:'real-bank-reference'}}),/INVALID_COMMAND/);
 const reported=await sim(db,'statement',{target:order,key:'sim-report',body:statement});assert.equal(reported.status,'PARTNER_REPORTED_MISMATCH');
 const corrected=await sim(db,'statement',{target:order,key:'sim-correct',body:{...statement,statement_ref:'sim-second',expected_statement_revision:1,reported_payout_paise:15025,payout_ref:'sim-corrected'}});
 assert.equal(corrected.status,'PARTNER_REPORTED_MATCH');assert.equal(corrected.bank_verified,undefined);
 await sim(db,'support_action',{target:ticket.case_id,key:'sim-ack',body:{expected_revision:1,action:'acknowledge'}});
 await sim(db,'support_action',{target:ticket.case_id,key:'sim-propose',body:{expected_revision:2,action:'propose_resolution',note:'Synthetic fix'}});
 await assert.rejects(sim(db,'support_action',{target:ticket.case_id,key:'sim-illegal-close',body:{expected_revision:3,action:'accept_resolution'}}),/INVALID_SUPPORT_TRANSITION/);
 await login(db,SIM_S);
 assert.equal((await supportSeller(db,ticket.case_id,'close',{expected_revision:3,action:'accept_resolution'})).state,'CLOSED');
 assert.equal((await value(db,'SELECT bzs_earnings() AS value'))[0].status,'PARTNER_REPORTED_MATCH');
});

test('read-only recovery audit detects metadata loss, invalid receipt, orphan and stock inconsistency',async t=>{
 const db=await fixture();t.after(()=>db.close());
 const sql=await readFile(new URL('../ops/recovery_audit.sql',import.meta.url),'utf8');
 const audit=async()=> (await db.query(sql)).rows[0];
 const clean=await audit();assert.equal(clean.metadata_integrity_pass,true);assert.equal(clean.private_bucket_count,2);assert.equal(clean.legacy_receipts,2);
 await db.exec(`UPDATE bzs_private.commerce_products SET reserved=1,receipt_hash_version='raw-json-sha256-v1' WHERE seller_id='s1';
 INSERT INTO bzs_private.intake_sessions(session_id,seller_id,notice_version,language,story_text,manifest,phase) VALUES ('fixture-archive','s1','artisan-intake-v2-storage','mr','','[]','ARCHIVED');
 INSERT INTO bzs_private.intake_objects(session_id,slot,kind,sha256,bytes,suffix,object_key) VALUES ('fixture-archive',0,'photos',repeat('a',64),20,'.jpg','fixture-raw-missing');
 INSERT INTO storage.objects(bucket_id,name) VALUES ('bzs-prepared','orphan-prepared');`);
 const broken=await audit();assert.equal(broken.metadata_integrity_pass,false);assert.equal(broken.reservation_mismatches,1);assert.equal(broken.raw_receipt_binding_mismatches,1);assert.equal(broken.missing_archived_raw_metadata,1);assert.equal(broken.orphan_storage_metadata,1);
 assert.deepEqual(await audit(),broken); // strictly read-only and stable
 // A database restore can preserve journal/asset metadata after the object
 // bytes and even Storage metadata have disappeared.
 await db.exec(`UPDATE bzs_private.commerce_products SET receipt_json='{"final_price_inr":99.01,"studio_sha256":"${'b'.repeat(64)}"}' WHERE seller_id='s2';
 INSERT INTO bzs_private.commerce_assets(seller_id,catalog_id,asset_id,sha256,mime_type,width,height,receipt_hash,storage_key,storage_verified_at,validation_version)
 VALUES ('s2','pot','fixture-missing-asset',repeat('b',64),'image/png',40,40,'hash2','fixture-prepared-missing',current_timestamp,'decoded-no-private-metadata-v1');
 INSERT INTO bzs_private.media_journal(seller_id,catalog_id,receipt_hash,expected_sha,object_key,phase,committed_at)
 VALUES ('s2','pot','hash2',repeat('b',64),'fixture-prepared-missing','COMMITTED',current_timestamp),
 ('s1','pot','hash1',repeat('c',64),'fixture-no-asset','COMMITTED',current_timestamp);
 UPDATE storage.buckets SET public=TRUE WHERE id='bzs-raw';`);
 const lost=await audit();assert.equal(lost.missing_prepared_metadata,1);assert.equal(lost.committed_media_without_binding,1);assert.equal(lost.private_bucket_count,1);assert.equal(lost.metadata_integrity_pass,false);

});

test('consent withdrawal is owner-scoped, durable, idempotent and blocks trusted new AI operations without deleting evidence',async t=>{
 const db=await fixture();t.after(()=>db.close());
 await db.exec('SET ROLE service_role');
 const details={notice_version:'artisan-intake-v2-storage',language:'mr',photo_count:1,includes_story:true,includes_voice:false};
 const admit=(kind='create',session=AI_SESSION,body=details)=>value(db,'SELECT bzs_trusted_intake_admit($1::uuid,$2,$3,$4::jsonb) AS value',[S1,session,kind,JSON.stringify(body)]);
 const a=await admit();
 const files=[{slot:0,kind:'photos',sha256:'a'.repeat(64),bytes:10,suffix:'.jpg'}];
 const plan=()=>value(db,'SELECT bzs_trusted_raw_plan($1::uuid,$2,$3,$4,$5::jsonb) AS value',[S1,AI_SESSION,a.attempt_id,'Private seller story',JSON.stringify(files)]);
 await plan();await importReceipt(db,'privacy-import',sourceReceipt);
 await login(db,S2);
 assert.deepEqual(await value(db,'SELECT bzs_intake_privacy_list() AS value'),[]);
 await assert.rejects(value(db,'SELECT bzs_intake_privacy_withdraw($1,true) AS value',[AI_SESSION]),/AI_LISTING_NOT_AUTHORIZED/);
 await login(db,S1);
 const before=await value(db,'SELECT bzs_intake_privacy_list() AS value');
 assert.equal(before[0].status,'ACTIVE');assert.equal(before[0].product_name,'Clay pot');assert.equal(before[0].story_text,undefined);
 await assert.rejects(value(db,'SELECT bzs_intake_privacy_withdraw($1,false) AS value',[AI_SESSION]),/PRIVACY_CONFIRMATION_REQUIRED/);
 const paused=await value(db,'SELECT bzs_intake_privacy_withdraw($1,true) AS value',[AI_SESSION]);
 assert.equal(paused.status,'PAUSED_PENDING_REVIEW');assert.equal(paused.seller_id,'s1');
 assert.deepEqual(await value(db,'SELECT bzs_intake_privacy_withdraw($1,true) AS value',[AI_SESSION]),paused);
 const after=await value(db,'SELECT bzs_intake_privacy_list() AS value');assert.equal(after[0].request_id,paused.request_id);
 assert.equal((await value(db,"SELECT bzs_get_product('new-pot') AS value")).name,'Clay pot');
 await assert.rejects(value(db,'SELECT bzs_trusted_privacy_check($1::uuid,$2) AS value',[S1,AI_SESSION]),/permission denied/);
 await login(db,P1);await assert.rejects(db.query('SELECT bzs_intake_privacy_list()'),/SELLER_AUTH_REQUIRED/);
 await db.exec('RESET ROLE; SET ROLE service_role');
 for(const run of [()=>admit(),()=>admit('retry',AI_SESSION,{}),plan,
  ()=>value(db,'SELECT bzs_trusted_raw_finalize($1::uuid,$2,$3) AS value',[S1,AI_SESSION,a.attempt_id]),
  ()=>importReceipt(db,'new-receipt',sourceReceipt),
  ()=>value(db,"SELECT bzs_trusted_media_plan($1::uuid,'new-pot',1,'media') AS value",[S1]),
  ()=>value(db,'SELECT bzs_trusted_privacy_check($1::uuid,$2) AS value',[S1,AI_SESSION])
 ])await assert.rejects(run(),/AI_CONSENT_WITHDRAWN/);
 await assert.rejects(db.query('SELECT bzs_private.bzs_trusted_intake_admit($1::uuid,$2,\'retry\',\'{}\')',[S1,AI_SESSION]),/permission denied/);
 const fresh='bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb';
 assert.equal((await admit('create',fresh,details)).seller_id,'s1'); // explicit, distinct session consent
 await db.exec('RESET ROLE');
 assert.equal((await value(db,"SELECT count(*)::int AS value FROM bzs_private.intake_objects")),1);
 assert.equal((await value(db,"SELECT count(*)::int AS value FROM bzs_private.commerce_products WHERE catalog_id='new-pot'")),1);
});

test('mixed multi-item return credits only sellable units and leaves statement corrections explicit',async t=>{
 const db=await fixture();t.after(()=>db.close());
 await db.exec("UPDATE bzs_private.commerce_products SET status='VISIBLE',external_id='ext-pot' WHERE seller_id='s1'");
 await db.exec(`INSERT INTO bzs_private.commerce_products(seller_id,catalog_id,partner_id,receipt_json,receipt_hash,source_session_id,source_revision,draft_version,name,description,category,domain_code,unit_price_paise,on_hand,status,external_id)
 VALUES ('s1','bowl','p1','{"final_price_inr":100}','hash-bowl','bowl-session',3,4,'Clay bowl','Clay bowl','Pottery','ONDC:RET16',10000,4,'VISIBLE','ext-bowl')`);
 const order='mixed-return';
 const stock=async()=>{await login(db,S1);return Promise.all(['pot','bowl'].map(async id=>{
   const p=await value(db,'SELECT bzs_get_product($1) AS value',[id]);return [p.on_hand,p.reserved,p.available];
 }));};
 const projected=async()=>{await login(db,S1);return value(db,'SELECT bzs_get_order($1) AS value',[order]);};
 await login(db,P1);await reserve(db,'reserve',{order_id:order,lines:[{catalog_id:'pot',quantity:4,unit_price_paise:15025},{catalog_id:'bowl',quantity:2,unit_price_paise:10000}]});
 assert.deepEqual(await stock(),[[5,4,1],[4,2,2]]);
 await sellerAction(db,'accept',order,{expected_revision:1,action:'accept'});
 await sellerAction(db,'pack',order,{expected_revision:2,action:'pack'});
 await login(db,P1);await partnerEvent(db,'handoff',order,{expected_revision:3,event:'handoff'});
 await partnerEvent(db,'deliver',order,{expected_revision:4,event:'deliver'});
 assert.deepEqual(await stock(),[[1,0,1],[2,0,2]]);
 const gross=80100;
 await login(db,P1);
 const prior=await statement(db,'report-first',order,{statement_ref:'initial',expected_statement_revision:0,lines:[{reference:'merch',kind:'MERCHANDISE',amount_paise:gross}],reported_payout_paise:null});
 assert.equal(prior.expected_net_paise,gross);
 const claimA=[{catalog_id:'pot',quantity:2},{catalog_id:'bowl',quantity:1}];
 await partnerCase(db,'request-a',order,'ra','return_request',{expected_order_revision:5,reason:'Three items returned',lines:claimA});
 await partnerCase(db,'request-b',order,'rb','return_request',{expected_order_revision:6,reason:'Two more pots',lines:[{catalog_id:'pot',quantity:2}]});
 await assert.rejects(partnerCase(db,'overlap',order,'rc','return_request',{expected_order_revision:7,reason:'Already claimed pot',lines:[{catalog_id:'pot',quantity:1}]}),/RETURN_QUANTITY_EXCEEDED/);
 let p=await projected();
 assert.deepEqual(p.return_summary,{case_count:2,returned_units:0,restocked_units:0,pending_units:5,ordered_units:6});
 assert.deepEqual(await stock(),[[1,0,1],[2,0,2]]);
 await login(db,P1);await partnerCase(db,'received-a',order,'ra','return_event',{expected_revision:1,event:'received'});
 await login(db,S1);
 // A missing or invalid second line must not partially record the first.
 await assert.rejects(sellerCase(db,'missing-line',order,'ra','return_inspect',{expected_revision:2,lines:[{catalog_id:'bowl',sellable_quantity:0}]}),/INSPECTION_MISSING_LINES/);
 await assert.rejects(sellerCase(db,'bad-quantity',order,'ra','return_inspect',{expected_revision:2,lines:[{catalog_id:'bowl',sellable_quantity:0},{catalog_id:'pot',sellable_quantity:3}]}),/INSPECTION_QUANTITY_EXCEEDED/);
 let cases=await value(db,'SELECT bzs_seller_cases($1,\'return\') AS value',[order]);
 let a=cases.find(c=>c.case_id==='ra');assert.equal(a.state,'RECEIVED');assert.equal(a.revision,2);assert.ok(a.lines.every(x=>x.sellable_quantity===null));
 const inspected=await sellerCase(db,'inspect-a',order,'ra','return_inspect',{expected_revision:2,lines:[{catalog_id:'pot',sellable_quantity:1},{catalog_id:'bowl',sellable_quantity:0}]});
 assert.equal(inspected.state,'INSPECTED');
 assert.deepEqual(await stock(),[[1,0,1],[2,0,2]]);
 await login(db,P1);const completed=await partnerCase(db,'complete-a',order,'ra','return_event',{expected_revision:3,event:'complete'});
 assert.deepEqual(await partnerCase(db,'complete-a',order,'ra','return_event',{expected_revision:3,event:'complete'}),completed);
 p=await projected();assert.deepEqual(p.return_summary,{case_count:2,returned_units:3,restocked_units:1,pending_units:2,ordered_units:6});
 assert.deepEqual(await stock(),[[2,0,2],[2,0,2]]);
 await login(db,P1);await partnerCase(db,'received-b',order,'rb','return_event',{expected_revision:1,event:'received'});
 await login(db,S1);await sellerCase(db,'inspect-b',order,'rb','return_inspect',{expected_revision:2,lines:[{catalog_id:'pot',sellable_quantity:1}]});
 await login(db,P1);await partnerCase(db,'complete-b',order,'rb','return_event',{expected_revision:3,event:'complete'});
 p=await projected();assert.deepEqual(p.return_summary,{case_count:2,returned_units:5,restocked_units:2,pending_units:0,ordered_units:6});
 assert.equal(p.merchandise_total_paise,gross);assert.equal(p.state,'DELIVERED');assert.equal(p.refund,undefined);
 assert.deepEqual(await stock(),[[3,0,3],[2,0,2]]);
 const oldStatement=(await value(db,'SELECT bzs_earnings() AS value'))[0];
 assert.equal(oldStatement.order_changed_since_report,true);assert.equal(oldStatement.expected_net_paise,gross);assert.equal(oldStatement.bank_verified,undefined);
 // This is a deliberately synthetic partner-reported financial correction, not an inferred refund or transfer.
 await login(db,P1);const updated=await statement(db,'report-second',order,{statement_ref:'explicit-partner-correction',expected_statement_revision:1,lines:[{reference:'merch',kind:'MERCHANDISE',amount_paise:gross},{reference:'partner-adjustment',kind:'REFUND',amount_paise:-12345}],reported_payout_paise:null});
 assert.equal(updated.expected_net_paise,gross-12345);assert.equal(updated.bank_verified,undefined);
 assert.deepEqual(await stock(),[[3,0,3],[2,0,2]]);
 const history=await value(db,'SELECT bzs_seller_statements($1) AS value',[order]);
 assert.equal(history.length,2);assert.equal(history[0].expected_net_paise,gross);assert.equal(history[1].expected_net_paise,gross-12345);
 assert.equal(history[1].order_changed_since_report,false);
});

test('order snapshot survives stock change and permitted catalogue repricing after handover',async t=>{
 const db=await fixture();t.after(()=>db.close());
 // Seed the same synthetic publication asset used by the existing visibility fixture.
 await db.exec(`UPDATE bzs_private.commerce_products SET status='VISIBLE',external_id='snap-ext',receipt_json=(receipt_json::jsonb||'{"studio_image_url":"/private/fixture/prepared.png"}'::jsonb)::text WHERE seller_id='s1'`);
 const bytes=Uint8Array.from(Buffer.from('iVBORw0KGgoAAAANSUhEUgAAACgAAAAoCAIAAAADnC86AAAAL0lEQVR4nO3NAQ0AAAQAMMTRW08xbPYXeE53XKiTVSwWi8VisVgsFovFYrFY/DReapQBSSK965AAAAAASUVORK5CYII=','base64'));
 await db.query("INSERT INTO bzs_private.commerce_assets(seller_id,catalog_id,asset_id,sha256,mime_type,width,height,data,receipt_hash) VALUES ('s1','pot','snapshot-asset',encode(sha256($1::bytea),'hex'),'image/png',40,40,$1::bytea,'hash1')",[bytes]);
 const oldOrder='snapshot-old',newOrder='snapshot-new',oldPrice=15025,newPrice=17000,gross=45075;
 const product=async()=>{await login(db,S1);return value(db,"SELECT bzs_get_product('pot') AS value");};
 const readOrder=async id=>{await login(db,S1);return value(db,'SELECT bzs_get_order($1) AS value',[id]);};
 const original={catalog_id:'pot',quantity:3,unit_price_paise:oldPrice};
 const originalSnapshot=o=>{
   assert.equal(o.merchandise_total_paise,gross);assert.equal(o.lines.length,1);
   assert.equal(o.lines[0].catalog_id,original.catalog_id);assert.equal(o.lines[0].quantity,original.quantity);
   assert.equal(o.lines[0].unit_price_paise,oldPrice);
 };
 await login(db,P1);
 const reserved=await reserve(db,'reserve-old',{order_id:oldOrder,lines:[original]});
 originalSnapshot(reserved);
 let p=await product();assert.deepEqual([p.on_hand,p.reserved,p.available],[5,3,2]);
 await assert.rejects(command(db,'too-low-stock','stock',{expected_revision:p.revision,on_hand:2}),/STOCK_BELOW_RESERVED/);
 p=await command(db,'add-stock','stock',{expected_revision:p.revision,on_hand:7});
 assert.deepEqual([p.on_hand,p.reserved,p.available],[7,3,4]);
 await assert.rejects(command(db,'visible-price','price',{expected_revision:p.revision,price_paise:newPrice,confirmed:true}),/PRICE_REQUIRES_CONFIRMED_UNLISTING/);
 await sellerAction(db,'accept-old',oldOrder,{expected_revision:1,action:'accept'});
 originalSnapshot(await readOrder(oldOrder));
 // Unlist via the real partner lifecycle; the accepted order must remain actionable.
 const unlist=await visibility(db,'unlist',{expected_revision:p.revision,visible:false});
 await login(db,P1);p=await visibilityResult(db,'confirm-unlist',{event_id:unlist.event_id,visible:false,outcome:'UNLISTED'});
 assert.equal(p.status,'UNLISTED');
 await login(db,S1);
 await assert.rejects(command(db,'reserved-price','price',{expected_revision:p.revision,price_paise:newPrice,confirmed:true}),/PRICE_REQUIRES_NO_RESERVATIONS/);
 await sellerCase(db,'cancel-old',oldOrder,'c1','cancel_request',{expected_order_revision:2,reason:'One unavailable',lines:[{catalog_id:'pot',quantity:1}]});
 await login(db,P1);await partnerCase(db,'cancel-confirm',oldOrder,'c1','cancel_resolve',{expected_revision:1,confirmed:true,reason:'Confirmed'});
 let o=await readOrder(oldOrder);originalSnapshot(o);assert.equal(o.lines[0].active_quantity,2);
 assert.equal(o.cancellation_summary.active_merchandise_total_paise,30050);
 await sellerAction(db,'pack-old',oldOrder,{expected_revision:4,action:'pack'});
 await login(db,P1);
 const handed=await partnerEvent(db,'handoff-old',oldOrder,{expected_revision:5,event:'handoff'});
 originalSnapshot(handed);
 p=await product();assert.deepEqual([p.on_hand,p.reserved,p.available],[5,0,5]);
 // Only after handoff releases reservations can the unlisted catalogue be repriced.
 await assert.rejects(command(db,'unconfirmed-price','price',{expected_revision:p.revision,price_paise:newPrice,confirmed:false}),/PRICE_CONFIRMATION_REQUIRED/);
 p=await command(db,'confirmed-new-price','price',{expected_revision:p.revision,price_paise:newPrice,confirmed:true});
 assert.equal(p.unit_price_paise,newPrice);assert.equal(p.original_approved_price_paise,oldPrice);assert.equal(p.receipt_hash,'hash1');
 const republish=await visibility(db,'republish',{expected_revision:p.revision,visible:true});
 await login(db,P1);await visibilityResult(db,'visible-new-price',{event_id:republish.event_id,visible:true,outcome:'VISIBLE',external_id:'snap-ext'});
 await assert.rejects(reserve(db,'stale-quote',{order_id:'snapshot-stale',lines:[{catalog_id:'pot',quantity:1,unit_price_paise:oldPrice}]}),/QUOTE_PRICE_CHANGED/);
 const reservedNew=await reserve(db,'reserve-new',{order_id:newOrder,lines:[{catalog_id:'pot',quantity:1,unit_price_paise:newPrice}]});
 assert.equal(reservedNew.merchandise_total_paise,newPrice);
 const delivered=await partnerEvent(db,'deliver-old',oldOrder,{expected_revision:6,event:'deliver'});originalSnapshot(delivered);
 const first=await statement(db,'report-old',oldOrder,{statement_ref:'before-return',expected_statement_revision:0,lines:[{reference:'merch',kind:'MERCHANDISE',amount_paise:gross},{reference:'cancel',kind:'ADJUSTMENT',amount_paise:-oldPrice}],reported_payout_paise:null});
 assert.equal(first.expected_net_paise,30050);
 await partnerCase(db,'return-old',oldOrder,'r1','return_request',{expected_order_revision:7,reason:'Returned one of two delivered',lines:[{catalog_id:'pot',quantity:1}]});
 await partnerCase(db,'received-old',oldOrder,'r1','return_event',{expected_revision:1,event:'received'});
 await login(db,S1);await sellerCase(db,'inspect-old',oldOrder,'r1','return_inspect',{expected_revision:2,lines:[{catalog_id:'pot',sellable_quantity:1}]});
 await login(db,P1);await partnerCase(db,'complete-old',oldOrder,'r1','return_event',{expected_revision:3,event:'complete'});
 o=await readOrder(oldOrder);originalSnapshot(o);assert.deepEqual(o.return_summary,{case_count:1,returned_units:1,restocked_units:1,pending_units:0,ordered_units:3,eligible_units:2});assert.equal(o.refund,undefined);
 p=await product();assert.deepEqual([p.on_hand,p.reserved,p.available],[6,1,5]);assert.equal(p.unit_price_paise,newPrice);
 const oldReport=(await value(db,'SELECT bzs_seller_statements($1) AS value',[oldOrder]))[0];assert.equal(oldReport.order_changed_since_report,true);assert.equal(oldReport.expected_net_paise,30050);
 await login(db,P1);await statement(db,'updated-old',oldOrder,{statement_ref:'after-return',expected_statement_revision:1,lines:[{reference:'merch',kind:'MERCHANDISE',amount_paise:gross},{reference:'cancel',kind:'ADJUSTMENT',amount_paise:-oldPrice},{reference:'explicit-refund',kind:'REFUND',amount_paise:-oldPrice}],reported_payout_paise:null});
 await login(db,S1);const history=await value(db,'SELECT bzs_seller_statements($1) AS value',[oldOrder]);assert.equal(history.length,2);assert.equal(history[0].expected_net_paise,30050);assert.equal(history[1].expected_net_paise,oldPrice);assert.equal(history[1].bank_verified,undefined);
 const fresh=await readOrder(newOrder);assert.equal(fresh.state,'RESERVED');assert.equal(fresh.lines[0].unit_price_paise,newPrice);assert.equal(fresh.merchandise_total_paise,newPrice);
});
