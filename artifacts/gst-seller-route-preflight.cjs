'use strict';
// Non-deployable fixture-only GST seller route decision checklist.
// No actual seller IDs, tax computation, verification, network, API or publication.
const POLICY_VERSION='GST_GOODS_PILOT_FIXTURE_2027-01-02_V1';
const SOURCES=Object.freeze({
 regular:'CGST Act 2017 sections 22,24,25; IGST Act sections 7,8,10',
 composition:'CGST Act 2017 section 10; Notification 36/2023-Central Tax, 4 Aug 2023, effective 1 Oct 2023',
 enrolled_unregistered:'Notifications 34/2023-Central Tax, 31 Jul 2023 and 37/2023-Central Tax, 4 Aug 2023, effective 1 Oct 2023',
 placeOfSupply:'IGST Act 2017 sections 7,8,10 incl. 10(1)(ca)'
});
const states=['MH','GJ','KA',null]; // only illustrative fixture state labels, NOT a complete national enum
const evidence=['confirmed','unknown','contradiction',null];
const schema={
 synthetic:[true], policyVersion:[POLICY_VERSION,'unknown',null],
 kind:['ordinary_domestic_goods','special_or_unknown',null],
 route:['regular','composition','enrolled_unregistered','unknown',null],
 registration:['active_regular','active_composition','unregistered_confirmed','inactive','unknown',null],
 enrollment:['current_confirmed','missing','historical','unknown','not_applicable',null],
 routeReview:evidence, evidenceFresh:[true,false,null],
 partnerRoute:['confirmed_supported','unsupported','unknown','contradiction',null],
 partnerTerms:evidence, partnerServiceability:evidence,
 supplierState:states,pickupState:states,taxState:states,destinationState:states,placeOfSupplyState:states,
 placeOfSupplyReview:evidence, taxHandling:evidence,
 buyerTaxCollection:['partner_reviewed','not_collected_separately','collected_separately','unknown',null],
 panValidation:[...evidence,'not_applicable'],
 currentYearTurnover:['within_applicable_threshold_confirmed','above','unknown','not_applicable',null],
 priorYearTurnover:['within_applicable_threshold_confirmed','above','unknown','not_applicable',null],
 oneEcommerceState:[...evidence,'multiple','not_applicable'],
 noInterstateOutwardGoods:[...evidence,'not_applicable']
};
function checkFixture(input){
 if(!input || typeof input!=='object' || Array.isArray(input) ||
    Object.keys(input).sort().join('|')!==Object.keys(schema).sort().join('|') ||
    Object.keys(schema).some(key=>!schema[key].includes(input[key])))
   throw new TypeError('Expected exact synthetic fixture fields only');
}
function evaluate(input){
 checkFixture(input);
 const reasons=[];
 const add=(condition,reason)=>{ if(!condition)reasons.push(reason); };
 const report=()=>({
   policyVersion:POLICY_VERSION, sources:SOURCES, scope:'synthetic_ordinary_goods_review_checklist_only',
   draftAllowed:true,
   reviewStatus:reasons.length?'DRAFT_ONLY_NEEDS_REVIEW':'FIXTURE_CONDITIONS_SATISFIED_PARTNER_REVIEW_REQUIRED',
   reasonCodes:reasons,
   actualLegalEligibility:null, publishReady:false, taxRate:null,
   neededBeyondThisChecklist:['CA-confirmed current law and seller route','actual partner onboarding and serviceability decision','product/label/tax treatment and contractual review']
 });
 if(input.policyVersion!==POLICY_VERSION){
   reasons.push('POLICY_VERSION_NOT_COVERED'); return report();
 }
 add(input.kind==='ordinary_domestic_goods','OUTSIDE_ORDINARY_DOMESTIC_GOODS_SCOPE');
 add(input.routeReview==='confirmed','CA_PARTNER_ROUTE_REVIEW_NOT_CONFIRMED');
 add(input.evidenceFresh===true,'EVIDENCE_NOT_CURRENT');
 add(input.partnerRoute==='confirmed_supported','PARTNER_ROUTE_NOT_CONFIRMED');
 add(input.partnerTerms==='confirmed','PARTNER_TERMS_NOT_CONFIRMED');
 add(input.partnerServiceability==='confirmed','PARTNER_SERVICEABILITY_NOT_CONFIRMED');
 add(input.taxHandling==='confirmed','PARTNER_TAX_HANDLING_NOT_CONFIRMED');
 for(const [field,reason] of [
  ['supplierState','SUPPLIER_STATE_UNKNOWN'],['pickupState','PICKUP_STATE_UNKNOWN'],
  ['taxState','TAX_STATE_UNKNOWN'],['destinationState','DESTINATION_STATE_UNKNOWN'],
  ['placeOfSupplyState','PLACE_OF_SUPPLY_STATE_UNKNOWN']
 ]) add(input[field]!==null,reason);
 // This simplified pilot requires a verified single supply location aligned with
 // the registered or enrolled state. A mismatch is a review issue, not a
 // determination that a multi-state regular taxpayer is unlawful.
 if(input.supplierState!==null && input.pickupState!==null && input.taxState!==null)
   add(input.supplierState===input.pickupState && input.supplierState===input.taxState,
    'SUPPLIER_PICKUP_TAX_STATE_MISMATCH');
 // Never derive legal place of supply solely from PIN, home state or destination.
 add(input.placeOfSupplyReview==='confirmed','PLACE_OF_SUPPLY_NOT_CONFIRMED');
 const routes={regular:'active_regular',composition:'active_composition',enrolled_unregistered:'unregistered_confirmed'};
 if(!Object.hasOwn(routes,input.route)){
   reasons.push('DECLARED_ROUTE_UNKNOWN'); return report();
 }
 add(input.registration===routes[input.route],'REGISTRATION_ROUTE_MISMATCH');
 // Effective registration and a purported current 34/2023 enrollment cannot
 // both be current. Historical enrollment is not itself a contradiction.
 if(input.route!== 'enrolled_unregistered' && input.enrollment==='current_confirmed')
   reasons.push('ACTIVE_REGISTRATION_ENROLLMENT_CONFLICT');
 if(input.route==='composition'||input.route==='enrolled_unregistered'){
   add(input.noInterstateOutwardGoods==='confirmed','INTERSTATE_GOODS_DECLARATION_NOT_CONFIRMED');
   // Conservative pilot serviceability policy in addition to independently
   // reviewed place of supply; no simplistic legal determination by address.
   if(input.supplierState!==null && input.destinationState!==null)
     add(input.destinationState===input.supplierState,'RESTRICTED_ROUTE_CROSS_STATE_DESTINATION');
   if(input.supplierState!==null && input.placeOfSupplyState!==null)
     add(input.placeOfSupplyState===input.supplierState,'RESTRICTED_ROUTE_CROSS_STATE_PLACE_OF_SUPPLY');
   add(input.buyerTaxCollection==='not_collected_separately','RESTRICTED_ROUTE_BUYER_TAX_UNRESOLVED');
 }
 if(input.route==='enrolled_unregistered'){
    add(input.enrollment==='current_confirmed','ENROLLMENT_NOT_CURRENT');
    add(input.panValidation==='confirmed','PAN_VALIDATION_NOT_CONFIRMED');
    add(input.currentYearTurnover==='within_applicable_threshold_confirmed','CURRENT_YEAR_THRESHOLD_NOT_CONFIRMED');
    add(input.priorYearTurnover==='within_applicable_threshold_confirmed','PRIOR_YEAR_THRESHOLD_NOT_CONFIRMED');
    add(input.oneEcommerceState==='confirmed','ONE_ECOMMERCE_STATE_NOT_CONFIRMED');
 }
 return report();
}
module.exports={evaluate,POLICY_VERSION};
if(require.main===module){
 const rows=[...require('./gst-seller-route-fixtures.json').cases,...require('./gst-seller-route-challenge.json').cases];
 const report=rows.map(({id,input})=>({id,...evaluate(input)}));
 console.log(JSON.stringify({scope:'fixture_only',cases:report},null,2));
}
