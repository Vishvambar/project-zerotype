import {test} from 'node:test';
import assert from 'node:assert/strict';
import {SimulatorClient,validateConfig,newId,makeRequest,raceRequests} from '../simulator/client.mjs';
const URL='https://stagingfixture.supabase.co',KEY='sb_publishable_fixturekey123';
const scope={mode:'SYNTHETIC_ONLY',partner_id:'sim-market',sellers:['sim-clay','sim-textile']};
test('simulator client only accepts a dedicated HTTPS Supabase origin and public key',()=>{
 assert.deepEqual(validateConfig(URL,KEY),{origin:URL,key:KEY});
 for(const invalid of ['http://stagingfixture.supabase.co',URL+'/path','https://supabase.co.evil.invalid','https://stagingfixture.supabase.co:444','https://foo@stagingfixture.supabase.co'])assert.throws(()=>validateConfig(invalid,KEY));
 for(const invalid of ['sb_secret_do_not_use','invalid',''])assert.throws(()=>validateConfig(URL,invalid));
 assert.throws(()=>makeRequest('real-seller','reserve',{key:'sim-key'}));
 assert.throws(()=>makeRequest('sim-clay','delete',{key:'sim-key'}));
 assert.throws(()=>makeRequest('sim-clay','reserve',{key:'real-key'}));
 assert.equal(newId('test',()=> 'fixed'),'sim-test-fixed');
});
test('real Auth then fixture verification; exact repetitive request, no token leak or redirects',async()=>{
 const calls=[];
 const client=new SimulatorClient(URL,KEY,async (url,opt)=>{
  calls.push({url,headers:opt.headers,body:JSON.parse(opt.body)});
  assert.equal(opt.redirect,'error');assert.equal(opt.credentials,'omit');assert.equal(opt.referrerPolicy,'no-referrer');
  assert.equal(opt.headers.apikey,KEY);
  if(url.includes('/token?')){assert.equal(opt.headers.Authorization,undefined);return Response.json({access_token:'synthetic-token',token_type:'bearer'});}
  assert.equal(opt.headers.Authorization,'Bearer synthetic-token');
  if(url.endsWith('bzs_simulator_scope'))return Response.json(scope);
  if(url.includes('/logout?'))return new Response(null,{status:204});
  if(url.endsWith('bzs_simulator_action'))return Response.json({state:'RESERVED',order_id:'sim-order'});
  throw Error('Unexpected endpoint');
 });
 await assert.rejects(client.execute(makeRequest('sim-clay','catalogue')),/Sign in/);
 assert.deepEqual(await client.login('sim@example.invalid','fixture'),scope);
 const request=makeRequest('sim-clay','reserve',{key:'sim-k',body:{order_id:'sim-order',lines:[{catalog_id:'pot',quantity:1,unit_price_paise:15025}]}});
 const result=await client.execute(request);assert.equal(result.data.state,'RESERVED');
 await client.execute(request);assert.deepEqual(calls[2].body,calls[3].body);
 const before=calls.length;await assert.rejects(client.execute(makeRequest('sim-other','catalogue')),/Sign in/);assert.equal(calls.length,before);
 await client.logout();assert.equal(client.scope,null);
 await assert.rejects(client.execute(request),/Sign in/);
});
test('ordinary or disabled partner cannot use panel after authentication',async()=>{
 let revoked=0;
 const client=new SimulatorClient(URL,KEY,async (url,opt)=>{
  if(url.includes('/token?'))return Response.json({access_token:'token',token_type:'bearer'});
  if(url.endsWith('bzs_simulator_scope'))return Response.json({message:'SIMULATOR_DISABLED'},{status:403});
  if(url.includes('/logout?')){revoked++;return new Response(null,{status:204});}
  throw Error('unexpected');
 });
 await assert.rejects(client.login('sim@example.invalid','fixture'),/SIMULATOR_DISABLED/);assert.equal(revoked,1);assert.equal(client.scope,null);
});

test('race requests use the full observed availability, exact price and two separate command/order IDs',()=>{
 let i=0;const requests=raceRequests('sim-clay',{status:'VISIBLE',catalog_id:'pot',available:2,unit_price_paise:15025},()=>String(++i));
 assert.equal(requests.length,2);assert.notEqual(requests[0].p_key,requests[1].p_key);
 assert.notEqual(requests[0].p_body.order_id,requests[1].p_body.order_id);
 for(const r of requests)assert.deepEqual(r.p_body.lines,[{catalog_id:'pot',quantity:2,unit_price_paise:15025}]);
 assert.throws(()=>raceRequests('sim-clay',{status:'VISIBLE',catalog_id:'pot',available:0,unit_price_paise:15025}));
});

test('default transport retains browser global receiver for native fetch',async()=>{
 const original=globalThis.fetch;
 globalThis.fetch=async function(url,opt){
  assert.equal(this,globalThis,'native Window fetch must have the global receiver');
  if(url.includes('/token?'))return Response.json({access_token:'fixture',token_type:'bearer'});
  if(url.endsWith('bzs_simulator_scope'))return Response.json(scope);
  if(url.includes('/logout?'))return new Response(null,{status:204});
  throw Error('unexpected');
 };
 try{
  const client=new SimulatorClient(URL,KEY);
  assert.deepEqual(await client.login('fixture@example.invalid','synthetic'),scope);
  await client.logout();
 }finally{globalThis.fetch=original;}
});
