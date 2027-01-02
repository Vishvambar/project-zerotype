// Offline diagnostic only: item fragments, no real provider IDs or ONDC messages.
// Use Node 24 and local ajv@8.17.1, ajv-formats@2.1.1, ajv-errors@3.0.0 (no TypeScript package needed).
// Argument: the exact official log-validation-utility checkout (commit 4d133621...).
const fs=require('node:fs'), path=require('node:path'), crypto=require('node:crypto'), vm=require('node:vm');
const {stripTypeScriptTypes}=require('node:module'), Ajv=require('ajv'), addFormats=require('ajv-formats'), ajvErrors=require('ajv-errors');
const root=process.argv[2];if(!root)throw Error('Supply the pinned local official validator source directory');
const refs={
 'utils/enum.ts':'4309fbe034a5ff20c806d868afa11189b959dda5',
 'schema/Retail/RET/on_search.ts':'2ecc36a1489e1de8bf1fa7bf9218c8b228681f0e',
 'schema/Retail_1.2.5/RET/on_search.ts':'ff744b452c23fe0214dd17bfbc34bd619012f587'
};
function source(file){
 const b=fs.readFileSync(path.join(root,file));
 const hash=crypto.createHash('sha1').update('blob '+b.length+'\0').update(b).digest('hex');
 if(hash!==refs[file])throw Error('Unexpected source blob: '+file+' '+hash);
 return b.toString('utf8');
}
function readExports(file,allowed={}){
 const src=source(file);
 // Syntax-only transformation; the exact declared object and enum values are unchanged.
 let js=stripTypeScriptTypes(src,{mode:'transform'});
 const context={};
 if(file!=='utils/enum.ts'){
   const expected="import { combinedCategory } from '../../../utils/enum';";
   if(!js.includes(expected))throw Error('Unexpected schema import');
   js=js.replace(expected,'');
   context.combinedCategory=allowed['../../../utils/enum'].combinedCategory;
 }
 js=js.replace(/^export /gm,'');
 if(/^\s*import\s/m.test(js))throw Error('Unexpected import');
 return vm.runInNewContext(js+(file==='utils/enum.ts'?'\n;({combinedCategory});':'\n;({onSearchSchema});'),context,{timeout:1000});
}
const enums=readExports('utils/enum.ts');
const makeItem=(x)=>({
 id:x.id,time:{label:'enable',timestamp:'2027-01-02T00:00:00.000Z'},
 descriptor:{name:x.name,symbol:'https://fixture.invalid/preview.png',short_desc:x.short,long_desc:x.long,images:['https://fixture.invalid/preview.png']},
 quantity:{unitized:{measure:{unit:'unit',value:'1'}},available:{count:'99'},maximum:{count:String(x.max)}},
 price:{currency:'INR',value:x.price,maximum_value:x.maximum},
 category_id:x.category,fulfillment_id:'fixture-fulfillment-unresolved',location_id:'fixture-location-unresolved',
 '@ondc/org/returnable':true,'@ondc/org/cancellable':true,'@ondc/org/return_window':'P7D',
 '@ondc/org/seller_pickup_return':true,'@ondc/org/time_to_ship':'P2D','@ondc/org/available_on_cod':false,
 '@ondc/org/contact_details_consumer_care':'SYNTHETIC-NOT-CONTACTABLE,fixture@example.invalid,0000000000',
 tags:[{code:'origin',list:[{code:'country',value:'IND'}]},{code:'attribute',list:Object.entries(x.attributes).map(([code,value])=>({code,value}))}]
});
const fixtures=[
 {id:'fixture-home-vase',domain:'ONDC:RET16',category:'Home Decor',name:'Decorative clay vase',short:'Rust coloured decorative vase',long:'Synthetic example of a decorative clay vase with a matte finish; not an actual catalogue entry.',max:2,price:'450.00',maximum:'450.00',attributes:{brand:'Fixture brand only',colour:'#A6533F',colour_name:'Rust',material:'clay'}},
 {id:'fixture-fashion-scarf',domain:'ONDC:RET12',category:'Stoles and Scarves',name:'Cotton scarf',short:'Blue cotton scarf',long:'Synthetic example of a rectangular woven cotton scarf; not an actual catalogue entry.',max:3,price:'399.50',maximum:'499.00',attributes:{gender:'unisex',colour:'#234A7E',colour_name:'Blue',size:'Free Size',brand:'Fixture brand only',size_chart:'https://fixture.invalid/chart.png',fabric:'cotton'}}
];
// Freeze all diagnostics before running either schema. Removing origin is a deliberately incomplete
// structural control, never a recommendation for a real catalogue.
const variants=[
 ['contract_shape_synthetic',x=>x],
 ['missing_origin_control',x=>{x.tags=x.tags.filter(t=>t.code!=='origin');return x}],
 ['missing_brand_and_origin',x=>{x.tags=x.tags.filter(t=>t.code!=='origin');x.tags.find(t=>t.code==='attribute').list=x.tags.find(t=>t.code==='attribute').list.filter(a=>a.code!=='brand');return x}],
 ['missing_price_and_origin',x=>{x.tags=x.tags.filter(t=>t.code!=='origin');delete x.price;return x}],
 ['unknown_field_and_origin_missing',x=>{x.tags=x.tags.filter(t=>t.code!=='origin');x.unknown_fixture_field=true;return x}],
 ['invalid_stock_count_and_origin_missing',x=>{x.tags=x.tags.filter(t=>t.code!=='origin');x.quantity.available.count='7';return x}],
 ['invalid_category_and_origin_missing',x=>{x.tags=x.tags.filter(t=>t.code!=='origin');x.category_id='INTERNAL-POTTERY-NOT-OFFICIAL';return x}],
];
const results=[];
for(const [version,file] of [['1.2.0','schema/Retail/RET/on_search.ts'],['1.2.5','schema/Retail_1.2.5/RET/on_search.ts']]){
 const schema=readExports(file,{'../../../utils/enum':enums}).onSearchSchema;
 const itemSchema=schema.properties.message.properties.catalog.properties['bpp/providers'].items.properties.items.items;
 const warnings=[];
 const ajv=new Ajv({allErrors:true,strict:'log',logger:{log(){},warn(x){warnings.push(String(x))},error(x){warnings.push(String(x))}}});
 addFormats(ajv);ajvErrors(ajv);
 ajv.addFormat('rfc3339-date-time',s=>{const d=new Date(s);return !isNaN(d.getTime()) && d.toISOString()===s});
 const validator=ajv.compile(itemSchema);
 for(const f of fixtures)for(const [variant,change] of variants){
   const item=change(makeItem(f));
   const valid=validator(item);
   results.push({version,fixture:f.id,domain:f.domain,category:f.category,variant,valid,errors:(validator.errors??[]).map(e=>({path:e.instancePath,keyword:e.keyword,message:e.message,...(e.keyword==='required'?{missingProperty:e.params.missingProperty}:{})})),strictWarnings:warnings.length});
 }
}
console.log(JSON.stringify({purpose:'diagnostic official item-fragment schema only; not full ONDC validation or publishability',sourceCommit:'4d1336214435d1c3e125a0117832e21166c6843d',categoryInPinnedCombinedEnum:Object.fromEntries(fixtures.map(f=>[f.category,enums.combinedCategory.includes(f.category)])),fixtures,results},null,2));
