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
await page.getByText('Fixture clay pot',{exact:true}).waitFor();assert.equal(await page.locator('#password').inputValue(),'');assert.equal(await page.locator('#pubkey').inputValue(),'');
await page.locator('#productChoice').selectOption('pot');await page.locator('#prepare').click();assert.match(await page.locator('#body').inputValue(),/sim-order/);
await page.locator('#drop').check();await page.locator('#send').click();await page.getByText(/Simulated acknowledgment loss/).waitFor();
await page.locator('#replay').click();await page.getByText(/Server accepted/).waitFor();assert.equal(calls,2);
await page.waitForFunction(()=>document.querySelector('#orderCount').textContent==='1');
assert.equal(await page.locator('#orderCount').textContent(),'1');
await page.locator('#seller').selectOption('sim-textile');await page.waitForFunction(()=>document.querySelector('#orderCount').textContent==='0');assert.equal(await page.locator('#replay').isDisabled(),true);
await page.locator('#logout').click();await page.locator('#login').waitFor({state:'visible'});assert.deepEqual(errs,[]);
console.log('PASS: browser login, live catalogue display, scenario creation, acknowledgement loss, exact replay, tenant selection and logout');

}catch(err){if(page){console.error('Simulator UI diagnostics:',JSON.stringify({status:await page.locator('#status').textContent().catch(()=>null),result:await page.locator('#result').textContent().catch(()=>null),errs,routes,consoleErrors}));}throw err;}finally{if(browser)await browser.close();server.close();}
})().catch(e=>{console.error(e);process.exitCode=1;});
