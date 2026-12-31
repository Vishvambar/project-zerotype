import {test} from 'node:test';
import assert from 'node:assert/strict';
import {createMerchantHandler} from '../functions/merchant/handler.ts';
const origin='https://fixture.supabase.co';
const config={url:origin,publishableKey:'sb_publishable_fixture'};
const sellerId='11111111-1111-4111-8111-111111111111';
const root='https://fixture.supabase.co/functions/v1/merchant/api/v2/commerce/';
function request(path,body,headers={}) {
 return new Request(root+path,{method:body===undefined?'GET':'POST',
 headers:{Authorization:'Bearer fixture-user-token','Content-Type':'application/json','Idempotency-Key':'fixture-command',...headers},
 body:body===undefined?undefined:JSON.stringify(body)});
}
function fixture(authStatus=200,rpcStatus=200,rpcResponse={ok:true}) {
 const calls=[];
 const handler=createMerchantHandler(config,async(url,init)=>{
  calls.push({url:String(url),init});
  if(String(url)===origin+'/auth/v1/user') return Response.json(authStatus===200?{id:sellerId,role:"authenticated",user_metadata:{seller_id:'attacker'}}:{error:'private-provider-detail'},{status:authStatus});
  return Response.json(rpcResponse,{status:rpcStatus});
 });
 return {handler,calls};
}
test('forged token and legacy identity headers never reach RPC',async()=>{
 const f=fixture(401);
 assert.equal((await f.handler(request('me'))).status,401);
 assert.equal(f.calls.length,1);
 const g=fixture();
 for(const headers of [{Authorization:'invalid'},{Authorization:'Bearer sb_secret_fixture'},{'X-Seller-Id':'s2'},{'X-API-Key':'legacy'}]){
  const r=await g.handler(request('me',undefined,headers));assert.equal(r.status,401);
 }
 assert.equal(g.calls.length,0);
});
test('exact allowlisted seller routes and forwarded token only',async()=>{
 const f=fixture();
 const body={expected_revision:1,price_paise:12345,confirmed:true};
 const result=await f.handler(request('catalogue/pot/price',body));
 assert.equal(result.status,200);
 assert.equal(f.calls[1].url,origin+'/rest/v1/rpc/bzs_catalogue_command');
 assert.deepEqual(JSON.parse(f.calls[1].init.body),{p_catalog:'pot',p_key:'fixture-command',p_operation:'price',p_body:body});
 assert.equal(f.calls[1].init.headers.Authorization,'Bearer fixture-user-token');
 assert.equal(f.calls[1].init.headers.apikey,'sb_publishable_fixture');
 assert.equal(f.calls[1].init.redirect,'error');
 const cancel={case_id:'c1',expected_order_revision:1,reason:'request',lines:[{catalog_id:'pot',quantity:1}]};
 await f.handler(request('orders/o1/cancellations',cancel));
 assert.deepEqual(JSON.parse(f.calls[3].init.body),{p_order:'o1',p_case:'c1',p_key:'fixture-command',p_action:'cancel_request',p_body:{expected_order_revision:1,reason:'request',lines:cancel.lines}});
});
test('partner scopes are forwarded only for assigned-partner RPC validation',async()=>{
 const f=fixture(200,400,{message:'NOT_FOUND_OR_NOT_AUTHORIZED',details:'secret'});
 const r=await f.handler(request('partners/s2/orders/o1/returns/r1/event',{expected_revision:2,event:'complete'}));
 assert.equal(r.status,404);assert.deepEqual(await r.json(),{detail:'NOT_FOUND_OR_NOT_AUTHORIZED'});
 assert.equal(f.calls[1].url,origin+'/rest/v1/rpc/bzs_partner_case_command');
 assert.equal(JSON.parse(f.calls[1].init.body).p_seller,'s2');
 assert.equal(JSON.parse(f.calls[1].init.body).p_action,'return_event');
});
test('unknown, unported, oversized, and caller-selected routes cannot reach arbitrary downstream hosts',async()=>{
 const f=fixture();
 for(const [req,status] of [
 [request('catalogue/import',{session_id:'a'}),501],
 [request('orders/o1/evil'),501],
 [request('catalogue/%2fetc'),422],
 [request('catalogue?url=https://attacker.invalid'),422],
 [request('catalogue/pot/price',{x:'a'.repeat(66_000)}),413],
 [request('catalogue/pot/price',{}, {'Idempotency-Key':''}),422],
 ]){
  const r=await f.handler(req);assert.equal(r.status,status);
 }
 assert.ok(f.calls.every(c=>c.url===origin+'/auth/v1/user'));
});
test('unknown upstream failure is sanitized; privileged configuration refused',async()=>{
 const f=fixture(200,500,{message:'connection password was private'});
 const r=await f.handler(request('me'));
 assert.equal(r.status,503);assert.deepEqual(await r.json(),{detail:'COMMERCE_UNAVAILABLE'});
 assert.throws(()=>createMerchantHandler({url:origin,publishableKey:'sb_secret_fixture'}),/Invalid/);
 assert.throws(()=>createMerchantHandler({url:'https://fixture.supabase.co/path',publishableKey:'sb_publishable_fixture'}),/Invalid/);
 const forgedRole='eyJhbGciOiJub25lIn0.'+btoa(JSON.stringify({role:'service_role'}))+'.signature';
 assert.throws(()=>createMerchantHandler({url:origin,publishableKey:forgedRole}),/Non-publishable/);
});

test('partner pagination and visibility intent route to exact RPCs; unknown query rejected',async()=>{
 const f=fixture();
 assert.equal((await f.handler(request('partners/s1/events/page?limit=2&after=abc'))).status,200);
 assert.deepEqual(JSON.parse(f.calls[1].init.body),{p_seller:'s1',p_after:'abc',p_limit:2});
 assert.equal(f.calls[1].url,origin+'/rest/v1/rpc/bzs_partner_events');
 assert.equal((await f.handler(request('partners/s1/catalogue?limit=1&limit=2'))).status,422);
 assert.equal((await f.handler(request('catalogue/pot/visibility',{expected_revision:1,visible:true}))).status,200);
 assert.equal(f.calls.at(-1).url,origin+'/rest/v1/rpc/bzs_visibility_request');
 const req=new Request(root+'partners/s1/events/abc/ack',{method:'POST',headers:{Authorization:'Bearer fixture-user-token','Idempotency-Key':'ack'}});
 assert.equal((await f.handler(req)).status,200);
 assert.equal(f.calls.at(-1).url,origin+'/rest/v1/rpc/bzs_ack_event');
});

test('earnings, immutable statement history and partner report routes are scoped RPC calls',async()=>{
 const f=fixture();
 await f.handler(request('earnings')); assert.equal(f.calls.at(-1).url,origin+'/rest/v1/rpc/bzs_earnings');
 await f.handler(request('orders/o1/statements')); assert.equal(f.calls.at(-1).url,origin+'/rest/v1/rpc/bzs_seller_statements');
 await f.handler(request('partners/s1/orders/o1/statement',{statement_ref:'x'}));
 assert.equal(f.calls.at(-1).url,origin+'/rest/v1/rpc/bzs_report_statement');
 assert.equal(JSON.parse(f.calls.at(-1).init.body).p_seller,'s1');
});

test('seller support and partner response routes never pass privileged credentials',async()=>{
 const f=fixture();
 await f.handler(request('support',{category:'technical',summary:'fixture'}));assert.equal(f.calls.at(-1).url,origin+'/rest/v1/rpc/bzs_support_open');
 await f.handler(request('support/t1/action',{expected_revision:1,action:'provide_info',note:'fixture'}));assert.equal(f.calls.at(-1).url,origin+'/rest/v1/rpc/bzs_support_action');
 await f.handler(request('partners/s1/support/t1/action',{expected_revision:1,action:'acknowledge'}));assert.equal(f.calls.at(-1).url,origin+'/rest/v1/rpc/bzs_partner_support_action');
});

test('operations read supports bounded age window only',async()=>{
 const f=fixture();await f.handler(request('operations?older_than_hours=48'));
 assert.deepEqual(JSON.parse(f.calls.at(-1).init.body),{p_hours:48});
 const r=await f.handler(request('operations?older_than_hours=999'));assert.equal(r.status,422);
});
