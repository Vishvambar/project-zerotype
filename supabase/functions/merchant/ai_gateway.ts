import { signDelegation, type Operation } from "./delegation.ts";

export const MAX_RECEIPT = 65_536;
export const MAX_VIEW = 256 * 1024;
export const MAX_IMAGE = 8 * 1024 * 1024;
export const SESSION_ID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;
export const SHA256 = /^[0-9a-f]{64}$/;
const MIME = new Set(["image/png","image/jpeg","image/webp"]);
const ROOT="/api/v2/listing-sessions";

export class BridgeFault extends Error {
 readonly status:number;
 readonly code:string;
 constructor(status:number,code:string){super(code);this.status=status;this.code=code;}
}
/** HTTPS origin from the operator's config only. */
export function trustedOrigin(raw:string):URL {
 const url=new URL(raw);
 if(url.protocol!=="https:"||url.username||url.password||url.pathname!=="/"||url.search||url.hash)
  throw new Error("Invalid trusted HTTPS origin");
 return url;
}
/** Read actual stream bytes with a hard cap, not a client length claim. */
export async function boundedBytes(body:ReadableStream<Uint8Array>|null,max:number,status=502):Promise<Uint8Array<ArrayBuffer>>{
 if(!body)return new Uint8Array();
 const reader=body.getReader();const chunks:Uint8Array[]=[];let total=0;
 try {
  for(;;){const next=await reader.read();if(next.done)break;total+=next.value.length;
   if(total>max){await reader.cancel();throw new BridgeFault(status,status===413?"BODY_TOO_LARGE":"AI_RESPONSE_TOO_LARGE");}
   chunks.push(next.value);}
 }finally{reader.releaseLock();}
 const result=new Uint8Array(total);let offset=0;for(const c of chunks){result.set(c,offset);offset+=c.length;}return result;
}
export async function sha256(bytes:Uint8Array<ArrayBuffer>):Promise<string>{
 return Array.from(new Uint8Array(await crypto.subtle.digest("SHA-256",bytes)),x=>x.toString(16).padStart(2,"0")).join("");
}
export type RecordJson=Record<string,unknown>;
export function object(value:unknown):RecordJson{
 if(!value||typeof value!=="object"||Array.isArray(value))throw new BridgeFault(422,"INVALID_COMMAND");
 return value as RecordJson;
}
export function exactKeys(value:RecordJson,allowed:string[]){
 if(Object.keys(value).some(k=>!allowed.includes(k)))throw new BridgeFault(422,"INVALID_COMMAND");
}
function responseJson(bytes:Uint8Array,response:Response):{raw:string;data:RecordJson}{
 try{
  if(response.headers.get("content-type")?.split(";")[0].trim().toLowerCase()!=="application/json"||
      bytes[0]===0xef&&bytes[1]===0xbb&&bytes[2]===0xbf)throw new Error();
  const raw=new TextDecoder("utf-8",{fatal:true}).decode(bytes);
  const data=object(JSON.parse(raw));return {raw,data};
 }catch{throw new BridgeFault(502,"AI_INVALID_RESPONSE");}
}
export function revision(value:unknown):number{
 if(typeof value!=="number"||!Number.isSafeInteger(value)||value<0||value>1_000_000_000_000)throw new BridgeFault(422,"INVALID_LISTING_SCOPE");
 return value;
}
export function session(value:unknown):string{
 if(typeof value!=="string"||!SESSION_ID.test(value))throw new BridgeFault(422,"INVALID_LISTING_SCOPE");
 return value;
}
const statuses=new Set(["QUEUED","PROCESSING","ACTION_REQUIRED","RETRYABLE","NEEDS_INPUT","READY_TO_APPROVE","APPROVED_LOCAL"]);
/** Owner and revision proof from a server-read authoritative receipt. SQL also validates values. */
export function checkReceipt(data:RecordJson,seller:string,sid:string,rev:number):void{
 if(data.seller_id!==seller||data.source_session_id!==sid||data.session_revision!==rev||
  data.status!=="LOCAL_LISTING_SAVED"||data.external_marketplace_status!=="NOT_SUBMITTED"||
  (data.studio_image_url!=null&&(typeof data.studio_image_url!=="string"||!data.studio_image_url||typeof data.studio_sha256!=="string"||!SHA256.test(data.studio_sha256))))
  throw new BridgeFault(502,"AI_INVALID_APPROVED_RECEIPT");
}
/** Restrict view to known fields, never expose raw upstream locators or provider errors. */
function view(data:RecordJson,seller:string,sid:string):RecordJson{
 if(data.session_id!==sid||typeof data.revision!=="number"||!Number.isSafeInteger(data.revision)||data.revision<0||typeof data.status!=="string"||!statuses.has(data.status))
  throw new BridgeFault(502,"AI_INVALID_SESSION_VIEW");
 const preview=ROOT+"/"+sid+"/prepared-image?expected_revision="+data.revision;
 if(data.studio_url!=null&&data.studio_url!==preview)throw new BridgeFault(502,"AI_INVALID_SESSION_VIEW");
 const fields=["session_id","revision","status","stage","story_text","voice_transcript","language","voice_detected_language","warnings","stock_count","cost_paise","studio_url","questions_offered","created_at","updated_at","elapsed_seconds","suggested_price_inr","draft","category_options","domain_options","question","remaining_questions","review_fields","blockers"];
 const result:RecordJson={};for(const field of fields)if(Object.hasOwn(data,field))result[field]=data[field];
 if(data.status==="APPROVED_LOCAL"){
  let receipt:RecordJson;try{receipt=object(data.receipt);}catch{throw new BridgeFault(502,"AI_INVALID_SESSION_VIEW");}
  if(receipt.seller_id!==seller||receipt.session_revision!==data.revision||receipt.status!=="LOCAL_LISTING_SAVED"||receipt.external_marketplace_status!=="NOT_SUBMITTED")
   throw new BridgeFault(502,"AI_INVALID_SESSION_VIEW");
  const safe:RecordJson={};
  for(const f of ["catalog_id","seller_id","session_revision","draft_version","status","external_marketplace_status","product_name","description_en","category","domain_code","final_price_inr","stock_count","materials","dimensions","primary_color","field_provenance","created_at"])
   if(Object.hasOwn(receipt,f))safe[f]=receipt[f];
  safe.studio_image_url=data.studio_url??null;result.receipt=safe;
 }else if(data.receipt==null){result.receipt=null;}
 return result;
}
export type AiConfig={origin:string;key:CryptoKey;keyId:string};
export type PreparedImage={bytes:Uint8Array<ArrayBuffer>;mime:string;sha:string;width:number;height:number;validation:string};
export function createAiGateway(config:AiConfig,transport:typeof fetch=fetch){
 const origin=trustedOrigin(config.origin);
 async function exchange(seller:string,sid:string,rev:number,operation:Operation,limit:number,body?:FormData|RecordJson){
  const signed=await signDelegation(config.key,config.keyId,seller,sid,rev,operation);
  const url=new URL(signed.path,origin);
  if(operation==="receipt:read"||operation==="asset:read")url.searchParams.set("expected_revision",String(rev));
  const headers:Record<string,string>={Authorization:"Bearer "+signed.token,"Accept-Encoding":"identity"};
  let payload:BodyInit|undefined;
  if(body instanceof FormData)payload=body;
  else if(body){headers["Content-Type"]="application/json";payload=JSON.stringify(body);}
  let response:Response;
  try{
   response=await transport(url,{method:signed.method,headers,body:payload,redirect:"error",signal:AbortSignal.timeout(operation==="session:create"?65_000:20_000)});
  }catch{throw new BridgeFault(503,"AI_LISTING_UNAVAILABLE");}
  const allowed=operation==="session:create"||operation==="session:retry"?[200,202]:[200];
  if(!allowed.includes(response.status)){
   if(response.body)await response.body.cancel().catch(()=>{});
   if([401,403,404].includes(response.status))throw new BridgeFault(404,"AI_LISTING_NOT_AUTHORIZED");
   if(response.status===409)throw new BridgeFault(409,"AI_LISTING_NOT_CURRENT");
   if(response.status===422)throw new BridgeFault(422,"AI_LISTING_INPUT_INVALID");
   throw new BridgeFault(503,"AI_LISTING_UNAVAILABLE");
  }
  if((response.headers.get("content-encoding")||"identity").toLowerCase()!=="identity")
   throw new BridgeFault(502,"AI_INVALID_ENCODING");
  const bytes=await boundedBytes(response.body,limit);
  return {response,bytes};
 }
 return {
  async sessionView(seller:string,sid:string,rev:number,operation:Operation,body?:FormData|RecordJson){
   const {response,bytes}=await exchange(seller,sid,rev,operation,MAX_VIEW,body);
   return view(responseJson(bytes,response).data,seller,sid);
  },
  async receipt(seller:string,sid:string,rev:number){
   const {response,bytes}=await exchange(seller,sid,rev,"receipt:read",MAX_RECEIPT);
   const parsed=responseJson(bytes,response);checkReceipt(parsed.data,seller,sid,rev);
   return {...parsed,hash:await sha256(bytes)};
  },
  async image(seller:string,sid:string,rev:number,expectedSha?:string):Promise<PreparedImage>{
   const {response,bytes}=await exchange(seller,sid,rev,"asset:read",MAX_IMAGE);
   const mime=(response.headers.get("content-type")||"").split(";")[0].trim().toLowerCase();
   const hash=await sha256(bytes);const header=response.headers.get("X-Prepared-SHA256");
   const width=Number(response.headers.get("X-Prepared-Width"));const height=Number(response.headers.get("X-Prepared-Height"));
   const validation=response.headers.get("X-Prepared-Validation");
   if(bytes.length===0||!MIME.has(mime)||header!==hash||(expectedSha!==undefined&&hash!==expectedSha)||
     validation!=="decoded-no-private-metadata-v1"||!Number.isInteger(width)||!Number.isInteger(height)||width<1||height<1||width>6000||height>6000||width*height>12_000_000)
    throw new BridgeFault(502,"AI_PREPARED_IMAGE_CHANGED");
   return {bytes,mime,sha:hash,width,height,validation};
  }
 };
}
