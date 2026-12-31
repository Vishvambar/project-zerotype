const {chromium}=require('playwright');
const {createServer}=require('http');const fs=require('fs');const path=require('path');const assert=require('assert/strict');
(async()=>{
const root=path.resolve(__dirname,'../simulator');
const server=createServer((req,res)=>{
 const p=path.join(root,req.url==='/'?'index.html':req.url.slice(1));const ext=path.extname(p);
 const type={'.html':'text/html','.css':'text/css','.mjs':'text/javascript'}[ext];
 if(!type||!p.startsWith(root+'/')){res.writeHead(404);res.end();return;}
 res.setHeader('Content-Type',type);res.end(fs.readFileSync(p));
});
await new Promise(r=>server.listen(0,'127.0.0.1',r));
const origin='http://127.0.0.1:'+server.address().port;
let browser,page;const errs=[],routes=[],consoleErrors=[];
try{
browser=await chromium.launch({headless:true});
page=await browser.newPage({viewport:{width:1280,height:900}});
page.on('pageerror',e=>errs.push(e.message));page.on('console',msg=>{if(msg.type()==='error')consoleErrors.push(msg.text());});
const scope={mode:'SYNTHETIC_ONLY',partner_id:'sim-market',sellers:['sim-clay','sim-textile']};
let calls=0,order=null,prior=null;
await page.route('https://stagingfixture.supabase.co/**',async route=>{
 const req=route.request();routes.push(req.method()+' '+new URL(req.url()).pathname);const h={'access-control-allow-origin':origin,'access-control-allow-headers':'authorization, apikey, content-type','access-control-allow-methods':'POST,OPTIONS','content-type':'application/json'};
 if(req.method()==='OPTIONS')return route.fulfill({status:204,headers:h});
 const b=req.postDataJSON(),url=req.url();let data;
 if(url.includes('/token?'))data={access_token:'synthetic-token',token_type:'bearer'};
 else if(url.endsWith('bzs_simulator_scope'))data=scope;
 else if(url.includes('/logout?'))return route.fulfill({status:204,headers:h});
 else if(url.endsWith('bzs_simulator_action')){
 if(b.p_action==='catalogue')data={records:b.p_seller==='sim-clay'?[{catalog_id:'pot',name:'Fixture clay pot',status:'VISIBLE',unit_price_paise:15025,available:order?4:5,reserved:order?1:0,revision:1}]:[]};
 else if(b.p_action==='orders')data={records:order&&b.p_seller==='sim-clay'?[order]:[]};
 else if(b.p_action==='order')data=order;
 else if(['returns','cancellations','statements'].includes(b.p_action))data=[];
 else if(b.p_action==='order_event'){
  assert.equal(b.p_target,order.order_id);assert.equal(b.p_body.expected_revision,order.revision);
  assert.equal(b.p_body.event,order.state==='PACKED'?'handoff':'deliver');
  order={...order,state:b.p_body.event==='handoff'?'HANDED_OVER':'DELIVERED',revision:order.revision+1};data=order;
 }
 else if(b.p_action==='events')data={items:[]};
 else if(b.p_action==='support')data=[];
 else if(b.p_action==='operations')data={pending_event_count:0,reservation_mismatch_count:0};
 else if(b.p_action==='reserve'){
 calls++;if(prior)assert.deepEqual(b,prior);else{prior=b;order={order_id:b.p_body.order_id,state:'RESERVED',revision:1,merchandise_total_paise:15025,lines:b.p_body.lines};}data=order;
 }else throw Error(b.p_action);
 }else throw Error(url);
 return route.fulfill({status:200,headers:h,body:JSON.stringify(data)});
});
await page.goto(origin);
await page.locator('#project').fill('https://stagingfixture.supabase.co');await page.locator('#pubkey').fill('sb_publishable_fixturekey123');await page.locator('#email').fill('fixture@example.invalid');await page.locator('#password').fill('fiction');await page.locator('#confirm').check();await page.getByRole('button',{name:'Connect to simulator'}).click();
await page.locator('#guidedProduct').waitFor();await page.waitForFunction(()=>document.querySelector('#guidedProduct').value==='pot');
assert.equal(await page.locator('#password').inputValue(),'');assert.equal(await page.locator('#pubkey').inputValue(),'');
assert.equal(await page.locator('#body').isVisible(),false);
assert.match(await page.locator('#productSummary').textContent(),/₹150.25 each · 5 available/);
await page.locator('#guidedQuantity').fill('6');assert.equal(await page.locator('#createOrder').isDisabled(),true);
await page.locator('#guidedQuantity').fill('1');await page.locator('#createOrder').click();
await page.getByText(/Test order created/).waitFor();
await page.waitForFunction(()=>document.querySelector('#orderGuide').textContent.includes('accept this order'));
assert.equal(calls,1);assert.equal(await page.locator('#orderCount').textContent(),'1');
assert.equal(await page.getByRole('button',{name:'Confirm pickup'}).count(),0);
assert.equal(await page.locator('#timeline [aria-current=step]').textContent(),'Reserved');
await page.locator('#advanced summary').click();
assert.equal(await page.locator('#body').isVisible(),true);
assert.match(await page.locator('#body').inputValue(),/sim-order/);
// Advanced loss and exact replay are still supported, but never required for guided flow.
await page.locator('#drop').check();await page.locator('#send').click();await page.getByText(/Simulated acknowledgment loss/).waitFor();
await page.locator('#replay').click();await page.getByText(/Server accepted/).waitFor();assert.equal(calls,3);
await page.locator('#advanced summary').click();
order={...order,state:'ACCEPTED',revision:2};
await page.locator('#refreshOrder').click();await page.getByText(/mark this order as packed/).waitFor();
order={...order,state:'PACKED',revision:3};
await page.locator('#refreshOrder').click();await page.getByRole('button',{name:'Confirm pickup'}).click();await page.getByRole('button',{name:'Mark delivered'}).click();
await page.getByText(/Delivery is complete/).waitFor();
assert.equal(await page.locator('#timeline [aria-current=step]').textContent(),'Delivered');
await page.getByRole('button',{name:'Returns & cancellations',exact:true}).click();
await page.getByRole('button',{name:'Request return',exact:true}).waitFor();
await page.getByRole('button',{name:'Statements & support',exact:true}).click();
await page.getByRole('button',{name:'Send matching statement',exact:true}).waitFor();
await page.getByRole('button',{name:'Orders',exact:true}).click();
await page.locator('#seller').selectOption('sim-textile');await page.waitForFunction(()=>document.querySelector('#orderCount').textContent==='0');assert.equal(await page.locator('#guidedReplay').isDisabled(),true);
assert.equal(await page.locator('#createOrder').isDisabled(),true);
await page.locator('#logout').click();await page.locator('#login').waitFor({state:'visible'});assert.deepEqual(errs,[]);
console.log('PASS: browser login, live catalogue display, one-click guided order, stock guard, seller handoff guidance, delivery, return/statement readiness, advanced exact replay, tenant selection and logout');

}catch(err){if(page){console.error('Simulator UI diagnostics:',JSON.stringify({status:await page.locator('#status').textContent().catch(()=>null),result:await page.locator('#result').textContent().catch(()=>null),errs,routes,consoleErrors}));}throw err;}finally{if(browser)await browser.close();server.close();}
})().catch(e=>{console.error(e);process.exitCode=1;});
