'use strict';
const {test}=require('node:test'),assert=require('node:assert/strict'),fs=require('node:fs'),path=require('node:path'),crypto=require('node:crypto');
const {evaluate,VERSION}=require('./seller-document-preflight.cjs');
const bytes=fs.readFileSync(path.join(__dirname,'seller-document-fixtures.json'));
assert.equal(crypto.createHash('sha256').update(bytes).digest('hex'),'a2fd426dfe60fc4519a6d1bcc7f14e7991721edd5593c977eae4ff660794170f');
const panel=JSON.parse(bytes);assert.equal(panel.policyVersion,VERSION);
const challengeBytes=fs.readFileSync(path.join(__dirname,'seller-document-challenge.json'));
assert.equal(crypto.createHash('sha256').update(challengeBytes).digest('hex'),'2b13b9ae543d8b80b192db762069db55a1b7d51446c1be73a27d653671ec84d6');
for(const row of [...panel.cases,...JSON.parse(challengeBytes).cases])test(row.id,()=>{
 const out=evaluate(row.input);
 assert.deepEqual([...out.documentReasons].sort(),[...row.expectedDocumentReasons].sort());
 assert.equal(out.reconciliationStatus,row.expectedReconciliation);
 assert.equal(out.evidenceStatus,row.expectedDocumentReasons.length?'DOCUMENT_REFERENCE_NEEDS_REVIEW':'REFERENCE_MARKERS_COMPLETE_AUTHORITY_REVIEW_REQUIRED');
 assert.equal(out.actualInvoiceIssued,false);
 assert.equal(out.actualLegalDocumentValidity,null);
 assert.equal(out.taxOutcome,null);
 assert.equal(out.taxAdjustmentExecuted,false);
 assert.equal(out.refundExecuted,false);
 assert.equal(out.settlementVerified,false);
});
test('reject nonfixture inputs, arbitrary document data and unsupported values',()=>{
 const base=panel.cases[0].input;
 for(const row of [{...base,synthetic:false},{...base,extra:'fixture-only'},{...base,docKind:'arbitrary_doc'},null,[]])
  assert.throws(()=>evaluate(row),TypeError);
});
