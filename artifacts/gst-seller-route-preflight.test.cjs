'use strict';
const {test}=require('node:test');
const assert=require('node:assert/strict');
const fs=require('node:fs');
const path=require('node:path');
const crypto=require('node:crypto');
const {evaluate,POLICY_VERSION}=require('./gst-seller-route-preflight.cjs');
const bytes=fs.readFileSync(path.join(__dirname,'gst-seller-route-fixtures.json'));
assert.equal(crypto.createHash('sha256').update(bytes).digest('hex'), '734fcaf21cf1e760ae24024660b02b6f173e8ae35bcac355a55bc5943ecf580c');
const fixtures=JSON.parse(bytes);
assert.equal(fixtures.policyVersion,POLICY_VERSION);
const challengeBytes=fs.readFileSync(path.join(__dirname,'gst-seller-route-challenge.json'));
assert.equal(crypto.createHash('sha256').update(challengeBytes).digest('hex'), '3fa3ba3118748f5da81cd2259f07d734efc15524f8048327945cae829d214a93');
const rows=[...fixtures.cases,...JSON.parse(challengeBytes).cases];
for(const row of rows) test(row.id,()=>{
 const actual=evaluate(row.input);
 assert.equal(actual.reviewStatus,row.expected);
 assert.deepEqual([...actual.reasonCodes].sort(),[...row.expectedReasons].sort());
 assert.equal(actual.draftAllowed,true);
 assert.equal(actual.publishReady,false);
 assert.equal(actual.actualLegalEligibility,null);
 assert.equal(actual.taxRate,null);
});
test('fixture-only input rejects non-synthetic, extraneous and arbitrary values',()=>{
 const base=fixtures.cases[0].input;
 for(const input of [{...base,synthetic:false},{...base,unrecognizedField:'fixture-only'},
  {...base,destinationState:'NOT_A_FIXTURE_STATE'}, {...base,evidenceFresh:'true'}, null,[]])
  assert.throws(()=>evaluate(input),TypeError);
});
test('no output becomes legal or publish-ready when route markers pass',()=>{
 const passed=rows.filter(row=>row.expected==='FIXTURE_CONDITIONS_SATISFIED_PARTNER_REVIEW_REQUIRED');
 assert.equal(passed.length,5);
 for(const row of passed){
  const result=evaluate(row.input);
  assert.equal(result.publishReady,false);
  assert.equal(result.actualLegalEligibility,null);
  assert.ok(result.neededBeyondThisChecklist.length>=3);
 }
});
