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
  for (const f of ['202612310001_merchant_private.sql','202612310002_catalogue_rpc.sql','202612310003_reservations.sql']) {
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
