import test from 'node:test';
import assert from 'node:assert/strict';
import {orderGuide,publicationGuide,caseGuide,supportGuide} from '../simulator/guidance.mjs';
const actions=g=>g.actions.map(x=>x.scenario);
test('order guidance never impersonates seller and blocks pending cancellation',()=>{
 assert.match(orderGuide({state:'RESERVED'}).message,/seller phone.*accept/);
 assert.match(orderGuide({state:'ACCEPTED'}).message,/seller phone.*packed/);
 assert.deepEqual(actions(orderGuide({state:'PACKED'})),['handoff']);
 assert.deepEqual(actions(orderGuide({state:'HANDED_OVER'})),['deliver']);
 assert.deepEqual(actions(orderGuide({state:'DELIVERED'})),[]);
 for(const pending of [{cancel_requested:true},{cancellation_summary:{pending_units:1}}])
  assert.deepEqual(actions(orderGuide({state:'PACKED',...pending})),[]);
 assert.deepEqual(actions(orderGuide({state:'PACKED'},[{kind:'cancel',state:'REQUESTED'}])),[]);
});
test('publication guidance follows acceptance, visibility and unlisting separately',()=>{
 const e={kind:'PUBLISH'};
 assert.deepEqual(actions(publicationGuide(e,{status:'SUBMISSION_PENDING'})),['accept_listing','reject_listing']);
 assert.deepEqual(actions(publicationGuide(e,{status:'SUBMISSION_ACCEPTED'})),['visible_listing','reject_listing']);
 assert.deepEqual(actions(publicationGuide({kind:'UNLIST'})),['unlist','reject_listing']);
 assert.deepEqual(actions(publicationGuide(e,null)),[]);
});
test('case guidance requires actual state and seller inspection',()=>{
 assert.deepEqual(actions(caseGuide({state:'PACKED'})),['cancel_request']);
 assert.deepEqual(actions(caseGuide({state:'HANDED_OVER'})),[]);
 assert.deepEqual(actions(caseGuide({state:'DELIVERED'})),['return_request']);
 assert.deepEqual(actions(caseGuide({state:'PACKED'},{kind:'cancel',state:'REQUESTED'})),['cancel_confirm','cancel_reject']);
 assert.deepEqual(actions(caseGuide({state:'DELIVERED'},{kind:'return',state:'REQUESTED'})),['return_received','return_reject']);
 assert.match(caseGuide({state:'DELIVERED'},{kind:'return',state:'RECEIVED'}).message,/seller phone.*inspect/);
 assert.deepEqual(actions(caseGuide({state:'DELIVERED'},{kind:'return',state:'RECEIVED'})),[]);
 assert.deepEqual(actions(caseGuide({state:'DELIVERED'},{kind:'return',state:'INSPECTED'})),['return_complete']);
});
test('support requires seller acceptance and does not close tickets as partner',()=>{
 assert.deepEqual(actions(supportGuide({state:'OPEN'})),['support_ack']);
 assert.deepEqual(actions(supportGuide({state:'IN_REVIEW'})),['support_propose']);
 assert.deepEqual(actions(supportGuide({state:'PROPOSED'})),[]);
 assert.match(supportGuide({state:'PROPOSED'}).message,/seller phone/);
});
