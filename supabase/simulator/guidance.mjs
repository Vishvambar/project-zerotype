// Presentation rules only: the server remains authoritative for every transition.
export const stages=['RESERVED','ACCEPTED','PACKED','HANDED_OVER','DELIVERED'];
export const readable=state=>String(state??'').toLowerCase().replaceAll('_',' ').replace(/^./,x=>x.toUpperCase());
const choice=(scenario,label,secondary=false)=>({scenario,label,secondary});
export function orderGuide(order,cases=[]){
 if(!order)return {message:'Create a test order or select an existing one.',actions:[]};
 const pending=order.cancel_requested||cases.some(c=>c.kind==='cancel'&&c.state==='REQUESTED')||order.cancellation_summary?.pending_units>0;
 if(pending)return {message:'A cancellation is pending. Resolve it in Returns & cancellations before continuing delivery.',actions:[]};
 switch(order.state){
  case 'RESERVED':return {message:'On your seller phone, open Orders and accept this order. Then refresh this panel.',actions:[]};
  case 'ACCEPTED':return {message:'On your seller phone, mark this order as packed. Then refresh this panel.',actions:[]};
  case 'PACKED':return {message:'The seller has packed the order. Now simulate the delivery partner collecting it.',actions:[choice('handoff','Confirm pickup')]};
  case 'HANDED_OVER':return {message:'The delivery partner has the parcel. Simulate successful delivery.',actions:[choice('deliver','Mark delivered')]};
  case 'DELIVERED':return {message:'Delivery is complete. You can now test a return or a synthetic settlement report.',actions:[]};
  default:return {message:'This order is '+readable(order.state)+'. Inspect its state before starting another scenario.',actions:[]};
 }
}
export function publicationGuide(event,product){
 if(!event)return {message:'Request publication or unlisting from the seller phone, then refresh.',actions:[]};
 if(event.kind==='UNLIST')return {message:'The seller requested removal from the marketplace.',actions:[choice('unlist','Confirm removal'),choice('reject_listing','Reject removal',true)]};
 if(event.kind!=='PUBLISH')return {message:'Choose a publication event.',actions:[]};
 if(!product)return {message:'The catalogue record is not in this page. Refresh or use Advanced tests to inspect.',actions:[]};
 return product.status==='SUBMISSION_ACCEPTED'
  ?{message:'The partner accepted the listing. Make it visible to test buyers.',actions:[choice('visible_listing','Make listing visible'),choice('reject_listing','Reject listing',true)]}
  :{message:'Test the partner accepting this listing, before making it visible.',actions:[choice('accept_listing','Accept listing'),choice('reject_listing','Reject listing',true)]};
}
export function caseGuide(order,c){
 if(!order)return {message:'Select an order in Orders first.',actions:[]};
 if(c?.kind==='cancel'&&c.state==='REQUESTED')return {message:'The buyer requested cancellation. Confirm or reject it as the partner.',actions:[choice('cancel_confirm','Confirm cancellation'),choice('cancel_reject','Reject cancellation',true)]};
 if(c?.kind==='return'){
  if(c.state==='REQUESTED')return {message:'The buyer requested a return. Confirm receipt or reject the request.',actions:[choice('return_received','Mark return received'),choice('return_reject','Reject return',true)]};
  if(c.state==='RECEIVED')return {message:'On the seller phone, inspect the returned units and enter the sellable quantity. Refresh when done.',actions:[]};
  if(c.state==='INSPECTED')return {message:'The seller inspected the returned items. Complete the return.',actions:[choice('return_complete','Complete return')]};
 }
 if(c)return {message:'This case is '+readable(c.state)+'. Choose New request to start a different case.',actions:[]};
 if(['RESERVED','ACCEPTED','PACKED'].includes(order.state)&&!order.cancel_requested)
  return {message:'Choose the order item and quantity to cancel.',actions:[choice('cancel_request','Request cancellation')]};
 if(order.state==='DELIVERED')return {message:'Choose the delivered item and quantity to return.',actions:[choice('return_request','Request return')]};
 return {message:'No new cancellation or return is available at this order stage.',actions:[]};
}
export function supportGuide(c){
 if(!c)return {message:'Open a support ticket on the seller phone, then refresh.',actions:[]};
 if(c.state==='OPEN')return {message:'The seller opened a ticket. Acknowledge it as the partner.',actions:[choice('support_ack','Acknowledge ticket')]};
 if(['IN_REVIEW','WAITING_SELLER'].includes(c.state))return {message:'Propose a synthetic resolution for the seller to review.',actions:[choice('support_propose','Propose resolution')]};
 if(c.state==='PROPOSED')return {message:'On the seller phone, accept or reject the proposed resolution. Refresh when done.',actions:[]};
 return {message:'This ticket is '+readable(c.state)+'.',actions:[]};
}
