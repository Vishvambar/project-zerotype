'use strict';
// NON-DEPLOYABLE, SYNTHETIC-ONLY readiness diagnostic; never constructs network payloads.
// Exact two category profiles, verified 2 Jan 2027 from the public taxonomy (29 Dec 2026 snapshot).
const TAXONOMY='https://docs.google.com/spreadsheets/d/1APAvavF_BNbTA89benAlGtv0GuFvpn2b6XXi4lSdTTw/edit';
const CONTRACT_INDEX='49fbb7375ada4d70fce63893e97a99d22f35e26e';
const VALIDATOR_COMMIT='4d1336214435d1c3e125a0117832e21166c6843d';
const PROFILES=Object.freeze({
 'ONDC:RET16|Home Decor': {required:['brand','colourHex','colourName','material'],drift:false},
 'ONDC:RET12|Stoles and Scarves': {required:['gender','colourHex','colourName','size','brand','sizeChart','fabric'],drift:true}
});
const PARTNER_MARKERS=['categoryAllowed','categoryAttributePolicy','brandRepresentation','priceBasis','providerItemMapping','locationMapping','fulfilmentMapping','preparedMedia','serviceability','returnCancelTerms','shippingTerms','consumerCare','codPolicy','taxAndProductCode','legalLabelApplicability','maximumQuantityPolicy'];
const presentString=v=>typeof v==='string' && v.trim().length>0;
const isPositiveInt=v=>Number.isSafeInteger(v)&&v>0;
const isNonnegativeInt=v=>Number.isSafeInteger(v)&&v>=0;
const toInr=paise=>{const n=BigInt(paise);return String(n/100n)+'.'+String(n%100n).padStart(2,'0')};
function preflight(input){
 const reasons=[],calculated={};
 const add=(field,owner,kind,code)=>reasons.push({field,owner,kind,code});
 const finish=()=>({mode:'SYNTHETIC_ONLY',status:reasons.length?'BLOCKED':'OFFLINE_CHECKS_COMPLETE_NOT_PUBLISHABLE',publishReady:false,
   reasons,calculated,source:{taxonomy:TAXONOMY,contractIndex:CONTRACT_INDEX,validatorCommit:VALIDATOR_COMMIT},
   requiredNextEvidence:['actual partner contract and validated fixture exchange','verified real seller evidence','full semantic/version validation and partner acceptance']});
 if(input?.synthetic!==true){add('synthetic','operator','invalid','NOT_A_RUNTIME_CHECKER');return finish();}
 const record=input.record??{},seller=input.seller??{},partner=input.partner??{},system=input.system??{};
 // All facts have explicit source and confirmation, never inferred from values alone.
 function evidence(bundle,key,owner){
   const field=owner+'.'+key,e=bundle[key];
   if(e===undefined||e===null){add(field,owner,'missing','EVIDENCE_MISSING');return undefined;}
   if(typeof e!=='object'||Array.isArray(e)){add(field,owner,'invalid','EVIDENCE_SHAPE_INVALID');return undefined;}
   if(e.state==='conflict'){add(field,owner,'conflict','EVIDENCE_CONTRADICTORY');return undefined;}
   if(e.state!=='confirmed'||e.source!==owner){add(field,owner,'unverified','REQUIRES_'+owner.toUpperCase()+'_CONFIRMATION');return undefined;}
   if(e.value===undefined||e.value===null||(typeof e.value==='string'&&!e.value.trim())){add(field,owner,'missing','CONFIRMED_VALUE_EMPTY');return undefined;}
   return e.value;
 }
 const profileKey=String(record.domain)+'|'+String(record.category);
 const profile=PROFILES[profileKey];
 if(!profile){add('record.category','seller','invalid','UNSUPPORTED_PROFILE');return finish();}
 const category=evidence(seller,'category','seller');
 if(category!==undefined&&category!==profileKey)add('seller.category','seller','conflict','CATEGORY_EVIDENCE_MISMATCH');
 for(const key of ['name','shortDescription','longDescription',...profile.required]){
   const x=evidence(seller,key,'seller');
   if(x===undefined)continue;
   if(!presentString(x)){add('seller.'+key,'seller','invalid','TEXT_REQUIRED');continue;}
   if(key==='colourHex'&&!/^#[0-9A-F]{6}$/.test(x))add('seller.colourHex','seller','invalid','EXPLICIT_HEX_REQUIRED');
   if(key==='sizeChart'){
     // A fixture marker can stand in for a real approved chart; no image/URL/network verification claimed.
     if(x!=='fixture-chart-present')add('seller.sizeChart','seller','unverified','SIZE_CHART_EVIDENCE_NOT_AVAILABLE');
   }
 }
 const origin=evidence(seller,'originCountry','seller');
 const partnerOrigin=evidence(partner,'originCountry','partner');
 if(origin!==undefined&&!/^[A-Z]{3}$/.test(String(origin)))add('seller.originCountry','seller','invalid','ORIGIN_CODE_FORMAT');
 else if(origin!==undefined&&origin!=='IND')add('seller.originCountry','seller','unverified','NOT_VALIDATED_IN_INDIA_ONLY_FIXTURE');
 if(partnerOrigin!==undefined&&origin!==undefined&&partnerOrigin!==origin)add('seller.originCountry','seller','conflict','ORIGIN_PARTNER_CONFLICT');
 const price=evidence(seller,'pricePaise','seller');
 if(price!==undefined){
   if(!isPositiveInt(price))add('seller.pricePaise','seller','invalid','INTEGER_PAISE_REQUIRED');
   else if(seller.pricePaise.explicitConfirmation!==true)add('seller.pricePaise','seller','unverified','EXPLICIT_PRICE_CONFIRMATION_REQUIRED');
   else calculated.priceInr=toInr(price);
 }
 const maxPrice=evidence(seller,'maximumPricePaise','seller');
 if(maxPrice!==undefined){
   if(!isPositiveInt(maxPrice))add('seller.maximumPricePaise','seller','invalid','INTEGER_PAISE_REQUIRED');
   else if(isPositiveInt(price)&&maxPrice<price)add('seller.maximumPricePaise','seller','invalid','MAXIMUM_PRICE_BELOW_SALE_PRICE');
   else calculated.maximumPriceInr=toInr(maxPrice);
 }
 const unit=evidence(seller,'saleMeasure','seller');
 if(unit!==undefined){
   // Scope is the two individual-item examples, not a universal ONDC unit validator.
   if(!unit||typeof unit!=='object'||Array.isArray(unit)||unit.unit!=='unit'||unit.value!==1)
     add('seller.saleMeasure','seller','unverified','UNSUPPORTED_SINGLE_ITEM_MEASURE');
   else calculated.unitized={unit:'unit',value:'1'};
 }
 const maxCount=evidence(seller,'maximumSaleQuantity','seller');
 if(maxCount!==undefined){
   if(!isPositiveInt(maxCount))add('seller.maximumSaleQuantity','seller','invalid','POSITIVE_INTEGER_REQUIRED');
   else calculated.maximumCount=String(maxCount);
 }
 const stock=evidence(system,'stock','system');
 if(stock!==undefined){
   if(!stock||typeof stock!=='object'||!isNonnegativeInt(stock.onHand)||!isNonnegativeInt(stock.reserved)||stock.reserved>stock.onHand)
     add('system.stock','system','invalid','STOCK_RESERVATION_INCONSISTENT');
   else calculated.localAvailable=stock.onHand-stock.reserved;
 }
 const availableMode=evidence(partner,'availabilityRule','partner');
 if(availableMode!==undefined){
   if(availableMode!=='99_0')add('partner.availabilityRule','partner','unverified','PARTNER_MAPPING_NOT_COVERED');
   else if(Object.hasOwn(calculated,'localAvailable'))calculated.availabilityCount=calculated.localAvailable>0?'99':'0';
 }
 const targetVersion=record.version;
 if(!['1.2.0','1.2.5'].includes(targetVersion))add('record.version','partner','invalid','PROFILE_VERSION_NOT_COVERED');
 const partnerVersion=evidence(partner,'contractVersion','partner');
 if(partnerVersion!==undefined&&partnerVersion!==targetVersion)add('partner.contractVersion','partner','conflict','PARTNER_VERSION_MISMATCH');
 for(const key of PARTNER_MARKERS){
   const x=evidence(partner,key,'partner');
   if(x!==undefined&&x!==true)add('partner.'+key,'partner','unverified','PARTNER_MARKER_NOT_CONFIRMED');
 }
 const schemaDiagnostic=evidence(system,'itemFragmentDiagnostic','system');
 if(schemaDiagnostic!==undefined){
   if(typeof schemaDiagnostic!=='object'||schemaDiagnostic.sourceCommit!==VALIDATOR_COMMIT||schemaDiagnostic.version!==targetVersion)
     add('system.itemFragmentDiagnostic','system','unverified','DIAGNOSTIC_SOURCE_OR_VERSION_MISMATCH');
   else if(schemaDiagnostic.accepted!==true)add('system.itemFragmentDiagnostic','system','unverified','FRAGMENT_DIAGNOSTIC_REJECTED');
 }
 if(profile.drift)add('record.category','partner','conflict','OFFICIAL_TAXONOMY_VALIDATOR_DRIFT');
 return finish();
}
module.exports={preflight};
