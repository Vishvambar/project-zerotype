'use strict';
// Non-deployable, synthetic reference/readiness checklist only.
// No invoice generation, tax arithmetic, legal or payment outcome.
const VERSION='DOCUMENT_REFERENCE_PILOT_2027-01-02_V1';
const evidence=['confirmed','unknown','mismatch','missing','not_applicable','pending',null];
const routes=['regular','composition','enrolled_unregistered','unknown',null];
const kinds=['tax_invoice_ref','bill_of_supply_ref','commercial_bill_ref','gst_credit_note_ref','gst_debit_note_ref','commercial_adjustment_ref','refund_voucher_ref','advance_receipt_voucher_ref','none','unknown',null];
const schema={
 synthetic:[true],policyVersion:[VERSION,'unknown',null],scope:['ordinary_single_order_goods','mixed_or_special',null],
 event:['sale_record','return_completed','return_pending','price_correction','cancellation_before_supply','cancellation_after_issue','unknown',null],
 routeAtSupply:routes,currentRoute:routes,historicalRouteReview:evidence,routeChangeReview:evidence,routeEvidenceCurrent:evidence,
 classification:['taxable','exempt','composition_goods','unregistered_goods','unknown',null],classificationReview:evidence,
 docKind:kinds,issuerAuthority:evidence,documentReference:evidence,fieldReview:evidence,historicalOrderBinding:evidence,
 buyerTaxTreatment:['authority_reviewed','no_seller_gst','separately_collected','unknown',null],
 originalKind:kinds,originalReference:evidence,caseEvidence:evidence,correctionReview:evidence,
 adjustmentTaxTreatment:['authority_reviewed','no_tax_adjustment_claimed','not_applicable','unknown',null],
 statementStatus:['not_yet_available','reported_match','reported_mismatch','missing','unknown',null],
 statementOrderBinding:evidence,statementFreshness:['current','stale','unknown','not_applicable',null]
};
function assertFixture(row){
 if(!row||typeof row!=='object'||Array.isArray(row)||
    Object.keys(row).sort().join('|')!==Object.keys(schema).sort().join('|')||
    Object.keys(schema).some(k=>!schema[k].includes(row[k])))
   throw new TypeError('Expected exact synthetic fixture-only input');
}
function evaluate(row){
 assertFixture(row);
 const reasons=[];
 const add=(ok,reason)=>{if(!ok) reasons.push(reason);};
 const result=reconciliation=>({
   policyVersion:VERSION,scope:'synthetic_reference_readiness_only',
   evidenceStatus:reasons.length?'DOCUMENT_REFERENCE_NEEDS_REVIEW':'REFERENCE_MARKERS_COMPLETE_AUTHORITY_REVIEW_REQUIRED',
   documentReasons:reasons,reconciliationStatus:reconciliation,
   actualInvoiceIssued:false,actualLegalDocumentValidity:null,taxOutcome:null,
   taxAdjustmentExecuted:false,settlementVerified:false,refundExecuted:false,
   prerequisites:['actual supplier/authorized issuer record','CA and partner current legal/contractual review','actual document references and case evidence','independent bank and statutory reporting evidence as applicable']
 });
 if(row.policyVersion!==VERSION){
   reasons.push('POLICY_VERSION_NOT_COVERED');return result('STATEMENT_REVIEW_REQUIRED');
 }
 add(row.scope==='ordinary_single_order_goods','OUTSIDE_PILOT_SCOPE');
 add(row.historicalRouteReview==='confirmed','HISTORICAL_ROUTE_NOT_CONFIRMED');
 add(row.routeEvidenceCurrent==='confirmed'&&['regular','composition','enrolled_unregistered'].includes(row.currentRoute),
   'CURRENT_ROUTE_STATUS_REVIEW_REQUIRED');
 if(row.currentRoute!==row.routeAtSupply)
   add(row.routeChangeReview==='confirmed','ROUTE_CHANGED_REVIEW_REQUIRED');
 add(row.classificationReview==='confirmed','CLASSIFICATION_NOT_CONFIRMED');
 add(row.issuerAuthority==='confirmed','ISSUER_AUTHORITY_NOT_CONFIRMED');
 add(row.documentReference==='confirmed','DOCUMENT_REFERENCE_NOT_CONFIRMED');
 add(row.fieldReview==='confirmed','DOCUMENT_FIELD_REVIEW_NOT_CONFIRMED');
 add(row.historicalOrderBinding==='confirmed','HISTORICAL_ORDER_BINDING_NOT_CONFIRMED');
 // Cross-check an externally selected reference type, never select or issue a document.
 const expected={
   regular:{taxable:'tax_invoice_ref',exempt:'bill_of_supply_ref'},
   composition:{composition_goods:'bill_of_supply_ref'},
   enrolled_unregistered:{unregistered_goods:'commercial_bill_ref'}
 };
 const historicKind=expected[row.routeAtSupply]?.[row.classification];
 if(row.event==='sale_record'){
   add(!!historicKind&&row.docKind===historicKind,'ROUTE_CLASSIFICATION_OR_DOCUMENT_MISMATCH');
   // An original document reference belongs to correction/reference review,
   // not a second initial-sale record in this narrow fixture.
   add(row.originalKind==='none'&&row.originalReference==='not_applicable','SALE_REFERENCE_CONTEXT_CONFLICT');
 }else if(['return_completed','return_pending','price_correction','cancellation_before_supply','cancellation_after_issue'].includes(row.event)){
   add(row.originalReference==='confirmed','ORIGINAL_DOCUMENT_REFERENCE_NOT_CONFIRMED');
   if(['return_completed','return_pending'].includes(row.event)){
     add(row.event==='return_completed'&&row.caseEvidence==='confirmed','RETURN_CASE_NOT_CONFIRMED');
   }else{
     add(row.caseEvidence==='confirmed','CORRECTION_EVENT_EVIDENCE_NOT_CONFIRMED');
   }
   add(row.correctionReview==='confirmed','CORRECTION_AUTHORITY_NOT_CONFIRMED');
   if(row.docKind==='refund_voucher_ref'){
     // Narrow ordinary registered-seller pre-supply cancellation reference.
     // Actual section 31/Rule 51 applicability remains externally reviewed.
     add(row.event==='cancellation_before_supply'&&row.routeAtSupply==='regular'&&
        row.originalKind==='advance_receipt_voucher_ref',
        'REFUND_VOUCHER_ORIGINAL_CONTEXT_UNCONFIRMED');
     add(row.adjustmentTaxTreatment==='authority_reviewed','CORRECTION_TAX_TREATMENT_NOT_REVIEWED');
   }else{
     add(!!historicKind&&row.originalKind===historicKind,'ORIGINAL_DOCUMENT_ROUTE_MISMATCH');
     if(row.docKind==='gst_credit_note_ref'||row.docKind==='gst_debit_note_ref'){
       // Single original taxable order only; not a universal interpretation
       // of section 34 or Rule 53, nor a finding on actual liability.
       add(row.routeAtSupply==='regular'&&row.classification==='taxable'&&row.originalKind==='tax_invoice_ref',
           'GST_ADJUSTMENT_OUTSIDE_PILOT_SCOPE');
       add(row.adjustmentTaxTreatment==='authority_reviewed','CORRECTION_TAX_TREATMENT_NOT_REVIEWED');
     }else if(row.docKind==='commercial_adjustment_ref'){
       add(row.adjustmentTaxTreatment==='no_tax_adjustment_claimed','COMMERCIAL_ADJUSTMENT_TAX_CLAIM_UNRESOLVED');
     }else{
       reasons.push('CORRECTION_DOCUMENT_TYPE_NOT_COVERED');
     }
   }
 }else{
   reasons.push('EVENT_CONTEXT_NOT_CONFIRMED');
 }
 if(historicKind==='bill_of_supply_ref'||historicKind==='commercial_bill_ref'){
   add(row.buyerTaxTreatment==='no_seller_gst','NON_COLLECTION_EVIDENCE_MISSING_OR_CONFLICT');
 }else if(historicKind==='tax_invoice_ref'){
   add(row.buyerTaxTreatment==='authority_reviewed','BUYER_TAX_TREATMENT_NOT_REVIEWED');
 }
 // Statement report is a separate evidence stream, not an invoice or bank proof.
 // Invoice may precede delivery and statement report; absence at that time is normal.
 let status='STATEMENT_REVIEW_REQUIRED';
 if(row.statementStatus==='not_yet_available'&&row.statementOrderBinding==='not_applicable'&&row.statementFreshness==='not_applicable') status='NO_STATEMENT_YET';
 else if(row.statementOrderBinding==='confirmed'&&row.statementFreshness==='current'){
   if(row.statementStatus==='reported_match')status='PARTNER_REPORTED_MATCH_NOT_BANK_PROOF';
   else if(row.statementStatus==='reported_mismatch')status='PARTNER_REPORTED_MISMATCH_NEEDS_REVIEW';
 }
 return result(status);
}
module.exports={evaluate,VERSION};
if(require.main===module){
 const rows=[...require('./seller-document-fixtures.json').cases,...require('./seller-document-challenge.json').cases];
 console.log(JSON.stringify({scope:'fixture_only',cases:rows.map(({id,input})=>({id,...evaluate(input)}))},null,2));
}
