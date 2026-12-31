import {SimulatorClient,makeRequest,newId,raceRequests,WRITES} from './client.mjs';
const el=id=>document.getElementById(id);
const v=id=>el(id).value.trim();
const set=(id,value)=>{el(id).value=value??'';};
const text=(id,value)=>{el(id).textContent=String(value??'—');};
let client=null,last=null,busy=false,epoch=0;
let snapshot={products:[],orders:[],events:[],support:[],cases:[],statements:[],operations:{}};
const obj=(items,id,key)=>items.find(x=>x[key]===id);
const currency=paise=>Number.isSafeInteger(paise)?'₹'+(paise/100).toFixed(2):'—';
const pretty=x=>JSON.stringify(x,null,2);
const status=x=>text('status',x);
function selectOptions(id,items,key,label,previous=v(id)){
 const node=el(id),placeholder=document.createElement('option');
 placeholder.value='';placeholder.textContent='Select…';node.replaceChildren(placeholder);
 for(const item of items){const option=document.createElement('option');option.value=item[key];option.textContent=label(item);node.append(option);}
 if(items.some(x=>x[key]===previous))node.value=previous;
}
function renderRecords(id,records,description,selection,key){
 const container=el(id);container.replaceChildren();
 if(!records.length){const p=document.createElement('p');p.className='muted';p.textContent='No records yet.';container.append(p);}
 for(const item of records){
  const row=document.createElement('div');row.className='record';const info=document.createElement('div');
  const strong=document.createElement('strong');const small=document.createElement('small');const [title,detail]=description(item);strong.textContent=title;small.textContent=detail;info.append(strong,small);
  const b=document.createElement('button');b.className='secondary';b.textContent='Select';b.onclick=()=>{set(selection,item[key]);el(selection).dispatchEvent(new Event('change'));};row.append(info,b);container.append(row);
 }
}
function draw(){
 const s=snapshot;
 text('productCount',s.products.filter(x=>x.status==='VISIBLE').length);
 text('orderCount',s.orders.length);text('eventCount',s.operations.pending_event_count??s.events.length);text('issues',s.operations.reservation_mismatch_count??0);
 selectOptions('productChoice',s.products,'catalog_id',p=>p.name+' · '+p.status);
 selectOptions('orderChoice',s.orders,'order_id',o=>o.order_id+' · '+o.state);
 selectOptions('eventChoice',s.events,'event_id',e=>e.kind+' · '+e.entity_id);
 selectOptions('supportChoice',s.support,'case_id',c=>c.category+' · '+c.state);
 selectOptions('caseChoice',s.cases,'case_id',c=>c.kind+' · '+c.state+' · '+c.case_id);
 renderRecords('catalogue',s.products,p=>[p.name,p.status+' · '+currency(p.unit_price_paise)+' · Available '+p.available+' · Reserved '+p.reserved],'productChoice','catalog_id');
 renderRecords('orders',s.orders,o=>[o.order_id,o.state+' · rev '+o.revision+' · '+currency(o.merchandise_total_paise)],'orderChoice','order_id');
 renderRecords('events',s.events,o=>[o.kind,o.entity_id+' · '+o.state],'eventChoice','event_id');
 renderRecords('support',s.support,o=>[o.category,o.state+' · rev '+o.revision],'supportChoice','case_id');
 text('diagnostics',pretty({operations:s.operations,selected_order:obj(s.orders,v('orderChoice'),'order_id')??null,selected_order_cases:s.cases,statements:s.statements,page_limits:'100 records; earlier scenario orders remain in the audit'}));
}
async function read(action,target=null){
 const {data}=await client.execute(makeRequest(v('seller'),action,{target}));return data;
}
async function loadCaseData(){
 const order=v('orderChoice'),current=++epoch;
 if(!order){snapshot.cases=[];snapshot.statements=[];draw();return;}
 const [c,r,s,o]=await Promise.all([read('cancellations',order),read('returns',order),read('statements',order),read('order',order)]);
 if(current!==epoch||order!==v('orderChoice'))return;
 snapshot.cases=[...c.map(x=>({...x,kind:'cancel'})),...r.map(x=>({...x,kind:'return'}))];
 snapshot.statements=s;
 snapshot.orders=snapshot.orders.map(item=>item.order_id===o.order_id?o:item);draw();
}
async function refresh(){
 const seller=v('seller'),current=++epoch;
 if(!seller)return;
 const [p,o,e,s,ops]=await Promise.all([read('catalogue'),read('orders'),read('events'),read('support'),read('operations')]);
 if(current!==epoch||seller!==v('seller'))return;
 snapshot={products:p.records??[],orders:o.records??[],events:e.items??[],support:Array.isArray(s)?s:s.items??[],operations:ops,cases:[],statements:[]};draw();
 if(v('orderChoice'))await loadCaseData();
 status('Current fixture: '+seller+'. Refresh the phone app to see the same state.');
}
function resetSelections(){
 ++epoch;last=null;el('replay').disabled=true;
 for(const id of ['productChoice','orderChoice','eventChoice','supportChoice','caseChoice','target','caseId','key'])set(id,'');
 set('body','{}');text('output','');text('result','');
 snapshot={products:[],orders:[],events:[],support:[],cases:[],statements:[],operations:{}};draw();
}
async function run(fn){
 if(busy)return;busy=true;
 for(const id of ['send','prepare','refresh','fresh','logout','race'])el(id).disabled=true;
 el('seller').disabled=true;el('replay').disabled=true;
 try{await fn();}catch(e){status(e.message??'Operation failed.');}
 finally{busy=false;for(const id of ['send','prepare','refresh','fresh','logout','race'])el(id).disabled=false;el('seller').disabled=false;el('replay').disabled=!last;}
}
for(const name of WRITES){const op=document.createElement('option');op.value=name;op.textContent=name;el('action').append(op);}
el('loginForm').addEventListener('submit',async event=>{
 event.preventDefault();if(busy)return;
 const submit=event.target.querySelector('button');submit.disabled=true;busy=true;status('Verifying synthetic partner…');
 try{
  if(!el('confirm').checked)throw Error('Confirm isolated staging first.');
  client=new SimulatorClient(v('project'),v('pubkey'));
  const password=el('password').value;set('password','');
  const scope=await client.login(v('email'),password);
  el('login').hidden=true;el('workspace').hidden=false;set('pubkey','');set('email','');
  selectOptions('seller',scope.sellers.map(id=>({id})),'id',s=>s.id);set('seller',scope.sellers[0]);resetSelections();await refresh();
 }catch(e){status(e.message);if(client)await client.logout();client=null;el('login').hidden=false;el('workspace').hidden=true;}
 finally{busy=false;submit.disabled=false;}
});
el('seller').onchange=()=>run(async()=>{resetSelections();await refresh();});
el('refresh').onclick=()=>run(refresh);
el('orderChoice').onchange=()=>run(loadCaseData);
el('logout').onclick=()=>run(async()=>{await client.logout();client=null;resetSelections();el('workspace').hidden=true;el('login').hidden=false;status('Signed out.');});
el('fresh').onclick=()=>run(async()=>{last=null;set('key',newId('cmd'));set('target','');set('caseId','');set('body','{}');text('output','');text('result','New command ID. Previous records are retained. Use the app to adjust stock before another run.');});
function need(item,message){if(!item)throw Error(message);return item;}
function prepare(){
 const kind=v('preset'),p=obj(snapshot.products,v('productChoice'),'catalog_id'),o=obj(snapshot.orders,v('orderChoice'),'order_id'),e=obj(snapshot.events,v('eventChoice'),'event_id'),c=obj(snapshot.cases,v('caseChoice'),'case_id'),support=obj(snapshot.support,v('supportChoice'),'case_id');
 const qty=Number(v('quantity')),reason=v('reason')||'Synthetic test scenario';
 let action=kind,target=null,caseId=null,body={};
 if(kind==='reserve'){
  need(p,'Select a visible prepared product.');if(p.status!=='VISIBLE')throw Error('Product is not visible yet.');
  if(!Number.isSafeInteger(qty)||qty<1||qty>100)throw Error('Quantity must be 1–100.');
  body={order_id:newId('order'),lines:[{catalog_id:p.catalog_id,quantity:qty,unit_price_paise:p.unit_price_paise}]};
 }else if(['accept_listing','visible_listing','reject_listing','unlist'].includes(kind)){
  need(e,'Select the pending publication or unlist event.');action='visibility_result';target=e.entity_id;
  const isUnlist=e.kind==='UNLIST';if(kind==='unlist'&&!isUnlist||!['PUBLISH','UNLIST'].includes(e.kind)||['accept_listing','visible_listing'].includes(kind)&&isUnlist)throw Error('Choose the correct pending publication event.');
  body={event_id:e.event_id,visible:!isUnlist,outcome:({accept_listing:'ACCEPTED',visible_listing:'VISIBLE',reject_listing:'REJECTED',unlist:'UNLISTED'})[kind]};
  if(['ACCEPTED','VISIBLE'].includes(body.outcome)){const record=obj(snapshot.products,target,'catalog_id');body.external_id=record?.external_id??newId('listing');}
 }else if(['handoff','deliver'].includes(kind)){
  need(o,'Select an order.');action='order_event';target=o.order_id;body={expected_revision:o.revision,event:kind};
 }else if(['cancel_request','return_request'].includes(kind)){
  need(o,'Select an order.');const line=o.lines?.find(l=>l.catalog_id===p?.catalog_id)??o.lines?.[0];need(line,'Selected order has no lines.');
  if(!Number.isSafeInteger(qty)||qty<1||qty>100)throw Error('Quantity must be 1–100.');
  target=o.order_id;caseId=newId('case');body={expected_order_revision:o.revision,reason,lines:[{catalog_id:line.catalog_id,quantity:qty}]};
 }else if(['cancel_confirm','cancel_reject','return_received','return_complete','return_reject'].includes(kind)){
  need(o,'Select an order.');need(c,'Select a cancellation or return case.');target=o.order_id;caseId=c.case_id;
  if(kind.startsWith('cancel_')){if(c.kind!=='cancel')throw Error('Select a cancellation case.');action='cancel_resolve';body={expected_revision:c.revision,confirmed:kind==='cancel_confirm',reason};}
  else{if(c.kind!=='return')throw Error('Select a return case.');action='return_event';body={expected_revision:c.revision,event:kind.split('_')[1],...(kind==='return_reject'?{reason}:{})};}
 }else if(kind.startsWith('settlement_')){
  need(o,'Select a delivered order.');target=o.order_id;action='statement';
  const gross=o.merchandise_total_paise;const expected=Math.max(0,...snapshot.statements.map(s=>s.statement_revision));
  const lines=[{reference:newId('merch'),kind:'MERCHANDISE',amount_paise:gross}];
  const adjusted=o.cancellation_summary?.active_merchandise_total_paise??gross;
  if(adjusted!==gross)lines.push({reference:newId('cancel'),kind:'REVERSAL',amount_paise:adjusted-gross});
  const returned=snapshot.cases.filter(c=>c.kind==='return'&&c.state==='COMPLETED').flatMap(c=>c.lines??[]);
  const refund=returned.reduce((sum,l)=>sum+l.quantity*(o.lines?.find(x=>x.catalog_id===l.catalog_id)?.unit_price_paise??0),0);
  if(refund)lines.push({reference:newId('refund'),kind:'REFUND',amount_paise:-refund});
  const net=lines.reduce((sum,l)=>sum+l.amount_paise,0);
  body={statement_ref:newId('statement'),expected_statement_revision:expected,lines,reported_payout_paise:kind==='settlement_match'?net:net-100,payout_ref:newId('reported-payout')};
 }else if(['support_ack','support_propose'].includes(kind)){
  need(support,'Open a support case in the seller app and refresh.');action='support_action';target=support.case_id;body={expected_revision:support.revision,action:kind==='support_ack'?'acknowledge':'propose_resolution',...(kind==='support_propose'?{note:reason}:{})};
 }else if(kind==='ack_event'){need(e,'Select a non-publication event.');target=e.event_id;}
 set('action',action);set('target',target);set('caseId',caseId);set('key',newId('cmd'));set('body',pretty(body));text('result','Prepared only; nothing sent. Inspect or deliberately modify the request.');
}
el('prepare').onclick=()=>run(async()=>prepare());
async function execute(request,drop,delay=0){
 last=structuredClone(request);text('result',delay?'Simulating a delayed partner event…':'Sending synthetic event…');
 if(delay)await new Promise(resolve=>setTimeout(resolve,delay*1000));
 try{
  const outcome=await client.execute(request);
  if(drop){text('result','Simulated acknowledgment loss AFTER a successful server response. Replay the exact request to confirm idempotency.');text('output','Response intentionally hidden.');}
  else{text('result','Server accepted · measured round trip '+outcome.elapsed_ms+' ms. No real transaction.');text('output',pretty(outcome.data));}
 }catch(e){text('result','Rejected or unknown outcome: '+e.message+'. Replay exact request only when appropriate.');text('output','');}
 try{await refresh();}catch(e){status('Refresh failed: '+e.message);}
}
el('send').onclick=()=>run(async()=>{
 const request=makeRequest(v('seller'),v('action'),{target:v('target')||null,caseId:v('caseId')||null,key:v('key'),body:JSON.parse(v('body'))});
 const delay=Number(v('delay'));if(!Number.isFinite(delay)||delay<0||delay>30)throw Error('Delay must be 0–30 seconds.');
 await execute(request,el('drop').checked,delay);
});
el('replay').onclick=()=>run(async()=>{if(last&&last.p_seller===v('seller'))await execute(last,false);});

el('race').onclick=()=>run(async()=>{
 const chosen=v('productChoice');
 if(!chosen)throw Error('Choose a visible fixture product first.');
 const current=await read('catalogue'),product=obj(current.records??[],chosen,'catalog_id');
 const requests=raceRequests(v('seller'),product);
 if(!window.confirm('Simulate two buyers each requesting ALL '+product.available+' available units? One should be rejected. This reserves stock in the test app.'))return;
 last=null;text('result','Two synthetic buyers competing for fixture stock…');
 const results=await Promise.allSettled(requests.map(r=>client.execute(r)));
 const attempts=results.map((r,i)=>({order_id:requests[i].p_body.order_id,accepted:r.status==='fulfilled',...(r.status==='fulfilled'?{elapsed_ms:r.value.elapsed_ms,state:r.value.data.state}:{error:r.reason.message})}));
 const passed=attempts.filter(x=>x.accepted).length===1&&attempts.some(x=>!x.accepted&&x.error==='INSUFFICIENT_STOCK');
 text('result',passed?'PASS: exactly one order accepted and one denied for stock.':'Unexpected race outcome: review both responses and reservations.');
 text('output',pretty(attempts));await refresh();
});
