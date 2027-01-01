import {test} from 'node:test';
import assert from 'node:assert/strict';
import {readFile,readdir} from 'node:fs/promises';
import {PGlite} from '@electric-sql/pglite';
import {createMerchantHandler} from '../functions/merchant/handler.ts';
import {createMerchantBridge} from '../functions/merchant/merchant_bridge.ts';
import {sha256} from '../functions/merchant/ai_gateway.ts';

const PROJECT="https://fixture.supabase.co",AI="https://gpu-fixture.invalid";
const APP=PROJECT+"/functions/v1/merchant/api/v2/";
const S1="11111111-1111-4111-8111-111111111111",S2="22222222-2222-4222-8222-222222222222",P1="44444444-4444-4444-8444-444444444444";
const SID="aaaa1111-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
const PNG=Uint8Array.from(Buffer.from('iVBORw0KGgoAAAANSUhEUgAAACgAAAAoCAIAAAADnC86AAAAL0lEQVR4nO3NAQ0AAAQAMMTRW08xbPYXeE53XKiTVSwWi8VisVgsFovFYrFY/DReapQBSSK965AAAAAASUVORK5CYII=','base64'));
const VOICE=new Uint8Array([82,73,70,70,1,2,3,4]); // synthetic bytes, no ASR claim
const secret="sb_secret_test_fixture";
const publishable="sb_publishable_test_fixture";
const users={tok1:S1,tok2:S2,partner1:P1};

async function fixture(){
 const db=new PGlite();
 await db.exec(`CREATE ROLE anon NOLOGIN; CREATE ROLE authenticated NOLOGIN; CREATE ROLE service_role NOLOGIN;
 CREATE SCHEMA auth; CREATE TABLE auth.users(id UUID PRIMARY KEY);
 CREATE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS $$ SELECT nullif(current_setting('request.jwt.claim.sub',true),'')::uuid $$;
 INSERT INTO auth.users VALUES ('${S1}'),('${S2}'),('${P1}');
 CREATE SCHEMA storage; CREATE TABLE storage.buckets(id TEXT PRIMARY KEY,name TEXT NOT NULL,public BOOLEAN NOT NULL,file_size_limit BIGINT,allowed_mime_types TEXT[]);
 CREATE TABLE storage.objects(id UUID DEFAULT gen_random_uuid(),bucket_id TEXT REFERENCES storage.buckets(id),name TEXT,UNIQUE(bucket_id,name));
 ALTER TABLE storage.buckets ENABLE ROW LEVEL SECURITY;ALTER TABLE storage.objects ENABLE ROW LEVEL SECURITY;`);
 for(const file of (await readdir(new URL('../migrations/',import.meta.url))).filter(f=>f.endsWith('.sql')).sort())
   await db.exec(await readFile(new URL('../migrations/'+file,import.meta.url),'utf8'));
 await db.exec(`INSERT INTO bzs_private.commerce_enrollments VALUES('s1','p1'),('s2','p2');
 INSERT INTO bzs_private.seller_principals(user_id,seller_id) VALUES('${S1}','s1'),('${S2}','s2');
 INSERT INTO bzs_private.partner_principals(user_id,partner_id) VALUES('${P1}','p1');`);
 const pair=await crypto.subtle.generateKey("Ed25519",true,["sign","verify"]);
 const files=new Map(),calls=[],nonces=new Set();
 const flags={badMarker:false,badHash:false,badStorage:false,failUpload:false,
  loseAckBucket:null,loseBeforeCommit:false,afterLostAck:null,badReadMime:false,afterReadback:null};
 const hash=await sha256(PNG);let state=null;
 const rawReceipt={catalog_id:"new-pot",seller_id:"s1",source_session_id:SID,session_revision:2,draft_version:3,status:"LOCAL_LISTING_SAVED",
  external_marketplace_status:"NOT_SUBMITTED",product_name:"Clay pot",description_en:"Handmade clay pot",category:"Pottery",domain_code:"ONDC:RET16",
  final_price_inr:100.50,stock_count:3,studio_image_url:"/storage/products/pot/marketplace/prepared.png",studio_sha256:hash,materials:["Clay"],
  private_story:"private evidence not for commerce"};
 const transport=async (input,init={})=>{
  const u=new URL(String(input));const headers=new Headers(init.headers);const method=init.method??"GET";
  calls.push({origin:u.origin,path:u.pathname,method,hasService:headers.get("apikey")===secret});
  assert.equal(init.redirect,"error");
  if(u.origin===PROJECT){
   const bearer=headers.get("Authorization"),actor=users[bearer?.replace("Bearer ","")];
   if(u.pathname==="/auth/v1/user"){
    assert.equal(headers.get("apikey"),publishable);
    return actor?Response.json({id:actor,role:"authenticated",user_metadata:{seller_id:"attacker"}}):Response.json({message:"unauthorized"},{status:401});
   }
   if(u.pathname.startsWith("/rest/v1/rpc/")){
    const name=u.pathname.split("/").at(-1);assert.match(name,/^bzs_[a-z_]+$/);
    const args=JSON.parse(init.body);const keys=Object.keys(args);
    assert.ok(keys.every(x=>/^p_[a-z_]+$/.test(x)));
    await db.exec("RESET ROLE");
    if(headers.get("apikey")===secret){
     assert.equal(bearer,null,"new secret keys go only in apikey");await db.exec("SET ROLE service_role");
    }else{
     assert.ok(actor);assert.equal(headers.get("apikey"),publishable);
     await db.query("SELECT set_config('request.jwt.claim.sub',$1,false)",[actor]);await db.exec("SET ROLE authenticated");
    }
    try{
     const q="SELECT public."+name+"("+keys.map((k,i)=>k+"=>$"+(i+1)).join(",")+") AS value";
     const params=keys.map(k=>args[k]!==null&&typeof args[k]==="object"?JSON.stringify(args[k]):args[k]);
     const result=await db.query(q,params);return Response.json(result.rows[0].value);
    }catch(e){return Response.json({message:e.message},{status:400});}
    finally{await db.exec("RESET ROLE");}
   }
   if(u.pathname.startsWith("/storage/v1/object/")){
    assert.equal(headers.get("apikey"),secret);assert.equal(bearer,null);
    const parts=u.pathname.replace("/storage/v1/object/","").split("/");const read=parts[0]==="authenticated";if(read)parts.shift();
    const bucket=parts.shift(),path=parts.join("/");const exact=bucket+"/"+path;
    assert.ok(["bzs-raw","bzs-prepared"].includes(bucket));
    if(read){const file=files.get(exact);if(!file)return Response.json({},{status:404});
     if(flags.afterReadback)await flags.afterReadback();
     return new Response(flags.badStorage?new Uint8Array([1,2,3]):file.bytes,{headers:{"Content-Type":flags.badReadMime?"text/plain":file.mime}});}
    assert.equal(method,"POST");assert.equal(headers.get("x-upsert"),"false");
    if(flags.failUpload)return Response.json({message:"provider failure"},{status:503});
    if(files.has(exact))return Response.json({statusCode:"409"},{status:400});
    if(flags.loseAckBucket===bucket&&flags.loseBeforeCommit)throw new TypeError("synthetic connection lost before commit");
    files.set(exact,{bytes:new Uint8Array(init.body),mime:headers.get("Content-Type")});
    await db.exec("RESET ROLE");await db.query("INSERT INTO storage.objects(bucket_id,name) VALUES($1,$2)",[bucket,path]);
    if(flags.loseAckBucket===bucket){
     if(flags.afterLostAck)await flags.afterLostAck();
     throw new TypeError("synthetic connection lost after commit");
    }
    return Response.json({Key:exact});
   }
  }
  if(u.origin===AI){
   assert.equal(headers.get("apikey"),null);assert.equal(headers.get("Authorization")?.startsWith("Bearer "),true);
   const [h,p,s]=headers.get("Authorization").slice(7).split(".");
   const header=JSON.parse(Buffer.from(h,"base64url"));const claims=JSON.parse(Buffer.from(p,"base64url"));
   assert.deepEqual(header,{alg:"EdDSA",typ:"baazarsetu-listing+jwt",kid:"fixture-key"});
   assert.equal(await crypto.subtle.verify("Ed25519",pair.publicKey,Buffer.from(s,"base64url"),new TextEncoder().encode(h+"."+p)),true);
   assert.equal(claims.method,method);assert.equal(claims.path,u.pathname);assert.equal(claims.iss,"baazarsetu-commerce-gateway");
   assert.equal(nonces.has(claims.jti),false);nonces.add(claims.jti);
   if(claims.sub!=="s1")return Response.json({detail:"denied"},{status:403});
   const sid=claims.sid;
   if(claims.op==="session:create"){
    const archived=await db.query("SELECT phase FROM bzs_private.intake_sessions WHERE session_id=$1",[sid]);
    assert.equal(archived.rows[0].phase,"ARCHIVED","never send an incomplete archive to AI");
    const form=init.body;assert.equal(form.get("language"),"mr");assert.equal(form.get("story_text"),"fixture craft");
    assert.deepEqual(new Uint8Array(await form.get("photos").arrayBuffer()),PNG);
    assert.deepEqual(new Uint8Array(await form.get("voice").arrayBuffer()),VOICE);
    state={session_id:sid,revision:1,status:"READY_TO_APPROVE",studio_url:"/api/v2/listing-sessions/"+sid+"/prepared-image?expected_revision=1",story_text:"fixture craft"};
    return Response.json(state,{status:202});
   }
   if(!state||state.session_id!==sid)return Response.json({},{status:404});
   if(claims.op==="session:approve"){
    assert.equal(JSON.parse(init.body).studio_reviewed,true);
    state={...state,revision:2,status:"APPROVED_LOCAL",receipt:rawReceipt,studio_url:"/api/v2/listing-sessions/"+sid+"/prepared-image?expected_revision=2"};
    return Response.json(state);
   }
   if(claims.op==="receipt:read"){
    assert.equal(u.searchParams.get("expected_revision"),"2");assert.equal(claims.rev,2);return Response.json(rawReceipt);
   }
   if(claims.op==="asset:read"){
    assert.equal(String(claims.rev),u.searchParams.get("expected_revision"));
    return new Response(PNG,{headers:{"Content-Type":"image/png","X-Prepared-SHA256":flags.badHash?"0".repeat(64):hash,"X-Prepared-Width":"40","X-Prepared-Height":"40","X-Prepared-Validation":flags.badMarker?"unknown":"decoded-no-private-metadata-v1"}});
   }
   return Response.json(state);
  }
  throw new Error("Unexpected external origin "+u.origin);
 };
 const bridge=createMerchantBridge({projectUrl:PROJECT,publishableKey:publishable,serviceKey:secret,ai:{origin:AI,key:pair.privateKey,keyId:"fixture-key"}},transport);
 const handle=createMerchantHandler({url:PROJECT,publishableKey:publishable},transport,bridge);
 return {db,handle,files,calls,flags,hash};
}
function req(path,body,token="tok1",command="cmd",method,signal){
 const headers={Authorization:"Bearer "+token,"Idempotency-Key":command};
 if(body!==undefined&&!(body instanceof FormData))headers["Content-Type"]="application/json";
 return new Request(APP+path,{method:method??(body===undefined?"GET":"POST"),headers,signal,body:body===undefined?undefined:body instanceof FormData?body:JSON.stringify(body)});
}
function intake(notice="artisan-intake-v2-storage",sid=SID){
 const f=new FormData();f.set("session_id",sid);f.set("language","mr");f.set("story_text","fixture craft");f.set("intake_notice",notice);
 f.append("photos",new Blob([PNG],{type:"image/png"}),"phone-private-filename.png");
 f.append("voice",new Blob([VOICE],{type:"audio/wav"}),"phone-private-audio.wav");return f;
}
async function success(handle,request,expected=200){const r=await handle(request);if(r.status!==expected)assert.fail("Expected "+expected+" got "+r.status+" "+await r.text());return r;}
test("actual SQL + Edge + simulated providers: private archive through AI approval/import/prepared media/partner publication",async t=>{
 const f=await fixture();t.after(()=>f.db.close());const {handle,db}=f;
 const created=await (await success(handle,req("listing-sessions",intake()),202)).json();
 assert.equal(created.status,"READY_TO_APPROVE");assert.equal(f.files.size,2);
 const audit=(await db.query("SELECT notice_version FROM bzs_private.intake_authorizations")).rows[0];assert.equal(audit.notice_version,"artisan-intake-v2-storage");
 assert.equal((await handle(req("listing-sessions/"+SID,undefined,"tok2"))).status,404);
 const approved=await (await success(handle,req("listing-sessions/"+SID+"/approve",{expected_revision:1,studio_reviewed:true}))).json();
 assert.equal(approved.receipt.studio_image_url,approved.studio_url);assert.equal(approved.receipt.private_story,undefined);
 const reference={session_id:SID,session_revision:2};
 const imported=await (await success(handle,req("commerce/catalogue/import",reference,"tok1","import"))).json();
 assert.equal(imported.unit_price_paise,10050);assert.equal(imported.seller_id,"s1");
 assert.equal(imported.name,"Clay pot");assert.equal(imported.description,"Handmade clay pot");
 assert.equal(imported.category,"Pottery");assert.equal(imported.domain_code,"ONDC:RET16");
 assert.deepEqual(imported.materials,["Clay"]);assert.equal(imported.on_hand,3);
 assert.equal(imported.receipt_json,undefined);
 assert.equal((await handle(req("commerce/catalogue/import",reference,"tok2","wrong-seller"))).status,404);
 f.flags.badMarker=true;
 assert.equal((await handle(req("commerce/catalogue/new-pot/prepare-media",{expected_revision:1},"tok1","media"))).status,502);
 f.flags.badMarker=false;f.flags.badHash=true;
 assert.equal((await handle(req("commerce/catalogue/new-pot/prepare-media",{expected_revision:1},"tok1","media"))).status,502);
 f.flags.badHash=false;
 const prepared=await (await success(handle,req("commerce/catalogue/new-pot/prepare-media",{expected_revision:1},"tok1","media"))).json();
 assert.equal(prepared.prepared_asset.sha256,f.hash);assert.equal(prepared.revision,2);assert.equal(f.files.size,3);
 const aiCount=f.calls.filter(c=>c.origin===AI).length;
 const replay=await (await success(handle,req("commerce/catalogue/new-pot/prepare-media",{expected_revision:1},"tok1","media"))).json();
 assert.deepEqual(replay,prepared);assert.equal(f.calls.filter(c=>c.origin===AI).length,aiCount);
 const assetPath="commerce/partners/s1/assets/"+prepared.prepared_asset.asset_id;
 assert.equal((await handle(req(assetPath,undefined,"partner1"))).status,404);
 const intent=await (await success(handle,req("commerce/catalogue/new-pot/visibility",{visible:true,expected_revision:2},"tok1","publish"))).json();
 assert.equal(intent.product.status,"SUBMISSION_PENDING");
 const bytes=new Uint8Array(await (await success(handle,req(assetPath,undefined,"partner1"))).arrayBuffer());assert.deepEqual(bytes,PNG);
 f.flags.badStorage=true;assert.equal((await handle(req(assetPath,undefined,"partner1"))).status,502);f.flags.badStorage=false;
 assert.ok(f.calls.filter(c=>c.origin===AI).every(c=>!c.hasService));
 const saved=(await db.query("SELECT receipt_json::jsonb AS value FROM bzs_private.commerce_products")).rows[0].value;
 assert.equal(saved.private_story,undefined);
 assert.equal(saved.description_en,"Handmade clay pot");
 assert.equal(saved.product_name,"Clay pot");assert.equal(saved.final_price_inr,100.50);
 const buyer=(await db.query("SELECT bzs_private.public_product('s1','new-pot') AS value")).rows[0].value;
 assert.equal(buyer.description,"Handmade clay pot");assert.equal(buyer.name,"Clay pot");
 assert.equal(buyer.source_session_id,undefined);assert.equal(buyer.receipt_hash,undefined);
 assert.equal(buyer.private_story,undefined);
});
test("invalid consent, upload failure and rejected auth never send intake to AI",async t=>{
 const f=await fixture();t.after(()=>f.db.close());
 assert.equal((await f.handle(req("listing-sessions",intake("artisan-intake-v1")))).status,422);
 assert.equal(f.files.size,0);
 assert.equal((await f.handle(req("listing-sessions",intake(),"invalid-token"))).status,401);
 f.flags.failUpload=true;
 assert.equal((await f.handle(req("listing-sessions",intake()))).status,503);
 assert.equal(f.calls.filter(c=>c.origin===AI).length,0);
 assert.equal(storageCalls(f,"bzs-raw","GET").length,0,"explicit provider failure is not eligible for an ambiguous-ACK probe");
 assert.equal((await f.db.query("SELECT phase FROM bzs_private.intake_sessions")).rows[0].phase,"PLANNED");
 f.flags.failUpload=false;
 await success(f.handle,req("listing-sessions",intake()),202);
 assert.equal(f.calls.filter(c=>c.origin===AI).length,1);
});

test("seller privacy withdrawal prevents further AI calls, leaves archived evidence pending review",async t=>{
 const f=await fixture();t.after(()=>f.db.close());
 await success(f.handle,req("listing-sessions",intake()),202);
 const pri=await (await success(f.handle,req("commerce/privacy"))).json();
 assert.equal(pri[0].status,"ACTIVE");assert.equal(pri[0].session_id,SID);
 const denied=await f.handle(req("commerce/privacy/withdraw",{session_id:SID,confirmed:true},"tok2","foreign"));
 assert.equal(denied.status,404);
 const noConfirm=await f.handle(req("commerce/privacy/withdraw",{session_id:SID,confirmed:false},"tok1","no-confirm"));
 assert.equal(noConfirm.status,422);
 const paused=await (await success(f.handle,req("commerce/privacy/withdraw",{session_id:SID,confirmed:true},"tok1","withdraw"))).json();
 assert.equal(paused.status,"PAUSED_PENDING_REVIEW");
 const callsBefore=f.calls.filter(c=>c.origin===AI).length;
 for(const request of [
  req("listing-sessions",intake()),
  req("listing-sessions/"+SID),
  req("listing-sessions/"+SID+"/prepared-image?expected_revision=1"),
  req("listing-sessions/"+SID+"/answers",{expected_revision:1,answers:{}},"tok1","answer","PATCH"),
  req("listing-sessions/"+SID+"/retry",{expected_revision:1,skip_voice:true}),
  req("listing-sessions/"+SID+"/approve",{expected_revision:1,studio_reviewed:true}),
  req("commerce/catalogue/import",{session_id:SID,session_revision:2},"tok1","import")
 ]){
  const response=await f.handle(request);
  assert.equal(response.status,409);
  assert.equal((await response.json()).detail,"AI_CONSENT_WITHDRAWN");
 }
 assert.equal(f.calls.filter(c=>c.origin===AI).length,callsBefore);
 assert.equal(f.files.size,2);
 assert.equal((await (await success(f.handle,req("commerce/privacy"))).json())[0].status,"PAUSED_PENDING_REVIEW");
});


/** Count provider calls by method and the actual bucket, not the client payload. */
function storageCalls(f,bucket,method){
 return f.calls.filter(c=>c.origin===PROJECT&&c.path.includes("/"+bucket+"/")&&c.method===method);
}
/** Read the persisted journal rather than mistaking a 202 response for durable storage. */
async function phase(f){
 return (await f.db.query("SELECT phase FROM bzs_private.intake_sessions WHERE session_id=$1",[SID])).rows[0]?.phase;
}

test("ambiguous upload ACK losses for both raw originals recover in one intake without repeating POST",async t=>{
 const f=await fixture();t.after(()=>f.db.close());
 f.flags.loseAckBucket="bzs-raw";
 await success(f.handle,req("listing-sessions",intake()),202);
 assert.equal(await phase(f),"ARCHIVED");
 assert.equal(storageCalls(f,"bzs-raw","POST").length,2);
 assert.equal(storageCalls(f,"bzs-raw","GET").length,2);
 assert.equal(f.files.size,2);
 assert.equal(f.calls.filter(c=>c.origin===AI).length,1);
});

test("lost ACK before commit fails closed; same UUID and manifest later recover",async t=>{
 const f=await fixture();t.after(()=>f.db.close());
 f.flags.loseAckBucket="bzs-raw";f.flags.loseBeforeCommit=true;
 assert.equal((await f.handle(req("listing-sessions",intake()))).status,503);
 assert.equal(await phase(f),"PLANNED");assert.equal(f.files.size,0);
 assert.equal(storageCalls(f,"bzs-raw","POST").length,1);
 assert.equal(storageCalls(f,"bzs-raw","GET").length,1);
 assert.equal(f.calls.filter(c=>c.origin===AI).length,0);
 const before=storageCalls(f,"bzs-raw","POST").length;
 const foreign=await f.handle(req("listing-sessions",intake(),"tok2"));
 assert.equal(foreign.status,404);
 const changed=intake();changed.set("story_text","different");
 assert.equal((await f.handle(req("listing-sessions",changed))).status,409);
 assert.equal(storageCalls(f,"bzs-raw","POST").length,before);
 f.flags.loseAckBucket=null;
 await success(f.handle,req("listing-sessions",intake()),202);
 assert.equal(await phase(f),"ARCHIVED");assert.equal(f.files.size,2);
 assert.equal(f.calls.filter(c=>c.origin===AI).length,1);
});

test("lost ACK then wrong SHA readback cannot finalize raw evidence",async t=>{
 const f=await fixture();t.after(()=>f.db.close());
 f.flags.loseAckBucket="bzs-raw";f.flags.badStorage=true;
 const response=await f.handle(req("listing-sessions",intake()));
 assert.equal(response.status,502);assert.equal((await response.json()).detail,"STORAGE_MEDIA_CHANGED");
 assert.equal(await phase(f),"PLANNED");assert.equal(f.files.size,1);
 assert.equal(f.calls.filter(c=>c.origin===AI).length,0);
});

test("lost ACK then mismatched MIME cannot finalize raw evidence",async t=>{
 const f=await fixture();t.after(()=>f.db.close());
 f.flags.loseAckBucket="bzs-raw";f.flags.badReadMime=true;
 assert.equal((await f.handle(req("listing-sessions",intake()))).status,502);
 assert.equal(await phase(f),"PLANNED");
 assert.equal(f.calls.filter(c=>c.origin===AI).length,0);
});

test("withdrawal after committed upload and lost ACK blocks recovery read and further dispatch",async t=>{
 const f=await fixture();t.after(()=>f.db.close());
 f.flags.loseAckBucket="bzs-raw";
 f.flags.afterLostAck=()=>success(f.handle,req("commerce/privacy/withdraw",{session_id:SID,confirmed:true},"tok1","withdraw-during-write"));
 const response=await f.handle(req("listing-sessions",intake()));
 assert.equal(response.status,409);
 assert.equal((await response.json()).detail,"AI_CONSENT_WITHDRAWN");
 assert.equal(await phase(f),"PLANNED");assert.equal(f.files.size,1);
 assert.equal(storageCalls(f,"bzs-raw","GET").length,0);
 assert.equal(f.calls.filter(c=>c.origin===AI).length,0);
});

test("client disconnect after committed upload prevents another provider call",async t=>{
 const f=await fixture();t.after(()=>f.db.close());
 const controller=new AbortController();
 f.flags.loseAckBucket="bzs-raw";f.flags.afterLostAck=()=>controller.abort();
 const response=await f.handle(req("listing-sessions",intake(),"tok1","cmd",undefined,controller.signal));
 assert.equal(response.status,503);
 assert.equal(await phase(f),"PLANNED");assert.equal(f.files.size,1);
 assert.equal(storageCalls(f,"bzs-raw","GET").length,0);
 assert.equal(f.calls.at(-1).method,"POST");
 assert.ok(f.calls.at(-1).path.includes("/bzs-raw/"));
 assert.equal(f.calls.filter(c=>c.origin===AI).length,0);
});

test("prepared image ACK loss also recovers exactly once and replay does not fetch AI again",async t=>{
 const f=await fixture();t.after(()=>f.db.close());
 await success(f.handle,req("listing-sessions",intake()),202);
 await success(f.handle,req("listing-sessions/"+SID+"/approve",{expected_revision:1,studio_reviewed:true}));
 await success(f.handle,req("commerce/catalogue/import",{session_id:SID,session_revision:2},"tok1","import"));
 f.flags.loseAckBucket="bzs-prepared";
 const prepare=()=>req("commerce/catalogue/new-pot/prepare-media",{expected_revision:1},"tok1","media");
 const result=await (await success(f.handle,prepare())).json();
 assert.equal(result.prepared_asset.sha256,f.hash);assert.equal(result.revision,2);
 assert.equal(storageCalls(f,"bzs-prepared","POST").length,1);
 assert.equal(storageCalls(f,"bzs-prepared","GET").length,1);
 const calls=f.calls.filter(c=>c.origin===AI).length;
 assert.deepEqual(await (await success(f.handle,prepare())).json(),result);
 assert.equal(f.calls.filter(c=>c.origin===AI).length,calls);
 assert.equal(f.files.size,3);
});


test("withdrawal during recovery readback fails closed before further files or AI dispatch",async t=>{
 const f=await fixture();t.after(()=>f.db.close());
 f.flags.loseAckBucket="bzs-raw";
 f.flags.afterReadback=()=>success(f.handle,req("commerce/privacy/withdraw",{session_id:SID,confirmed:true},"tok1","withdraw-during-readback"));
 const response=await f.handle(req("listing-sessions",intake()));
 assert.equal(response.status,409);
 assert.equal((await response.json()).detail,"AI_CONSENT_WITHDRAWN");
 assert.equal(await phase(f),"PLANNED");assert.equal(f.files.size,1);
 assert.equal(storageCalls(f,"bzs-raw","GET").length,1);
 assert.equal(storageCalls(f,"bzs-raw","POST").length,1);
 assert.equal(f.calls.filter(c=>c.origin===AI).length,0);
});
