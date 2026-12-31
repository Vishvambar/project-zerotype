// No dependencies, no persistence, and no service-role credentials.
export const READS = new Set(['catalogue','orders','events','support','operations','order','cancellations','returns','statements']);
export const WRITES = new Set(['reserve','visibility_result','ack_event','order_event','cancel_request','cancel_resolve','return_request','return_event','statement','support_action']);
const id = /^[A-Za-z0-9_.:-]{1,128}$/;
export function validateConfig(url, key) {
 const project=new URL(url.trim());
 if(project.protocol!=='https:'||!/^([a-z0-9]+)\.supabase\.co$/.test(project.hostname)||project.port||project.username||project.password||project.pathname!=='/'||project.search||project.hash) throw Error('Enter the dedicated staging project HTTPS origin ending in .supabase.co.');
 let publicKey=typeof key==='string'&&/^sb_publishable_[A-Za-z0-9_-]{12,}$/.test(key);
 if(!publicKey) try { publicKey=key.split('.').length===3&&JSON.parse(atob(key.split('.')[1].replace(/-/g,'+').replace(/_/g,'/'))).role==='anon'; } catch {}
 if(!publicKey)throw Error('A public publishable/anon key is required, never a server secret.');
 return {origin:project.origin,key};
}
export function newId(kind, uuid=()=>crypto.randomUUID()){return 'sim-'+kind+'-'+uuid();}
export function makeRequest(seller,action,{target=null,caseId=null,key=null,body={}}={}) {
 if(!/^sim-[a-z0-9-]{1,80}$/.test(seller)||(!READS.has(action)&&!WRITES.has(action)))throw Error('Choose a synthetic seller and allowed action.');
 if((target!==null&&!id.test(target))||(caseId!==null&&!id.test(caseId))||!body||typeof body!=='object'||Array.isArray(body)||JSON.stringify(body).length>65536)throw Error('Invalid command fields.');
 if(WRITES.has(action)&&!/^sim-[A-Za-z0-9_.:-]{1,100}$/.test(key??''))throw Error('Synthetic idempotency key required.');
 return {p_seller:seller,p_action:action,p_target:target,p_case:caseId,p_key:key,p_body:body};
}
export function raceRequests(seller,product,uuid=()=>crypto.randomUUID()){
 const qty=product?.available;
 if(product?.status!=='VISIBLE'||!Number.isSafeInteger(qty)||qty<1||qty>100||
    !Number.isSafeInteger(product.unit_price_paise)||product.unit_price_paise<1||!id.test(product.catalog_id??''))
  throw Error('Choose a visible synthetic product with 1–100 available units.');
 return Array.from({length:2},()=>makeRequest(seller,'reserve',{key:newId('race-cmd',uuid),body:{order_id:newId('race-order',uuid),lines:[{catalog_id:product.catalog_id,quantity:qty,unit_price_paise:product.unit_price_paise}]}}));
}
export class SimulatorClient {
 #cfg;#token=null;#scope=null;#transport;
 constructor(url,key,transport=(url,init)=>globalThis.fetch(url,init)){this.#cfg=validateConfig(url,key);this.#transport=transport;}
 get scope(){return this.#scope;}
 async #request(path,body,token=this.#token) {
  const start=performance.now();
  const response=await this.#transport(this.#cfg.origin+path,{
   method:'POST',headers:{apikey:this.#cfg.key,'Content-Type':'application/json',...(token?{Authorization:'Bearer '+token}:{})},
   body:JSON.stringify(body),credentials:'omit',redirect:'error',referrerPolicy:'no-referrer',signal:AbortSignal.timeout(15000)
  });
  const text=await response.text();
  if(text.length>2*1024*1024)throw Error('Response exceeds simulator limit.');
  let data;try{data=JSON.parse(text||'null');}catch{throw Error('Unexpected API response.');}
  if(!response.ok){
   const safe=typeof data?.message==='string'&&/^[A-Z0-9_]{1,100}$/.test(data.message)?data.message:null;
   throw Error(safe??('Request denied (HTTP '+response.status+').'));
  }
  return {data,elapsed_ms:Math.round(performance.now()-start)};
 }
 async login(email,password) {
  this.#token=null;this.#scope=null;
  const {data}=await this.#request('/auth/v1/token?grant_type=password',{email,password},null);
  if(typeof data?.access_token!=='string'||!data.access_token||data.token_type?.toLowerCase()!=='bearer')throw Error('Invalid Auth response.');
  this.#token=data.access_token;
  try {
   const {data:scope}=await this.#request('/rest/v1/rpc/bzs_simulator_scope',{});
   if(scope?.mode!=='SYNTHETIC_ONLY'||!/^sim-[a-z0-9-]{1,80}$/.test(scope.partner_id)||!Array.isArray(scope.sellers)||scope.sellers.length===0||scope.sellers.some(s=>!/^sim-[a-z0-9-]{1,80}$/.test(s)))throw Error('Not an enabled simulator fixture.');
   this.#scope=Object.freeze({...scope,sellers:Object.freeze([...scope.sellers])});
   return this.#scope;
  }catch(e){await this.logout();throw e;}
 }
 async execute(request) {
  if(!this.#token||!this.#scope?.sellers.includes(request.p_seller))throw Error('Sign in to an enabled fixture first.');
  const safe=makeRequest(request.p_seller,request.p_action,{target:request.p_target,caseId:request.p_case,key:request.p_key,body:request.p_body});
  return this.#request('/rest/v1/rpc/bzs_simulator_action',safe);
 }
 async logout() {
  const t=this.#token;this.#token=null;this.#scope=null;
  if(t)try{await this.#request('/auth/v1/logout?scope=local',{},t);}catch{}
 }
}
