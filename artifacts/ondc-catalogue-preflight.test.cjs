'use strict';
const {test}=require('node:test'),assert=require('node:assert/strict');
const {preflight}=require('./ondc-catalogue-preflight.cjs');
const ev=(source,value,extra={})=>({source,state:'confirmed',value,...extra});
const S=(v,x={})=>ev('seller',v,x),P=v=>ev('partner',v),G=v=>ev('system',v);
const fixture=profile=>{
 const fashion=profile==='fashion';
 const record={domain:fashion?'ONDC:RET12':'ONDC:RET16',category:fashion?'Stoles and Scarves':'Home Decor',version:'1.2.0'};
 return {synthetic:true,record,
 seller:{category:S(record.domain+'|'+record.category),name:S('Synthetic item'),shortDescription:S('Short fixture words'),longDescription:S('Longer fixture words only.'),brand:S('Fictional sample brand'),colourHex:S('#123456'),colourName:S('Blue'),...(!fashion?{material:S('clay')}:{gender:S('fixture-confirmed gender'),size:S('fixture-confirmed size'),sizeChart:S('fixture-chart-present'),fabric:S('cotton')}),
 originCountry:S('IND'),pricePaise:S(fashion?39950:45000,{explicitConfirmation:true}),maximumPricePaise:S(49900),saleMeasure:S({unit:'unit',value:1}),maximumSaleQuantity:S(2)},
 partner:{originCountry:P('IND'),availabilityRule:P('99_0'),contractVersion:P('1.2.0'),...Object.fromEntries(['categoryAllowed','categoryAttributePolicy','brandRepresentation','priceBasis','providerItemMapping','locationMapping','fulfilmentMapping','preparedMedia','serviceability','returnCancelTerms','shippingTerms','consumerCare','codPolicy','taxAndProductCode','legalLabelApplicability','maximumQuantityPolicy'].map(k=>[k,P(true)]))},
 system:{stock:G({onHand:9,reserved:2}),itemFragmentDiagnostic:G({sourceCommit:'4d1336214435d1c3e125a0117832e21166c6843d',version:'1.2.0',accepted:!fashion})}};
};
const has=(result,field,kind,code)=>result.reasons.some(r=>r.field===field&&r.kind===kind&&(!code||r.code===code));
const run=(x)=>{const before=structuredClone(x),r=preflight(x);assert.deepEqual(x,before);assert.equal(r.publishReady,false);return r;};
// Frozen test cases; no external identifiers and no inference about real seller eligibility.
test('complete synthetic Home Decor checks but explicitly never publish-ready',()=>{
 const r=run(fixture('home'));assert.equal(r.status,'OFFLINE_CHECKS_COMPLETE_NOT_PUBLISHABLE');assert.deepEqual(r.reasons,[]);
 assert.deepEqual(r.calculated,{priceInr:'450.00',maximumPriceInr:'499.00',unitized:{unit:'unit',value:'1'},maximumCount:'2',localAvailable:7,availabilityCount:'99'});
});
test('taxonomy-valid scarf always flags pinned validator drift even with otherwise complete synthetic attributes',()=>{
 const r=run(fixture('fashion'));assert.equal(r.status,'BLOCKED');
 assert.ok(has(r,'record.category','conflict','OFFICIAL_TAXONOMY_VALIDATOR_DRIFT'));
 assert.ok(has(r,'system.itemFragmentDiagnostic','unverified','FRAGMENT_DIAGNOSTIC_REJECTED'));assert.equal(r.calculated.priceInr,'399.50');
});
test('Home Decor missing brand/material/colour fields despite passing fragment shape',()=>{
 const x=fixture('home');delete x.seller.brand;delete x.seller.material;delete x.seller.colourHex;delete x.seller.colourName;
 const r=run(x);assert.equal(r.status,'BLOCKED');
 for(const k of ['brand','material','colourHex','colourName'])assert.ok(has(r,'seller.'+k,'missing'));
});
test('scarf missing gender/size/chart/fabric is additional to drift',()=>{
 const x=fixture('fashion');for(const k of ['gender','size','sizeChart','fabric'])delete x.seller[k];
 const r=run(x);for(const k of ['gender','size','sizeChart','fabric'])assert.ok(has(r,'seller.'+k,'missing'));
});
test('colour name is not a hex; lower-case hex and unsupported chart evidence are not guessed/rewritten',()=>{
 const x=fixture('fashion');x.seller.colourHex=S('blue');x.seller.sizeChart=S('unknown');
 const r=run(x);assert.ok(has(r,'seller.colourHex','invalid','EXPLICIT_HEX_REQUIRED'));assert.ok(has(r,'seller.sizeChart','unverified'));
 const y=fixture('home');y.seller.colourHex=S('#abcdef');assert.ok(has(run(y),'seller.colourHex','invalid'));
});
test('price must be seller-confirmed explicitly even if shape passes and source says confirmed',()=>{
 const x=fixture('home');x.seller.pricePaise=S(45000);
 const r=run(x);assert.ok(has(r,'seller.pricePaise','unverified','EXPLICIT_PRICE_CONFIRMATION_REQUIRED'));assert.equal(r.calculated.priceInr,undefined);
 const y=fixture('home');y.seller.pricePaise=P(45000);assert.ok(has(run(y),'seller.pricePaise','unverified'));
});
test('price integer paise, maximum distinct and exact decimal conversion',()=>{
 const x=fixture('home');x.seller.pricePaise=S(1,{explicitConfirmation:true});assert.equal(run(x).calculated.priceInr,'0.01');
 const y=fixture('home');y.seller.pricePaise=S(10.5,{explicitConfirmation:true});assert.ok(has(run(y),'seller.pricePaise','invalid'));
 const z=fixture('home');z.seller.maximumPricePaise=S(44000);assert.ok(has(run(z),'seller.maximumPricePaise','invalid','MAXIMUM_PRICE_BELOW_SALE_PRICE'));
});
test('unknown, contradictory and mismatched origin cannot be promoted from hints',()=>{
 const a=fixture('home');a.seller.originCountry={source:'seller',state:'unknown',value:'IND'};assert.ok(has(run(a),'seller.originCountry','unverified'));
 const b=fixture('home');b.seller.originCountry={source:'seller',state:'conflict'};assert.ok(has(run(b),'seller.originCountry','conflict','EVIDENCE_CONTRADICTORY'));
 const c=fixture('home');c.partner.originCountry=P('CHN');assert.ok(has(run(c),'seller.originCountry','conflict','ORIGIN_PARTNER_CONFLICT'));
 const d=fixture('home');d.seller.originCountry=S('India');assert.ok(has(run(d),'seller.originCountry','invalid','ORIGIN_CODE_FORMAT'));
});
test('version mismatch is distinct from missing partner acceptance and stale diagnostic version',()=>{
 const x=fixture('home');x.record.version='1.2.5';const r=run(x);
 assert.ok(has(r,'partner.contractVersion','conflict','PARTNER_VERSION_MISMATCH'));assert.ok(has(r,'system.itemFragmentDiagnostic','unverified','DIAGNOSTIC_SOURCE_OR_VERSION_MISMATCH'));
 const y=fixture('home');delete y.partner.contractVersion;assert.ok(has(run(y),'partner.contractVersion','missing'));
});
test('schema acceptance cannot substitute partner-supplied mappings, terms, evidence or confirmation',()=>{
 const x=fixture('home');for(const k of ['providerItemMapping','locationMapping','fulfilmentMapping','returnCancelTerms','taxAndProductCode'])delete x.partner[k];
 x.partner.serviceability={source:'partner',state:'unverified',value:true};x.partner.consumerCare=S(true);x.partner.legalLabelApplicability=P(false);
 const r=run(x);assert.equal(r.status,'BLOCKED');for(const k of ['providerItemMapping','locationMapping','fulfilmentMapping','returnCancelTerms','taxAndProductCode'])assert.ok(has(r,'partner.'+k,'missing'));
 for(const k of ['serviceability','consumerCare','legalLabelApplicability'])assert.ok(has(r,'partner.'+k,'unverified'));
});
test('availability uses actual stock minus reserved and 99/0 only when partner confirms mapping',()=>{
 const x=fixture('home');x.system.stock=G({onHand:5,reserved:5});const r=run(x);assert.equal(r.calculated.localAvailable,0);assert.equal(r.calculated.availabilityCount,'0');
 const y=fixture('home');y.partner.availabilityRule=P('EXACT_COUNT');const q=run(y);assert.equal(q.calculated.localAvailable,7);assert.equal(q.calculated.availabilityCount,undefined);assert.ok(has(q,'partner.availabilityRule','unverified'));
 const z=fixture('home');z.system.stock=G({onHand:2,reserved:3});const w=run(z);assert.ok(has(w,'system.stock','invalid'));assert.equal(w.calculated.availabilityCount,undefined);
});
test('sale measure and maximum are independent of stock; unsupported bundles/grams require confirmation',()=>{
 const x=fixture('home');x.seller.saleMeasure=S({unit:'gram',value:200});delete x.seller.maximumSaleQuantity;
 const r=run(x);assert.ok(has(r,'seller.saleMeasure','unverified','UNSUPPORTED_SINGLE_ITEM_MEASURE'));assert.ok(has(r,'seller.maximumSaleQuantity','missing'));assert.equal(r.calculated.unitized,undefined);assert.equal(r.calculated.maximumCount,undefined);
 const y=fixture('home');y.seller.maximumSaleQuantity=S(0);assert.ok(has(run(y),'seller.maximumSaleQuantity','invalid'));
});
test('no invented profile or automatic category replacement; no live record handling',()=>{
 const x=fixture('home');x.record.category='Pottery & Claycraft';assert.ok(has(run(x),'record.category','invalid','UNSUPPORTED_PROFILE'));
 const y=fixture('home');y.seller.category=S('ONDC:RET12|Stoles and Scarves');assert.ok(has(run(y),'seller.category','conflict','CATEGORY_EVIDENCE_MISMATCH'));
 assert.ok(has(run({synthetic:false}),'synthetic','invalid','NOT_A_RUNTIME_CHECKER'));
});

test('a synthetic passing schema marker still cannot erase a known category-version drift',()=>{
 const x=fixture('fashion');x.system.itemFragmentDiagnostic=G({sourceCommit:'4d1336214435d1c3e125a0117832e21166c6843d',version:'1.2.0',accepted:true});
 const r=run(x);assert.ok(has(r,'record.category','conflict','OFFICIAL_TAXONOMY_VALIDATOR_DRIFT'));assert.equal(r.status,'BLOCKED');
});
test('coherent 1.2.5 fixture remains offline-only; no assumed attribute, unbranded or price basis policy',()=>{
 const x=fixture('home');x.record.version='1.2.5';x.partner.contractVersion=P('1.2.5');x.system.itemFragmentDiagnostic=G({sourceCommit:'4d1336214435d1c3e125a0117832e21166c6843d',version:'1.2.5',accepted:true});
 assert.equal(run(x).status,'OFFLINE_CHECKS_COMPLETE_NOT_PUBLISHABLE');
 delete x.partner.categoryAttributePolicy;delete x.partner.brandRepresentation;delete x.partner.priceBasis;
 const r=run(x);for(const k of ['categoryAttributePolicy','brandRepresentation','priceBasis'])assert.ok(has(r,'partner.'+k,'missing'));assert.equal(r.status,'BLOCKED');
});
