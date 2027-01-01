import {
 BridgeFault,boundedBytes,checkReceipt,createAiGateway,exactKeys,MAX_IMAGE,object,revision,session,sha256,SHA256,trustedOrigin,
 type AiConfig,type RecordJson,
} from "./ai_gateway.ts";

const ID=/^[A-Za-z0-9_.:-]{1,128}$/;
const SELLER=/^[A-Za-z0-9_-]{1,80}$/;
const UUID=/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;
const RAW_BUCKET="bzs-raw", PREPARED_BUCKET="bzs-prepared";
const MAX_FILE=8*1024*1024,MAX_RAW=28*1024*1024,MAX_MULTIPART=MAX_RAW+128*1024;
const NOTICE="artisan-intake-v2-storage";
const PHOTO_EXTS=new Set([".jpg",".jpeg",".png",".webp"]);
const VOICE_EXTS=new Set([".wav",".m4a",".ogg",".mp3"]);
const PARTNER_IMAGE_MIME=new Set(["image/png","image/jpeg","image/webp"]);
type Config={projectUrl:string;publishableKey:string;serviceKey:string;ai:AiConfig};
type Scope={userId:string;authorization:string};
type SupabaseRpcName="bzs_trusted_privacy_check"|"bzs_trusted_intake_admit"|"bzs_trusted_receipt_import"|"bzs_trusted_media_plan"|"bzs_trusted_media_finalize"|"bzs_trusted_partner_asset"|"bzs_trusted_raw_plan"|"bzs_trusted_raw_finalize";
const SAFE_ERRORS:Record<string,number>={
 SELLER_AUTH_REQUIRED:401,NOT_FOUND_OR_NOT_AUTHORIZED:404,RECEIPT_NOT_AUTHORIZED:404,PRODUCT_NOT_FOUND:404,
 AI_LISTING_NOT_AUTHORIZED:404,ASSET_NOT_FOUND:404,ASSET_NOT_AUTHORIZED:404,AI_CONSENT_WITHDRAWN:409,
 INVALID_COMMAND:422,INVALID_INTAKE:422,INVALID_INTAKE_FILE:422,UNSUPPORTED_INTAKE_FILE:422,INTAKE_NOTICE_REQUIRED:422,
 INVALID_APPROVED_RECEIPT:422,INVALID_PREPARED_IMAGE:422,
 IDEMPOTENCY_CONFLICT:409,STALE_REVISION:409,RECEIPT_REVISION_MISMATCH:409,
 RECEIPT_ALREADY_IMPORTED_EDIT_REQUIRED:409,LEGACY_RECEIPT_MIGRATION_REQUIRED:409,APPROVED_STUDIO_IMAGE_MISSING:409,
 PREPARED_IMAGE_ALREADY_BOUND:409,MEDIA_STATE_CONFLICT:409,MEDIA_RECEIPT_MISMATCH:409,INTAKE_SESSION_CONFLICT:409,
 PREPARED_STORAGE_UNAVAILABLE:503,RAW_STORAGE_UNAVAILABLE:503,INTAKE_AUDIT_UNAVAILABLE:503,AI_ADMISSION_LIMIT:429,
 PARTNER_REASSIGNMENT_REQUIRED:409,
};
const JSON_LIMIT=65_536;
function json(value:unknown,status=200):Response{return new Response(JSON.stringify(value),{status,headers:{"Content-Type":"application/json","Cache-Control":"no-store"}});}
function id(x:unknown):string{if(typeof x!=="string"||!ID.test(x))throw new BridgeFault(422,"INVALID_COMMAND");return x;}
function seller(x:unknown):string{if(typeof x!=="string"||!SELLER.test(x)||x==="default_artisan")throw new BridgeFault(401,"SELLER_AUTH_REQUIRED");return x;}
function userId(x:unknown):string{if(typeof x!=="string"||!UUID.test(x))throw new BridgeFault(401,"SELLER_AUTH_REQUIRED");return x;}
function key(request:Request):string{return id(request.headers.get("Idempotency-Key"));}
function plainObject(value:unknown):RecordJson{try{return object(value);}catch{throw new BridgeFault(502,"SUPABASE_INVALID_RESPONSE");}}
/** No service key is accepted from a phone. Legacy JWT is supported only with service_role claim. */
function serviceHeaders(secret:string):Record<string,string>{
 if(secret.startsWith("sb_secret_"))return {apikey:secret};
 try{
  const parts=secret.split(".");
  if(parts.length===3&&JSON.parse(atob(parts[1].replace(/-/g,"+").replace(/_/g,"/"))).role==="service_role")
    return {apikey:secret,Authorization:"Bearer "+secret};
 }catch{/* invalid configuration */}
 throw new Error("Invalid server-only Supabase credential");
}
async function readJson(request:Request):Promise<RecordJson>{
 if(request.headers.get("Content-Type")?.split(";")[0].trim().toLowerCase()!=="application/json")
  throw new BridgeFault(415,"INVALID_COMMAND");
 try{return object(JSON.parse(new TextDecoder("utf-8",{fatal:true}).decode(await boundedBytes(request.body,JSON_LIMIT,413))));}
 catch(e){if(e instanceof BridgeFault)throw e;throw new BridgeFault(422,"INVALID_COMMAND");}
}
function compareHash(x:unknown):string{if(typeof x!=="string"||!SHA256.test(x))throw new BridgeFault(502,"SUPABASE_INVALID_RESPONSE");return x;}
function responseImage(bytes:Uint8Array<ArrayBuffer>,mime:string):Response{
 return new Response(bytes,{headers:{"Content-Type":mime,"Cache-Control":"private, no-store","X-Content-Type-Options":"nosniff"}});
}
function endpoint(request:Request):{parts:string[];query:URLSearchParams}|null{
 const u=new URL(request.url);
 const prefix=["/functions/v1/merchant/","/merchant/","/"].find(p=>u.pathname.startsWith(p+"api/v2/"));
 if(!prefix)return null;
 try{const parts=u.pathname.slice(prefix.length+"api/v2/".length).split("/").map(decodeURIComponent);return {parts,query:u.searchParams};}
 catch{throw new BridgeFault(422,"INVALID_COMMAND");}
}
function matches(parts:string[]):boolean{
 const [root,a,b,c,d,e]=parts;
 return root==="listing-sessions"||
  root==="commerce"&&a==="catalogue"&&(parts.length===3&&b==="import"||parts.length===4&&c==="prepare-media")||
  root==="commerce"&&a==="partners"&&c==="assets"&&parts.length===5&&typeof d==="string"&&e===undefined;
}
type FileDescriptor={slot:number;kind:"photos"|"voice";sha256:string;bytes:number;suffix:string;file:File};
/** Bound total memory and preserve the original bytes, not re-encoded sensor input. */
async function parseIntake(request:Request):Promise<{sid:string;story:string;language:string;files:FileDescriptor[];form:FormData}>{
 const contentType=request.headers.get("Content-Type")||"";
 if(!contentType.toLowerCase().startsWith("multipart/form-data;"))throw new BridgeFault(415,"MULTIPART_REQUIRED");
 const bytes=await boundedBytes(request.body,MAX_MULTIPART,413);
 let form:FormData;
 try{form=await new Request("https://fixture.invalid",{method:"POST",headers:{"Content-Type":contentType},body:bytes}).formData();}
 catch{throw new BridgeFault(422,"INVALID_INTAKE");}
 if(Array.from(form.keys()).some(k=>!["session_id","story_text","language","intake_notice","photos","voice"].includes(k)))
  throw new BridgeFault(422,"UNKNOWN_INTAKE_FIELD");
 const single=(k:string,required=false):string=>{
  const values=form.getAll(k);if(values.length>1||required&&values.length!==1||values.some(v=>typeof v!=="string"))throw new BridgeFault(422,"INVALID_INTAKE");
  return typeof values[0]==="string"?values[0]:"";
 };
 const sid=session(single("session_id",true));const story=single("story_text");const language=single("language")||"en";
 if(single("intake_notice",true)!==NOTICE)throw new BridgeFault(422,"INTAKE_NOTICE_REQUIRED");
 if(Array.from(story).length>2000||!["en","hi","mr"].includes(language))throw new BridgeFault(422,"INVALID_INTAKE");
 const photos=form.getAll("photos"),voice=form.getAll("voice");
 if(photos.length<1||photos.length>3||voice.length>1)throw new BridgeFault(422,"INVALID_INTAKE");
 const files:FileDescriptor[]=[];const output=new FormData();output.set("session_id",sid);output.set("story_text",story);output.set("language",language);
 let total=0;
 for(const [kind,values,allowed] of [["photos",photos,PHOTO_EXTS],["voice",voice,VOICE_EXTS]] as const){
  for(const [i,f] of values.entries()){
   if(!(f instanceof File)||f.size<1||f.size>MAX_FILE)throw new BridgeFault(422,"INVALID_INTAKE_FILE");
   const suffix=f.name.toLowerCase().match(/\.[a-z0-9]+$/)?.[0]??"";
   if(!allowed.has(suffix))throw new BridgeFault(422,"UNSUPPORTED_INTAKE_FILE");
   total+=f.size;if(total>MAX_RAW)throw new BridgeFault(413,"BODY_TOO_LARGE");
   const hash=await sha256(new Uint8Array(await f.arrayBuffer()));
   files.push({slot:kind==="photos"?i:3,kind,sha256:hash,bytes:f.size,suffix,file:f});
   output.append(kind,new Blob([f],{type:"application/octet-stream"}),kind+suffix);
  }
 }
 return {sid,story,language,files,form:output};
}

/** Configured Supabase-only Edge bridge; authenticated scope must be supplied
 * by the outer handler after /auth/v1/user verifies the original bearer. */
function createBridgeOperation(config:Config,transport:typeof fetch){
 const project=trustedOrigin(config.projectUrl),aiOrigin=trustedOrigin(config.ai.origin);
 if(project.origin===aiOrigin.origin||config.serviceKey===config.publishableKey)throw new Error("Invalid merchant bridge configuration");
 const privileged=serviceHeaders(config.serviceKey);const ai=createAiGateway(config.ai,transport);
 async function rpc(name:SupabaseRpcName|"bzs_me",args:RecordJson,auth?:string):Promise<RecordJson>{
  const headers=auth?{apikey:config.publishableKey,Authorization:auth}:privileged;
  let response:Response;
  try{response=await transport(new URL("/rest/v1/rpc/"+name,project),{method:"POST",headers:{...headers,"Content-Type":"application/json"},body:JSON.stringify(args),redirect:"error",signal:AbortSignal.timeout(12_000)});}
  catch{throw new BridgeFault(503,"SUPABASE_UNAVAILABLE");}
  let data:RecordJson;try{data=plainObject(JSON.parse(new TextDecoder().decode(await boundedBytes(response.body,2*1024*1024))));}
  catch{throw new BridgeFault(503,"SUPABASE_UNAVAILABLE");}
  if(!response.ok){
   const code=typeof data.message==="string"&&Object.hasOwn(SAFE_ERRORS,data.message)?data.message:"SUPABASE_UNAVAILABLE";
   throw new BridgeFault(SAFE_ERRORS[code]??503,code);
  }
  return data;
 }
 async function identify(scope:Scope):Promise<string>{return seller((await rpc("bzs_me",{},scope.authorization)).seller_id);}
 async function checkConsent(scope:Scope,owner:string,sid:string){
  const check=await rpc("bzs_trusted_privacy_check",{p_user:scope.userId,p_session:sid});
  if(check.seller_id!==owner||check.allowed!==true)throw new BridgeFault(409,"AI_CONSENT_WITHDRAWN");
 }
 function storageUrl(bucket:string,path:string,read:boolean){
  if(![RAW_BUCKET,PREPARED_BUCKET].includes(bucket)||!/^([A-Za-z0-9_-]{1,80})\/[0-9a-f-]{36}\/(?:[0-3]|[0-9a-f]{64})\/[0-9a-f]{64}$/.test(path))
   throw new BridgeFault(502,"INVALID_STORAGE_SCOPE");
  return new URL("/storage/v1/object/"+(read?"authenticated/":"")+bucket+"/"+path.split("/").map(encodeURIComponent).join("/"),project);
 }
 async function storageRead(bucket:string,path:string,hash:string,mime:string,max=MAX_FILE):Promise<Uint8Array<ArrayBuffer>>{
  let response:Response;try{response=await transport(storageUrl(bucket,path,true),{headers:{...privileged,"Accept-Encoding":"identity"},redirect:"error",signal:AbortSignal.timeout(20_000)});}
  catch{throw new BridgeFault(503,"STORAGE_UNAVAILABLE");}
  if(!response.ok)throw new BridgeFault(503,"STORAGE_UNAVAILABLE");
  if((response.headers.get("Content-Type")||"").split(";")[0].trim().toLowerCase()!==mime||
    (response.headers.get("Content-Encoding")||"identity").toLowerCase()!=="identity")throw new BridgeFault(502,"STORAGE_MEDIA_CHANGED");
  const bytes=await boundedBytes(response.body,max);
  if(bytes.length===0||await sha256(bytes)!==hash)throw new BridgeFault(502,"STORAGE_MEDIA_CHANGED");
  return bytes;
 }
 /** Archive exactly one content-addressed object without overwrite. An ambiguous
  * transport failure can mean Storage committed before the acknowledgement was
  * lost. Recheck authorization, then perform one bounded exact readback instead
  * of automatically retransmitting the seller's entire multipart intake.
  */
 async function immutableUpload(bucket:string,path:string,hash:string,mime:string,bytes:Uint8Array<ArrayBuffer>,authorizeRecovery:()=>Promise<void>){
  if(path.split("/").at(-1)!==hash||await sha256(bytes)!==hash)throw new BridgeFault(502,"STORAGE_MEDIA_CHANGED");
  let uploaded:Response;
  try{uploaded=await transport(storageUrl(bucket,path,false),{method:"POST",headers:{...privileged,"Content-Type":mime,"x-upsert":"false","Cache-Control":"no-store"},body:bytes,redirect:"error",signal:AbortSignal.timeout(25_000)});}
  catch{
   // No second POST and no success based only on a provider error. The same
   // request deadline applies, and missing/corrupt objects remain failures.
   await authorizeRecovery();
   const readback=await storageRead(bucket,path,hash,mime);
   if(readback.length!==bytes.length)throw new BridgeFault(502,"STORAGE_MEDIA_CHANGED");
   await authorizeRecovery();
   return;
  }
  if(!uploaded.ok){
   let duplicate=uploaded.status===409;
   if(uploaded.status===400){try{const e=JSON.parse(new TextDecoder().decode(await boundedBytes(uploaded.body,8192)));duplicate=String(e?.statusCode)==="409";}catch{/* not a verified collision */}}
   if(!duplicate)throw new BridgeFault(503,"STORAGE_UNAVAILABLE");
  }else if(uploaded.body){await uploaded.body.cancel().catch(()=>{});}
  // No overwrite. Read back and re-hash both newly uploaded and existing objects.
  const readback=await storageRead(bucket,path,hash,mime);
  if(readback.length!==bytes.length)throw new BridgeFault(502,"STORAGE_MEDIA_CHANGED");
 }
 async function archiveRaw(scope:Scope,owner:string,input:Awaited<ReturnType<typeof parseIntake>>){
  const {sid,story,language,files}=input;
  const photoCount=files.filter(f=>f.kind==="photos").length;
  const audit=await rpc("bzs_trusted_intake_admit",{p_user:scope.userId,p_session:sid,p_kind:"create",p_details:{
   notice_version:NOTICE,language,photo_count:photoCount,includes_story:story.length>0,includes_voice:files.some(f=>f.kind==="voice")}});
  if(audit.seller_id!==owner)throw new BridgeFault(401,"SELLER_AUTH_REQUIRED");
  const attempt=id(audit.attempt_id);
  const plan=await rpc("bzs_trusted_raw_plan",{p_user:scope.userId,p_session:sid,p_attempt:attempt,p_story:story,p_files:files.map(({file,...f})=>f)});
  if(!Array.isArray(plan.files)||plan.files.length!==files.length)throw new BridgeFault(502,"SUPABASE_INVALID_RESPONSE");
  for(const f of files){
   const item=plainObject(plan.files.find(v=>v?.slot===f.slot));
   const expectedPath=owner+"/"+sid+"/"+f.slot+"/"+f.sha256;
   if(item.object_key!==expectedPath||item.sha256!==f.sha256||item.bytes!==f.bytes)throw new BridgeFault(502,"SUPABASE_INVALID_RESPONSE");
   await checkConsent(scope,owner,sid);
   await immutableUpload(RAW_BUCKET,expectedPath,f.sha256,"application/octet-stream",new Uint8Array(await f.file.arrayBuffer()),()=>checkConsent(scope,owner,sid));
  }
  const done=await rpc("bzs_trusted_raw_finalize",{p_user:scope.userId,p_session:sid,p_attempt:attempt});
  if(done.phase!=="ARCHIVED"||done.session_id!==sid)throw new BridgeFault(503,"RAW_STORAGE_UNAVAILABLE");
 }
 async function handleListing(request:Request,scope:Scope,parts:string[],query:URLSearchParams){
  const owner=await identify(scope);const [,sidRaw,action]=parts;
  if(parts.length===1&&request.method==="POST"&&!query.size){
   const input=await parseIntake(request);await checkConsent(scope,owner,input.sid);await archiveRaw(scope,owner,input);
   await checkConsent(scope,owner,input.sid);
   const result=await ai.sessionView(owner,input.sid,-1,"session:create",input.form);await checkConsent(scope,owner,input.sid);
   return json(result,202);
  }
  const sid=session(sidRaw);await checkConsent(scope,owner,sid);
  if(parts.length===2&&request.method==="GET"&&!query.size){
   const result=await ai.sessionView(owner,sid,-1,"session:read");await checkConsent(scope,owner,sid);return json(result);
  }
  if(parts.length===3&&action==="prepared-image"&&request.method==="GET"){
   const rev=query.get("expected_revision");
   if(query.size!==1||rev===null||!/^(0|[1-9][0-9]*)$/.test(rev))throw new BridgeFault(422,"INVALID_LISTING_SCOPE");
   const image=await ai.image(owner,sid,revision(Number(rev)));await checkConsent(scope,owner,sid);return responseImage(image.bytes,image.mime);
  }
  if(parts.length!==3||query.size)throw new BridgeFault(404,"NOT_FOUND");
  const body=await readJson(request);const rev=revision(body.expected_revision);
  if(action==="answers"&&request.method==="PATCH"){
   exactKeys(body,["expected_revision","answers"]);object(body.answers);
   const result=await ai.sessionView(owner,sid,rev,"session:answer",body);await checkConsent(scope,owner,sid);return json(result);
  }
  if(action==="retry"&&request.method==="POST"){
   exactKeys(body,["expected_revision","skip_voice"]);
   if(body.skip_voice!==undefined&&typeof body.skip_voice!=="boolean")throw new BridgeFault(422,"INVALID_COMMAND");
   const admitted=await rpc("bzs_trusted_intake_admit",{p_user:scope.userId,p_session:sid,p_kind:"retry",p_details:{}});
   if(admitted.seller_id!==owner)throw new BridgeFault(401,"SELLER_AUTH_REQUIRED");
   await checkConsent(scope,owner,sid);
   const result=await ai.sessionView(owner,sid,rev,"session:retry",{expected_revision:rev,skip_voice:body.skip_voice??false});await checkConsent(scope,owner,sid);return json(result,202);
  }
  if(action==="approve"&&request.method==="POST"){
   exactKeys(body,["expected_revision","studio_reviewed"]);
   if(body.studio_reviewed!==undefined&&typeof body.studio_reviewed!=="boolean")throw new BridgeFault(422,"INVALID_COMMAND");
   const result=await ai.sessionView(owner,sid,rev,"session:approve",{expected_revision:rev,studio_reviewed:body.studio_reviewed??false});await checkConsent(scope,owner,sid);return json(result);
  }
  throw new BridgeFault(404,"NOT_FOUND");
 }
 return {
  matches(request:Request):boolean{const e=endpoint(request);return !!e&&matches(e.parts);},
  async handle(request:Request,scope:Scope):Promise<Response>{
   userId(scope.userId);
   const e=endpoint(request);if(!e||!matches(e.parts))throw new BridgeFault(404,"NOT_FOUND");
   const [root,a,b,c,d]=e.parts;
   if(root==="listing-sessions")return handleListing(request,scope,e.parts,e.query);
   if(e.query.size)throw new BridgeFault(422,"INVALID_COMMAND");
   if(a==="partners"&&c==="assets"&&request.method==="GET"){
    const args={p_user:scope.userId,p_seller:seller(b),p_asset:id(d)};
    const proof=await rpc("bzs_trusted_partner_asset",args);
    if(typeof proof.object_key!=="string"||typeof proof.mime_type!=="string"||!PARTNER_IMAGE_MIME.has(proof.mime_type))throw new BridgeFault(502,"SUPABASE_INVALID_RESPONSE");
    const hash=compareHash(proof.sha256);
    if(!proof.object_key.startsWith(args.p_seller+"/"))throw new BridgeFault(502,"INVALID_STORAGE_SCOPE");
    const bytes=await storageRead(PREPARED_BUCKET,proof.object_key,hash,proof.mime_type,MAX_IMAGE);
    // Recheck current authorization after retrieving bytes; never send raw assets.
    const current=await rpc("bzs_trusted_partner_asset",args);
    if(current.object_key!==proof.object_key||current.sha256!==proof.sha256)throw new BridgeFault(409,"MEDIA_RECEIPT_MISMATCH");
    return responseImage(bytes,proof.mime_type);
   }
   if(request.method!=="POST")throw new BridgeFault(405,"METHOD_NOT_ALLOWED");
   const owner=await identify(scope);const command=key(request);const body=await readJson(request);
   if(a==="catalogue"&&b==="import"){
    exactKeys(body,["session_id","session_revision"]);
    const sid=session(body.session_id),rev=revision(body.session_revision);await checkConsent(scope,owner,sid);const receipt=await ai.receipt(owner,sid,rev);
    return json(await rpc("bzs_trusted_receipt_import",{p_user:scope.userId,p_session:sid,p_revision:rev,p_key:command,p_raw_receipt:receipt.raw}));
   }
   if(a==="catalogue"&&c==="prepare-media"){
    exactKeys(body,["expected_revision"]);const expected=revision(body.expected_revision),catalog=id(b);
    const plan=await rpc("bzs_trusted_media_plan",{p_user:scope.userId,p_catalog:catalog,p_expected:expected,p_key:command});
    if(plan.replay===true)return json(plainObject(plan.product));
    if(plan.seller_id!==owner||plan.catalog_id!==catalog)throw new BridgeFault(502,"SUPABASE_INVALID_RESPONSE");
    const sid=session(plan.session_id),rev=revision(plan.source_revision),receiptHash=compareHash(plan.receipt_hash),expectedSha=compareHash(plan.expected_sha),journal=userId(plan.journal_id);
    const expectedPath=owner+"/"+sid+"/"+receiptHash+"/"+expectedSha;
    if(plan.object_key!==expectedPath)throw new BridgeFault(502,"INVALID_STORAGE_SCOPE");
    await checkConsent(scope,owner,sid);const receipt=await ai.receipt(owner,sid,rev);
    checkReceipt(receipt.data,owner,sid,rev);
    if(receipt.hash!==receiptHash||receipt.data.studio_image_url!==plan.source_ref||receipt.data.studio_sha256!==expectedSha)
     throw new BridgeFault(409,"AI_RECEIPT_CHANGED");
    await checkConsent(scope,owner,sid);const image=await ai.image(owner,sid,rev,expectedSha);
    await checkConsent(scope,owner,sid);await immutableUpload(PREPARED_BUCKET,expectedPath,image.sha,image.mime,image.bytes,()=>checkConsent(scope,owner,sid));
    return json(await rpc("bzs_trusted_media_finalize",{p_user:scope.userId,p_catalog:catalog,p_expected:expected,p_key:command,p_journal:journal,p_sha:image.sha,p_mime:image.mime,p_width:image.width,p_height:image.height,p_validation:image.validation}));
   }
   throw new BridgeFault(404,"NOT_FOUND");
  }
 };
}
/** Keep each complete bridge attempt below the free Edge wall-clock budget.
 * Abort network requests, never pretend an interrupted archive completed.
 * The durable Storage journal allows exact retries after a partial attempt.
 */
export function createMerchantBridge(config:Config,transport:typeof fetch=fetch){
 const validated=createBridgeOperation(config,transport);
 return {
  matches:validated.matches,
  handle(request:Request,scope:Scope){
   const deadline=AbortSignal.timeout(120_000);
   const scoped:typeof fetch=(input,init={})=>{
    const signal=AbortSignal.any([deadline,request.signal,...(init.signal?[init.signal]:[])]);
    // Prevent a recovery probe from starting after the original client or
    // whole-bridge deadline has already aborted.
    signal.throwIfAborted();
    return transport(input,{...init,signal});
   };
   return createBridgeOperation(config,scoped).handle(request,scope);
  }
 };
}
export type MerchantBridge=ReturnType<typeof createMerchantBridge>;
