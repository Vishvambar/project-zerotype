import {chromium} from 'playwright';
import {createServer} from 'node:http';
import {readFile} from 'node:fs/promises';
import assert from 'node:assert/strict';
import {createWorkflowFixture,ORIGIN,PUBLIC_KEY,S2} from './simulator-sql-fixture.mjs';

/** Browser executes actual simulator RPCs against a fresh local, synthetic PGlite database. */
const fixture=await createWorkflowFixture();let browser,page;
const server=createServer(async(req,res)=>{
 const file=req.url==='/'?'index.html':req.url.slice(1);
 if(!['index.html','styles.css','client.mjs','panel.mjs','guidance.mjs'].includes(file)){res.writeHead(404);res.end();return;}
 const type=file.endsWith('.html')?'text/html':file.endsWith('.css')?'text/css':'text/javascript';
 res.writeHead(200,{'content-type':type});res.end(await readFile(new URL('../simulator/'+file,import.meta.url)));
});
await new Promise(resolve=>server.listen(0,'127.0.0.1',resolve));
const local='http://127.0.0.1:'+server.address().port,errors=[];
try{
 await fixture.prepareFixtureListing();
 browser=await chromium.launch({headless:true,...(process.env.BZS_CHROMIUM_PATH?{executablePath:process.env.BZS_CHROMIUM_PATH}:{})});page=await browser.newPage({viewport:{width:1280,height:900}});
 page.on('pageerror',e=>errors.push(e.message));
 await page.route(ORIGIN+'/**',async route=>{
  const request=route.request();
  const headers={'access-control-allow-origin':local,'access-control-allow-headers':'authorization, apikey, content-type','access-control-allow-methods':'POST,OPTIONS','content-type':'application/json'};
  if(request.method()==='OPTIONS')return route.fulfill({status:204,headers});
  const response=await fixture.transport(request.url(),{method:request.method(),headers:request.headers(),body:request.postData()});
  return route.fulfill({status:response.status,headers,body:await response.text()});
 });
 const button=name=>page.getByRole('button',{name,exact:true});
 const idle=()=>page.waitForFunction(()=>!document.querySelector('#refresh').disabled);
 async function click(name,pattern=/Server accepted/){
  await button(name).click();await idle();
  assert.match(await page.locator('#result').textContent(),pattern);
 }
 async function refresh(){await page.locator('#refresh').click();await idle();}
 async function tab(name){await button(name).click();}
 const product=()=>fixture.seller("SELECT bzs_get_product('sim-pot') AS value");
 const orderById=id=>fixture.seller('SELECT bzs_get_order($1) AS value',[id]);
 const caseList=(id,kind)=>fixture.seller('SELECT bzs_seller_cases($1,$2) AS value',[id,kind]);
 const ticketList=()=>fixture.seller('SELECT bzs_support_list() AS value');
 await page.goto(local);
 await page.locator('#project').fill(ORIGIN);await page.locator('#pubkey').fill(PUBLIC_KEY);await page.locator('#email').fill(fixture.email);await page.locator('#password').fill(fixture.password);
 await page.locator('#confirm').check();await button('Connect to simulator').click();await page.locator('#workspace').waitFor({state:'visible'});await idle();
 assert.equal(await page.locator('#password').inputValue(),'');assert.equal(await page.locator('#createOrder').isDisabled(),true);
 await tab('Catalogue');await click('Accept listing');assert.equal((await product()).status,'SUBMISSION_ACCEPTED');
 await click('Make listing visible');assert.equal((await product()).status,'VISIBLE');
 await tab('Orders');await page.locator('#guidedQuantity').fill('21');assert.equal(await page.locator('#createOrder').isDisabled(),true);
 await page.locator('#guidedQuantity').fill('3');await click('Create test order',/Test order created/);
 const order=await page.locator('#guidedOrder').inputValue();assert.equal((await orderById(order)).state,'RESERVED');
 assert.equal((await product()).reserved,3);
 await tab('Returns & cancellations');await page.locator('#caseQuantity').fill('4');
 assert.equal(await button('Request cancellation').count(),0);
 await page.locator('#caseQuantity').fill('1');await click('Request cancellation');
 assert.equal((await caseList(order,'cancel'))[0].state,'REQUESTED');
 await click('Reject cancellation');assert.equal((await caseList(order,'cancel'))[0].state,'REJECTED');assert.equal((await product()).reserved,3);
 await page.locator('#guidedCase').selectOption('');await click('Request cancellation');await click('Confirm cancellation');
 assert.equal((await product()).reserved,2);assert.equal((await orderById(order)).cancellation_summary.active_units,2);
 const act=async(action)=>{
  const snapshot=await orderById(order);
  return fixture.seller('SELECT bzs_seller_order_action($1,$2,$3::jsonb) AS value',[order,'seller-'+action,JSON.stringify({expected_revision:snapshot.revision,action})]);
 };
 await tab('Orders');assert.equal(await button('Confirm pickup').count(),0);
 await act('accept');await refresh();await page.getByText(/mark this order as packed/).waitFor();
 await act('pack');await refresh();await click('Confirm pickup');await click('Mark delivered');
 assert.equal((await orderById(order)).state,'DELIVERED');assert.equal((await product()).on_hand,18);assert.equal((await product()).reserved,0);
 await tab('Returns & cancellations');await page.locator('#guidedCase').selectOption('');await click('Request return');await click('Reject return');
 await page.locator('#guidedCase').selectOption('');await click('Request return');await click('Mark return received');
 let ret=(await caseList(order,'return')).find(c=>c.state==='RECEIVED');assert.ok(ret);
 assert.equal(await button('Complete return').count(),0);
 await fixture.seller('SELECT bzs_seller_case_command($1,$2,$3,$4,$5::jsonb) AS value',[order,ret.case_id,'seller-inspect','return_inspect',JSON.stringify({expected_revision:ret.revision,lines:[{catalog_id:'sim-pot',sellable_quantity:0}]})]);
 await refresh();assert.equal(await page.locator('#guidedCase').inputValue(),ret.case_id);await click('Complete return');assert.equal((await product()).on_hand,18);
 assert.equal((await orderById(order)).return_summary.restocked_units,0);
 // Remaining delivered unit is sellable; repeat the independent case.
 await page.locator('#guidedCase').selectOption('');await click('Request return');await click('Mark return received');
 ret=(await caseList(order,'return')).find(c=>c.state==='RECEIVED');assert.ok(ret);
 await fixture.seller('SELECT bzs_seller_case_command($1,$2,$3,$4,$5::jsonb) AS value',[order,ret.case_id,'seller-inspect-sellable','return_inspect',JSON.stringify({expected_revision:ret.revision,lines:[{catalog_id:'sim-pot',sellable_quantity:1}]})]);
 await refresh();assert.equal(await page.locator('#guidedCase').inputValue(),ret.case_id);await click('Complete return');assert.equal((await product()).on_hand,19);assert.equal((await orderById(order)).return_summary.restocked_units,1);
 await tab('Statements & support');await click('Send matching statement');
 let statements=await fixture.seller('SELECT bzs_seller_statements($1) AS value',[order]);assert.equal(statements[0].expected_net_paise,0);assert.equal(statements[0].status,'PARTNER_REPORTED_MATCH');
 await click('Test discrepancy');statements=await fixture.seller('SELECT bzs_seller_statements($1) AS value',[order]);assert.equal(statements.length,2);assert.equal(statements[1].variance_paise,-100);assert.equal(statements[1].status,'PARTNER_REPORTED_MISMATCH');
 await click('Send matching statement');
 const ticket=await fixture.seller('SELECT bzs_support_open($1,$2::jsonb) AS value',['seller-ticket',JSON.stringify({category:'pickup',summary:'Synthetic support scenario',order_id:order})]);
 await refresh();await page.locator('#guidedSupport').selectOption(ticket.case_id);await click('Acknowledge ticket');await click('Propose resolution');
 let current=(await ticketList())[0];assert.equal(current.state,'PROPOSED');
 await fixture.seller('SELECT bzs_support_action($1,$2,$3::jsonb) AS value',[ticket.case_id,'seller-ticket-close',JSON.stringify({expected_revision:current.revision,action:'accept_resolution'})]);
 await refresh();assert.equal((await ticketList())[0].state,'CLOSED');
 await tab('Orders');await page.locator('#guidedQuantity').fill('1');await click('Create test order',/Test order created/);
 const second=await page.locator('#guidedOrder').inputValue();await tab('Returns & cancellations');await page.locator('#guidedCase').selectOption('');await click('Request cancellation');await click('Confirm cancellation');
 assert.equal((await orderById(second)).state,'CANCELLED');assert.equal((await product()).reserved,0);
 const p=await product();await fixture.seller("SELECT bzs_visibility_request('sim-pot','seller-unlist',$1::jsonb) AS value",[JSON.stringify({expected_revision:p.revision,visible:false})]);
 await refresh();await tab('Catalogue');await click('Confirm removal');assert.equal((await product()).status,'UNLISTED');
 await tab('Orders');assert.equal(await page.locator('#createOrder').isDisabled(),true);
 await page.locator('#seller').selectOption('sim-textile');await idle();assert.equal(await page.locator('#orderCount').textContent(),'0');
 await assert.rejects(fixture.seller('SELECT bzs_get_order($1) AS value',[order],S2),/ORDER_NOT_FOUND/);
 await page.locator('#guidedQuantity').fill('1');await click('Create test order',/Test order created/);
 // Preserve exact last command through response loss and replay.
 await page.locator('#advanced summary').click();await page.locator('#drop').check();await page.locator('#send').click();await idle();
 assert.match(await page.locator('#result').textContent(),/Simulated acknowledgment loss/);
 await page.locator('#replay').click();await idle();assert.match(await page.locator('#result').textContent(),/Server accepted/);
 assert.equal((await fixture.seller("SELECT bzs_get_product('sim-scarf') AS value",[],S2)).reserved,1);
 await page.locator('#logout').click();await page.locator('#login').waitFor({state:'visible'});assert.deepEqual(errors,[]);
 console.log('PASS: real SQL-backed Chromium simulation: publication, stock guard, partial cancel reject/confirm, seller accept/pack, handoff/delivery, return reject/damaged/sellable, adjusted settlement match/mismatch/correction, support closure, full cancel, unlisting, tenant isolation, ACK loss/replay and logout.');
}catch(e){
 if(page)console.error('UI state:',JSON.stringify({result:await page.locator('#result').textContent().catch(()=>null),status:await page.locator('#status').textContent().catch(()=>null),calls:fixture.calls.slice(-12),errors}));
 throw e;
}finally{if(browser)await browser.close();await new Promise(resolve=>server.close(resolve));await fixture.close();}
