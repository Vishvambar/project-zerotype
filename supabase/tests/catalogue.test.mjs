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
async function fixture() {
  const db = new PGlite();
  await db.exec(`CREATE ROLE anon NOLOGIN; CREATE ROLE authenticated NOLOGIN;
  CREATE SCHEMA auth; CREATE TABLE auth.users(id UUID PRIMARY KEY);
  CREATE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS
    $$ SELECT nullif(current_setting('request.jwt.claim.sub', true),'')::uuid $$;
  INSERT INTO auth.users VALUES ('${S1}'),('${S2}'),('${UNKNOWN}'),('${P1}'),('${P2}');`);
  for (const f of ['202612310001_merchant_private.sql','202612310002_catalogue_rpc.sql','202612310003_reservations.sql','202612310004_order_lifecycle.sql','202612310005_item_cases.sql']) {
    await db.exec(await readFile(new URL('../migrations/'+f,import.meta.url),'utf8'));
  }
  await db.exec(`INSERT INTO bzs_private.commerce_enrollments VALUES ('s1','p1'),('s2','p2');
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
