import {readFile,readdir} from 'node:fs/promises';
import assert from 'node:assert/strict';
import {PGlite} from '@electric-sql/pglite';

export const ORIGIN='https://workflowfixture.supabase.co';
export const PUBLIC_KEY='sb_publishable_workflowfixture123';
export const S1='11111111-1111-4111-8111-111111111111', S2='22222222-2222-4222-8222-222222222222', PARTNER='44444444-4444-4444-8444-444444444444';
const token='fixture-browser-token'; // not a real JWT, accepted by the local transport only
const email='partner@workflow.invalid',password='local-fixture-only';

/** Start an in-memory SQL instance. The Auth/HTTP layer is simulated; every commerce RPC is real. */
export async function createWorkflowFixture(){
 const db=new PGlite();
 try{
 await db.exec(`CREATE ROLE anon NOLOGIN; CREATE ROLE authenticated NOLOGIN; CREATE ROLE service_role NOLOGIN;
 CREATE SCHEMA auth; CREATE TABLE auth.users(id UUID PRIMARY KEY);
 CREATE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS $$ SELECT nullif(current_setting('request.jwt.claim.sub',true),'')::uuid $$;
 INSERT INTO auth.users VALUES ('${S1}'),('${S2}'),('${PARTNER}');
 CREATE SCHEMA storage; CREATE TABLE storage.buckets(id TEXT PRIMARY KEY,name TEXT NOT NULL,public BOOLEAN NOT NULL,file_size_limit BIGINT,allowed_mime_types TEXT[]);
 CREATE TABLE storage.objects(id UUID DEFAULT gen_random_uuid(),bucket_id TEXT REFERENCES storage.buckets(id),name TEXT,UNIQUE(bucket_id,name));
 ALTER TABLE storage.buckets ENABLE ROW LEVEL SECURITY; ALTER TABLE storage.objects ENABLE ROW LEVEL SECURITY;`);
 for(const file of (await readdir(new URL('../migrations/',import.meta.url))).filter(x=>x.endsWith('.sql')).sort())
  await db.exec(await readFile(new URL('../migrations/'+file,import.meta.url),'utf8'));
 let index=0;const ids=[S1,S2,PARTNER];
 const seed=(await readFile(new URL('../simulator/seed-staging.sql',import.meta.url),'utf8')).replaceAll('00000000-0000-0000-0000-000000000000',()=>ids[index++]).replace('NOT_CONFIRMED','DEDICATED_SYNTHETIC_PROJECT_CONFIRMED');
 assert.equal(index,3);await db.exec(seed);
 }catch(e){await db.close();throw e;}
 // A shared PGlite connection needs serialization when browser refresh calls are concurrent.
 // Each synthetic actor receives its own explicitly bound claim; no stale role is reused.
 let tail=Promise.resolve(),signedIn=false;
 const calls=[];
 function serial(fn){const run=tail.then(fn);tail=run.catch(()=>{});return run;}
 async function sql(user,query,args=[]){
  return serial(async()=>{
   await db.exec('RESET ROLE');
   if(user){await db.query("SELECT set_config('request.jwt.claim.sub',$1,false)",[user]);await db.exec('SET ROLE authenticated');}
   try{return (await db.query(query,args)).rows[0]?.value;}
   finally{await db.exec('RESET ROLE');}
  });
 }
 const seller=(query,args=[],user=S1)=>sql(user,query,args);
 const partner=(query,args=[])=>sql(PARTNER,query,args);
 const admin=(query,args=[])=>sql(null,query,args);
 async function transport(input,init){
  const url=new URL(String(input)),headers=new Headers(init.headers);
  assert.equal(url.origin,ORIGIN);assert.equal(init.method,'POST');assert.equal(headers.get('apikey'),PUBLIC_KEY);
  const body=JSON.parse(init.body??'{}');calls.push(url.pathname+(body.p_action?':'+body.p_action:''));
  try{
   if(url.pathname==='/auth/v1/token'){
    if(body.email!==email||body.password!==password)return Response.json({message:'INVALID_LOGIN'},{status:401});
    signedIn=true;return Response.json({access_token:token,token_type:'bearer'});
   }
   if(!signedIn||headers.get('authorization')!=='Bearer '+token)return Response.json({message:'UNAUTHORIZED'},{status:401});
   if(url.pathname==='/auth/v1/logout'){signedIn=false;return new Response(null,{status:204});}
   if(url.pathname==='/rest/v1/rpc/bzs_simulator_scope')return Response.json(await partner('SELECT bzs_simulator_scope() AS value'));
   if(url.pathname==='/rest/v1/rpc/bzs_simulator_action'){
    const data=await partner('SELECT bzs_simulator_action($1,$2,$3,$4,$5,$6::jsonb) AS value',[body.p_seller,body.p_action,body.p_target,body.p_case,body.p_key,JSON.stringify(body.p_body)]);
    return Response.json(data);
   }
   throw Error('Unexpected fixture request');
  }catch(e){return Response.json({message:/^[A-Z0-9_]+$/.test(e.message)?e.message:'FIXTURE_REQUEST_FAILED'},{status:400});}
 }
 /** Seed a synthetic prepared image on an otherwise normal product; the real seller publication RPC validates it. */
 async function prepareFixtureListing(){
  const png=Uint8Array.from(Buffer.from('iVBORw0KGgoAAAANSUhEUgAAACgAAAAoCAIAAAADnC86AAAAL0lEQVR4nO3NAQ0AAAQAMMTRW08xbPYXeE53XKiTVSwWi8VisVgsFovFYrFY/DReapQBSSK965AAAAAASUVORK5CYII=','base64'));
  await admin(`UPDATE bzs_private.commerce_products SET status='LOCAL_APPROVED',external_id=NULL,
   receipt_json=(receipt_json::jsonb||'{"studio_image_url":"/fixture/prepared.png"}'::jsonb)::text WHERE seller_id='sim-clay' AND catalog_id='sim-pot'`);
  await admin("INSERT INTO bzs_private.commerce_assets(seller_id,catalog_id,asset_id,sha256,mime_type,width,height,data,receipt_hash) VALUES ('sim-clay','sim-pot','sim-test-asset',encode(sha256($1::bytea),'hex'),'image/png',40,40,$1::bytea,'sim-fixture-pot')",[png]);
  return seller("SELECT bzs_visibility_request('sim-pot','seller-publish',$1::jsonb) AS value",[JSON.stringify({expected_revision:1,visible:true})]);
 }
 return {seller,partner,admin,transport,prepareFixtureListing,calls,email,password,close:async()=>{await tail;await db.close();}};
}
