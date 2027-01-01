// Disposable proposal-only SQL + actual bounded byte-proof tests.
// These tests never use real Supabase credentials, Storage or devices.
import {test} from 'node:test';
import assert from 'node:assert/strict';
import {readFile,readdir,mkdtemp,rm} from 'node:fs/promises';
import {tmpdir} from 'node:os';
import {join} from 'node:path';
import {PGlite} from '@electric-sql/pglite';
import {stagedMediaProof} from '../proposals/staged_media_proof.ts';

const S1='11111111-1111-4111-8111-111111111111',S2='22222222-2222-4222-8222-222222222222';
const SID='aaaa1111-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
const FIXTURE_ROLE='bzs_checkpoint_fixture_worker';
const MIME='application/octet-stream', STAGE_MAX=8*1024*1024, INITIAL_BYTES=2*STAGE_MAX+12;
const SID2='bbbb1111-bbbb-4bbb-8bbb-bbbbbbbbbbbb', SID3='cccc1111-cccc-4ccc-8ccc-cccccccccccc';
const MEDIA=[new Uint8Array([1,2,3,4]),new Uint8Array([82,73,70,70,1,2,3,4])];
const FN={
 snapshot:'staged_snapshot_v1', plan:'staged_plan_slot_v1', reject:'staged_reject_open_v1',
 verify:'staged_verify_slot_v1', promote:'staged_promote_slot_v1', finalize:'staged_finalize_v1',
 begin:'staged_manifest_begin_v2',quota:'quota_snapshot_v1',fence:'quota_fence_capability_v1',
 abandon:'quota_abandon_manifest_v1',reconcile:'quota_reconcile_v1',
};

/** Produce the same bounded server byte-proof type that the proposal accepts. */
function objectResponse(bytes=MEDIA[0],headers={}){
 return new Response(bytes,{headers:{'Content-Type':MIME,...headers}});
}

/** One disposable SQL database with real existing migrations, optional file-backed
 * persistence and a separate NOLOGIN test worker role. No proposal RPC is public. */
async function fixture(t,{persistent=false,quota=false,mode='STAGED',globalLimit=10*INITIAL_BYTES,sellerLimit=globalLimit}={}){
 const dir=persistent?await mkdtemp(join(tmpdir(),'bzs-checkpoint-pg-')):null;
 let db=persistent?new PGlite(dir):new PGlite();
 t.after(async()=>{await db.close();if(dir)await rm(dir,{recursive:true,force:true});});
 await db.exec(`CREATE ROLE anon NOLOGIN;CREATE ROLE authenticated NOLOGIN;CREATE ROLE service_role NOLOGIN;
 CREATE ROLE ${FIXTURE_ROLE} NOLOGIN;
 CREATE SCHEMA auth; CREATE TABLE auth.users(id UUID PRIMARY KEY);
 CREATE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS $$ SELECT nullif(current_setting('request.jwt.claim.sub',true),'')::uuid $$;
 INSERT INTO auth.users VALUES ('${S1}'),('${S2}');
 CREATE SCHEMA storage; CREATE TABLE storage.buckets(id TEXT PRIMARY KEY,name TEXT NOT NULL,public BOOLEAN NOT NULL,file_size_limit BIGINT,allowed_mime_types TEXT[]);
 CREATE TABLE storage.objects(id UUID DEFAULT gen_random_uuid(),bucket_id TEXT REFERENCES storage.buckets(id),name TEXT,UNIQUE(bucket_id,name));
 ALTER TABLE storage.buckets ENABLE ROW LEVEL SECURITY;ALTER TABLE storage.objects ENABLE ROW LEVEL SECURITY;`);
 for(const file of (await readdir(new URL('../migrations/',import.meta.url))).filter(f=>f.endsWith('.sql')).sort())
  await db.exec(await readFile(new URL('../migrations/'+file,import.meta.url),'utf8'));
 assert.equal((await db.query("SELECT count(*)::int AS n FROM pg_proc WHERE proname LIKE 'staged_%_v1'")).rows[0].n,0);
 await db.exec(await readFile(new URL('../proposals/manifest_checkpoint_v1.sql',import.meta.url),'utf8'));
 if(quota){
  await db.exec(await readFile(new URL('../proposals/transport_mode_quota_v1.sql',import.meta.url),'utf8'));
  await db.exec(await readFile(new URL('../proposals/privacy_snapshot_fence_v1.sql',import.meta.url),'utf8'));
 }
 // The proposal never creates or grants access to an actual staging bucket.
 // Only this local synthetic provider creates the metadata fixtures.
 await db.exec(`INSERT INTO storage.buckets VALUES ('bzs-raw-staged','bzs-raw-staged',false,8388608,ARRAY['application/octet-stream']);
 INSERT INTO bzs_private.commerce_enrollments VALUES('s1','p1'),('s2','p2');
 INSERT INTO bzs_private.seller_principals(user_id,seller_id) VALUES('${S1}','s1'),('${S2}','s2');
 GRANT USAGE ON SCHEMA bzs_private TO ${FIXTURE_ROLE};
 GRANT EXECUTE ON FUNCTION bzs_private.staged_snapshot_v1(UUID,TEXT,TEXT),
 bzs_private.staged_plan_slot_v1(UUID,TEXT,TEXT,INTEGER,TEXT),
 bzs_private.staged_reject_open_v1(UUID,TEXT,TEXT,UUID,TEXT),
 bzs_private.staged_verify_slot_v1(UUID,TEXT,TEXT,UUID,TEXT,TEXT,INTEGER,TEXT),
 bzs_private.staged_promote_slot_v1(UUID,TEXT,TEXT,UUID,TEXT,TEXT,INTEGER,TEXT),
 bzs_private.staged_finalize_v1(UUID,TEXT,TEXT) TO ${FIXTURE_ROLE};`);
 if(quota){
  await db.query('INSERT INTO bzs_private.upload_quota_config_v1(singleton,global_limit,seller_limit,blocked) VALUES(true,$1,$2,false)',[globalLimit,sellerLimit]);
  await db.exec(`GRANT EXECUTE ON FUNCTION bzs_private.staged_manifest_begin_v2(UUID,TEXT,TEXT,TEXT,JSONB),
  bzs_private.quota_snapshot_v1(UUID,TEXT,TEXT),bzs_private.quota_fence_capability_v1(UUID,TEXT,TEXT,UUID,TIMESTAMPTZ),
  bzs_private.quota_abandon_manifest_v1(UUID,TEXT,TEXT),bzs_private.quota_reconcile_v1(UUID,TEXT,TEXT,UUID,TEXT,BIGINT,BOOLEAN) TO ${FIXTURE_ROLE};`);
 }
 async function actorCall(role,qualified,args){
  await db.exec('SET ROLE '+role);
  try{
   const r=await db.query('SELECT '+qualified+'('+args.map((_,i)=>'$'+(i+1)).join(',')+') AS value',args);
   return r.rows[0].value;
  }finally{await db.exec('RESET ROLE');}
 }
 const proof=await Promise.all(MEDIA.map(bytes=>stagedMediaProof(objectResponse(bytes))));
 const manifest=proof.map((p,i)=>({slot:i?3:0,kind:i?'voice':'photos',sha256:p.sha256,bytes:p.bytes,suffix:i?'.wav':'.jpg'}));
 const authorize=async(user=S1,session=SID)=>(await actorCall('service_role','public.bzs_trusted_intake_admit',[user,session,'create',JSON.stringify({
  notice_version:'artisan-intake-v2-storage',language:'mr',photo_count:1,includes_voice:true,includes_story:true})])).attempt_id;
 const aid=await authorize();
 const call=(name,args=[],{user=S1,session=SID,authorization=aid}={})=>actorCall(FIXTURE_ROLE,'bzs_private.'+FN[name],[user,session,authorization,...args]);
 const begin=(opts={})=>call('begin',['synthetic craft',JSON.stringify(manifest)],opts);
 const legacy=(user=S1,session=SID,authorization=aid)=>actorCall('service_role','public.bzs_trusted_raw_plan',[user,session,authorization,'synthetic craft',JSON.stringify(manifest)]);
 const raw=quota?(mode==='STAGED'?await begin():mode==='LEGACY'?await legacy():null):await legacy();
 const add=(bucket,key)=>db.query('INSERT INTO storage.objects(bucket_id,name) VALUES($1,$2) ON CONFLICT DO NOTHING',[bucket,key]);
 const record=async(name,attempt,actual=proof[attempt.slot===3?1:0],opts={})=>call(name,[attempt.attempt_id,
  name==='verify'?attempt.stage_key:attempt.canonical_key,actual.sha256,actual.bytes,actual.mime],opts);
 const slot=(n,key)=>call('plan',[n,key]);
 const phase=async()=> (await db.query('SELECT phase,archived_at FROM bzs_private.intake_sessions WHERE session_id=$1',[SID])).rows[0];
 const count=async()=> (await db.query('SELECT count(*)::int AS n FROM bzs_private.staged_upload_attempts_v1')).rows[0].n;
 const withdraw=async()=>{await db.query("SELECT set_config('request.jwt.claim.sub',$1,false)",[S1]);return actorCall('authenticated','public.bzs_intake_privacy_withdraw',[SID,true]);};
 return {get db(){return db;},actorCall,call,add,record,slot,phase,count,manifest,raw,aid,proof,withdraw,authorize,begin,legacy,
  async reopen(){assert.ok(dir);await db.close();db=new PGlite(dir);await db.waitReady;}};
}

/** Execute stage and canonical metadata writes only in the isolated fixture;
 * proof objects derive from actual synthetic bytes, never metadata hashes. */
async function promote(f,attempt){
 await f.add('bzs-raw-staged',attempt.stage_key);
 const verified=await f.record('verify',attempt);assert.equal(verified.phase,'VERIFIED');
 await f.add('bzs-raw',attempt.canonical_key);
 const promoted=await f.record('promote',attempt);assert.equal(promoted.phase,'PROMOTED');
 return promoted;
}

test('proposal functions stay private and are ungranted to all runtime roles; worker cannot read table or helper',async t=>{
 const f=await fixture(t);
 const result=await f.db.query(`SELECT n.nspname,p.proname,
  has_function_privilege('anon',p.oid,'EXECUTE') AS anon,
  has_function_privilege('authenticated',p.oid,'EXECUTE') AS phone,
  has_function_privilege('service_role',p.oid,'EXECUTE') AS service
  FROM pg_proc p JOIN pg_namespace n ON p.pronamespace=n.oid WHERE p.proname LIKE 'staged_%_v1'`);
 assert.equal(result.rows.length,8);
 assert.ok(result.rows.every(r=>r.nspname==='bzs_private'&&!r.anon&&!r.phone&&!r.service));
 assert.equal((await f.db.query("SELECT relrowsecurity FROM pg_class WHERE oid='bzs_private.staged_upload_attempts_v1'::regclass")).rows[0].relrowsecurity,true);
 for(const role of ['anon','authenticated','service_role',FIXTURE_ROLE]){
  await f.db.exec('SET ROLE '+role);
  try{await assert.rejects(f.db.query('SELECT * FROM bzs_private.staged_upload_attempts_v1'),/permission denied/);}
  finally{await f.db.exec('RESET ROLE');}
 }
 await assert.rejects(f.actorCall(FIXTURE_ROLE,'bzs_private.staged_projection_v1',['11111111-1111-1111-1111-111111111111']),/permission denied/);
});

test('immutable manifest, exact per-slot plan replay and restart snapshot; no second active allocation',async t=>{
 const f=await fixture(t);
 const initial=await f.call('snapshot');
 assert.equal(initial.manifest_phase,'PLANNED');assert.deepEqual(initial.files.map(x=>x.slot),[0,3]);
 assert.ok(initial.files.every(x=>x.latest_attempt===null));
 const a=await f.slot(0,'photo-command');
 assert.equal(a.phase,'OPEN');assert.equal(a.attempt_no,1);
 assert.equal(a.canonical_key,f.raw.files[0].object_key);
 assert.match(a.stage_key,new RegExp('^s1/'+SID+'/0/'+a.attempt_id+'/'+f.proof[0].sha256+'$'));
 assert.deepEqual(await f.slot(0,'photo-command'),a);
 await assert.rejects(f.slot(0,'new-command'),/STAGING_SLOT_ACTIVE/);
 await assert.rejects(f.slot(2,'invalid-slot'),/INVALID_STAGING_SLOT/);
 assert.deepEqual((await f.call('snapshot')).files[0].latest_attempt,a);
 assert.equal(await f.count(),1);
 await assert.rejects(f.actorCall('service_role','public.bzs_trusted_raw_plan',[S1,SID,f.aid,'changed story',JSON.stringify(f.manifest)]),/INTAKE_SESSION_CONFLICT/);
 const changed=structuredClone(f.manifest);changed[0].sha256='1'.repeat(64);
 await assert.rejects(f.actorCall('service_role','public.bzs_trusted_raw_plan',[S1,SID,f.aid,'synthetic craft',JSON.stringify(changed)]),/INTAKE_SESSION_CONFLICT/);
});

test('metadata and partial progress never archive; all originals require exact verified canonical promotion',async t=>{
 const f=await fixture(t),a=await f.slot(0,'photo'),b=await f.slot(3,'voice');
 await f.add('bzs-raw',a.canonical_key);await f.add('bzs-raw',b.canonical_key);
 await assert.rejects(f.record('promote',a),/STAGING_STATE_CONFLICT/);
 await assert.rejects(f.call('finalize'),/STAGING_MANIFEST_INCOMPLETE/);
 await promote(f,a);
 assert.equal((await f.phase()).phase,'PLANNED');
 await assert.rejects(f.call('finalize'),/STAGING_MANIFEST_INCOMPLETE/);
 await f.add('bzs-raw-staged',b.stage_key);await f.record('verify',b);
 await assert.rejects(f.call('promote',[b.attempt_id,a.canonical_key,f.proof[1].sha256,f.proof[1].bytes,MIME]),/CANONICAL_PROOF_MISMATCH/);
 await f.db.query("DELETE FROM storage.objects WHERE bucket_id='bzs-raw' AND name=$1",[b.canonical_key]);
 await assert.rejects(f.record('promote',b),/RAW_STORAGE_UNAVAILABLE/);
 await f.add('bzs-raw',b.canonical_key);
 await assert.rejects(f.record('promote',b,{...f.proof[1],sha256:'0'.repeat(64)}),/CANONICAL_PROOF_MISMATCH/);
 await f.record('promote',b);
 const result=await f.call('finalize');assert.equal(result.phase,'ARCHIVED');
 const archived=(await f.phase()).archived_at;assert.ok(archived);
 assert.deepEqual(await f.call('finalize'),result);
 assert.deepEqual((await f.phase()).archived_at,archived);
 await assert.rejects(f.slot(3,'different-key'),/MANIFEST_ALREADY_ARCHIVED/);
});

test('missing ACK object keeps attempt OPEN; public bucket, wrong path and inconsistent proof fail closed',async t=>{
 const f=await fixture(t),a=await f.slot(0,'photo');
 await assert.rejects(f.record('verify',a),/STAGED_OBJECT_UNAVAILABLE/);
 await f.add('bzs-raw-staged',a.stage_key);
 await f.db.exec("UPDATE storage.buckets SET public=true WHERE id='bzs-raw-staged'");
 await assert.rejects(f.record('verify',a),/STAGED_OBJECT_UNAVAILABLE/);
 await f.db.exec("UPDATE storage.buckets SET public=false WHERE id='bzs-raw-staged'");
 await assert.rejects(f.call('verify',[a.attempt_id,'s2/other/path',f.proof[0].sha256,f.proof[0].bytes,MIME]),/INVALID_STAGED_PROOF/);
 assert.equal((await f.call('snapshot')).files[0].latest_attempt.phase,'OPEN');
 const verified=await f.record('verify',a);
 assert.deepEqual(await f.record('verify',a),verified);
 await assert.rejects(f.record('verify',a,{...f.proof[0],sha256:'0'.repeat(64)}),/STAGING_PROOF_CONFLICT/);
 await f.add('bzs-raw',a.canonical_key);
 await f.db.exec("UPDATE storage.buckets SET public=true WHERE id='bzs-raw'");
 await assert.rejects(f.record('promote',a),/RAW_STORAGE_UNAVAILABLE/);
});

test('bad SHA, size and MIME quarantine attempts at distinct paths, bounded to three; no late resurrection',async t=>{
 const f=await fixture(t),a=await f.slot(0,'first');
 await f.add('bzs-raw-staged',a.stage_key);
 const changed=await stagedMediaProof(objectResponse(new Uint8Array([4,3,2,1])));
 const rejected=await f.record('verify',a,changed);
 assert.equal(rejected.phase,'REJECTED');assert.equal(rejected.rejection,'HASH_MISMATCH');
 assert.deepEqual(await f.record('verify',a,changed),rejected);
 assert.deepEqual(await f.slot(0,'first'),rejected);
 await assert.rejects(f.record('verify',a),/STAGING_STATE_CONFLICT/);
 await assert.rejects(f.record('promote',a),/STAGING_STATE_CONFLICT/);
 const b=await f.slot(0,'second');
 await f.add('bzs-raw-staged',b.stage_key);
 const shorter=await stagedMediaProof(objectResponse(new Uint8Array([1,2])));
 assert.equal((await f.record('verify',b,shorter)).rejection,'SIZE_MISMATCH');
 const c=await f.slot(0,'third');
 await f.add('bzs-raw-staged',c.stage_key);
 assert.equal((await f.call('reject',[c.attempt_id,'MIME_MISMATCH'])).rejection,'MIME_MISMATCH');
 assert.equal(new Set([a.stage_key,b.stage_key,c.stage_key]).size,3);
 await assert.rejects(f.slot(0,'fourth'),/STAGING_ATTEMPT_LIMIT/);
 assert.equal(await f.count(),3);assert.equal((await f.phase()).phase,'PLANNED');
 await assert.rejects(f.call('finalize'),/STAGING_MANIFEST_INCOMPLETE/);
});

test('abandoned OPEN attempt allows a fresh key without making old late bytes usable',async t=>{
 const f=await fixture(t),a=await f.slot(0,'original');
 const rejected=await f.call('reject',[a.attempt_id,'ABANDONED']);
 assert.deepEqual(await f.call('reject',[a.attempt_id,'ABANDONED']),rejected);
 const b=await f.slot(0,'replacement');assert.equal(b.attempt_no,2);assert.notEqual(a.stage_key,b.stage_key);
 await f.add('bzs-raw-staged',a.stage_key);
 await assert.rejects(f.record('verify',a),/STAGING_STATE_CONFLICT/);
 await promote(f,b);
 assert.equal((await f.call('snapshot')).files[0].latest_attempt.attempt_id,b.attempt_id);
});

test('wrong seller, session, admission, attempt or path never receives a checkpoint',async t=>{
 const f=await fixture(t),a=await f.slot(0,'photo');
 await f.add('bzs-raw-staged',a.stage_key);
 for(const opts of [{user:S2},{session:'bbbb1111-bbbb-4bbb-8bbb-bbbbbbbbbbbb'},{authorization:'fake-audit'}]){
  await assert.rejects(f.call('snapshot',[],opts),/AI_LISTING_NOT_AUTHORIZED/);
  await assert.rejects(f.call('plan',[3,'foreign'],opts),/AI_LISTING_NOT_AUTHORIZED/);
  await assert.rejects(f.record('verify',a,undefined,opts),/AI_LISTING_NOT_AUTHORIZED/);
 }
 await assert.rejects(f.call('verify',['bbbb1111-bbbb-4bbb-8bbb-bbbbbbbbbbbb',a.stage_key,a.expected_sha256,a.expected_bytes,MIME]),/AI_LISTING_NOT_AUTHORIZED/);
 assert.equal(await f.count(),1);
 assert.equal((await f.call('snapshot')).files[0].latest_attempt.phase,'OPEN');
});

test('withdrawal before verification parks late bytes and denies all checkpoint operations',async t=>{
 const f=await fixture(t),a=await f.slot(0,'photo');
 await f.withdraw();
 await f.add('bzs-raw-staged',a.stage_key); // old capability can finish late; never treated as consent
 for(const act of [()=>f.call('snapshot'),()=>f.slot(3,'voice'),()=>f.record('verify',a),
  ()=>f.record('promote',a),()=>f.call('reject',[a.attempt_id,'ABANDONED']),()=>f.call('finalize')])
  await assert.rejects(act(),/AI_CONSENT_WITHDRAWN/);
 assert.equal((await f.phase()).phase,'PLANNED');assert.equal(await f.count(),1);
 assert.equal((await f.db.query("SELECT count(*)::int AS n FROM storage.objects WHERE bucket_id='bzs-raw-staged'")).rows[0].n,1);
});

test('withdrawal after promotion prevents manifest finalization without deleting evidence',async t=>{
 const f=await fixture(t),a=await f.slot(0,'photo'),b=await f.slot(3,'voice');
 await promote(f,a);await promote(f,b);
 await f.withdraw();
 await assert.rejects(f.call('finalize'),/AI_CONSENT_WITHDRAWN/);
 assert.equal((await f.phase()).phase,'PLANNED');
 assert.equal((await f.db.query("SELECT count(*)::int AS n FROM storage.objects WHERE bucket_id='bzs-raw'")).rows[0].n,2);
});

test('deactivated enrollment cannot resume or finalize even with exact previous proof',async t=>{
 const f=await fixture(t),a=await f.slot(0,'photo'),b=await f.slot(3,'voice');
 await promote(f,a);await promote(f,b);
 await f.db.query('UPDATE bzs_private.seller_principals SET active=false WHERE user_id=$1',[S1]);
 await assert.rejects(f.call('snapshot'),/SELLER_AUTH_REQUIRED/);
 await assert.rejects(f.call('finalize'),/SELLER_AUTH_REQUIRED/);
 assert.equal((await f.phase()).phase,'PLANNED');
});

test('file-backed SQL survives restart and ignored ACKs across plan, verify, promotion and finalization',async t=>{
 const f=await fixture(t,{persistent:true});
 const a=await f.slot(0,'photo');await f.reopen();
 assert.deepEqual(await f.slot(0,'photo'),a);
 await f.add('bzs-raw-staged',a.stage_key);await f.record('verify',a);await f.reopen();
 assert.equal((await f.record('verify',a)).phase,'VERIFIED');
 await f.add('bzs-raw',a.canonical_key);await f.record('promote',a);await f.reopen();
 assert.equal((await f.record('promote',a)).phase,'PROMOTED');
 const b=await f.slot(3,'voice');await promote(f,b);await f.call('finalize');
 const time=(await f.phase()).archived_at;await f.reopen();
 assert.equal((await f.call('snapshot')).manifest_phase,'ARCHIVED');
 assert.equal((await f.slot(0,'photo')).phase,'PROMOTED');
 assert.equal((await f.call('finalize')).phase,'ARCHIVED');
 assert.deepEqual((await f.phase()).archived_at,time);
 assert.equal(await f.count(),2);
 // Legacy raw finalizer still checks canonical object presence on every replay.
 await f.db.query("DELETE FROM storage.objects WHERE bucket_id='bzs-raw' AND name=$1",[a.canonical_key]);
 await assert.rejects(f.call('finalize'),/RAW_STORAGE_UNAVAILABLE/);
});

test('server media proof checks actual bytes and bounded unencoded content, rejects malformed responses',async()=>{
 const good=await stagedMediaProof(objectResponse(MEDIA[0]));
 assert.equal(good.bytes,MEDIA[0].length);assert.match(good.sha256,/^[0-9a-f]{64}$/);assert.equal(good.mime,MIME);
 const other=await stagedMediaProof(objectResponse(new Uint8Array([4,3,2,1])));
 assert.notEqual(other.sha256,good.sha256);
 await assert.rejects(stagedMediaProof(new Response(null,{status:404})),/STAGED_OBJECT_UNAVAILABLE/);
 await assert.rejects(stagedMediaProof(objectResponse(MEDIA[0],{'Content-Type':'image/jpeg'})),/STAGED_MEDIA_MIME/);
 await assert.rejects(stagedMediaProof(objectResponse(MEDIA[0],{'Content-Encoding':'gzip'})),/STAGED_MEDIA_MIME/);
 await assert.rejects(stagedMediaProof(objectResponse(new Uint8Array())),/STAGED_EMPTY_OBJECT/);
 const maxPlusOne=new ReadableStream({start(c){c.enqueue(new Uint8Array(8*1024*1024));c.enqueue(new Uint8Array([1]));c.close();}});
 await assert.rejects(stagedMediaProof(new Response(maxPlusOne,{headers:{'Content-Type':MIME}})),/BODY_TOO_LARGE/);
});

/** Trusted quota observation helper: only this fixture simulates provider metadata
 * and confirmed closed capabilities. The real provider is never contacted. */
async function reconcile(f,row,observed,closed=true,opts={}){
 return f.call('reconcile',[row.reservation_id,row.object_key,observed,closed],opts);
}
async function quotaRow(f,kind,slot,aid=null){
 const q=await f.call('quota');
 const row=q.reservations.find(r=>r.kind===kind&&r.slot===slot&&(kind==='CANONICAL'||r.attempt_id===aid));
 assert.ok(row);return row;
}
async function totals(f){
 return (await f.db.query("SELECT coalesce(sum(charged_bytes),0)::bigint AS charged,count(*)::int AS rows FROM bzs_private.upload_quota_rows_v1")).rows[0];
}
test('mode fence: staged and legacy cannot adopt one another, including legacy finalize/retry',async t=>{
 const f=await fixture(t,{quota:true});
 await assert.rejects(f.legacy(),/INTAKE_TRANSPORT_CONFLICT/);
 await assert.rejects(f.actorCall('service_role','public.bzs_trusted_raw_finalize',[S1,SID,f.aid]),/INTAKE_TRANSPORT_CONFLICT/);
 await assert.rejects(f.actorCall('service_role','public.bzs_trusted_intake_admit',[S1,SID,'retry','{}']),/INTAKE_TRANSPORT_CONFLICT/);
 const a=await f.slot(0,'photo'),b=await f.slot(3,'voice');await promote(f,a);await promote(f,b);
 assert.equal((await f.call('finalize')).phase,'ARCHIVED');
 await assert.rejects(f.actorCall('service_role','public.bzs_trusted_raw_finalize',[S1,SID,f.aid]),/INTAKE_TRANSPORT_CONFLICT/);
 const auth2=await f.authorize(S2,SID2);const legacy=await f.legacy(S2,SID2,auth2);
 await assert.rejects(f.begin({user:S2,session:SID2,authorization:auth2}),/INTAKE_TRANSPORT_CONFLICT/);
 for(const x of legacy.files)await f.add('bzs-raw',x.object_key);
 assert.equal((await f.actorCall('service_role','public.bzs_trusted_raw_finalize',[S2,SID2,auth2])).phase,'ARCHIVED');
 assert.equal((await f.db.query('SELECT mode FROM bzs_private.intake_transport_claims_v1 WHERE session_id=$1',[SID2])).rows[0].mode,'LEGACY');
 assert.equal((await f.db.query('SELECT count(*)::int AS n FROM bzs_private.upload_quota_rows_v1 WHERE session_id=$1',[SID2])).rows[0].n,0);
});

test('concurrently submitted competing mode claims choose one winner; same-connection PGlite serializes SQL',async t=>{
 const f=await fixture(t,{quota:true,mode:null});
 // Both promises submitted before either result; PGlite serializes on its
 // single embedded connection (not a native independent-connection claim).
 const args=[S1,SID,f.aid,'synthetic craft',JSON.stringify(f.manifest)];
 const result=await Promise.allSettled([
  f.db.query('SELECT bzs_private.staged_manifest_begin_v2($1,$2,$3,$4,$5)',args),
  f.db.query('SELECT public.bzs_trusted_raw_plan($1,$2,$3,$4,$5)',args),
 ]);
 assert.equal(result.filter(r=>r.status==='fulfilled').length,1);
 assert.match(String(result.find(r=>r.status==='rejected').reason),/INTAKE_TRANSPORT_CONFLICT/);
 const mode=(await f.db.query('SELECT mode FROM bzs_private.intake_transport_claims_v1')).rows[0].mode;
 assert.equal((await totals(f)).rows,mode==='STAGED'?4:0);
});

test('quota reservation denial rolls back both immutable manifest and mode claim without partial holds',async t=>{
 const f=await fixture(t,{quota:true,mode:null,globalLimit:INITIAL_BYTES-1,sellerLimit:INITIAL_BYTES-1});
 await assert.rejects(f.begin(),/UPLOAD_QUOTA_LIMIT/);
 assert.equal((await totals(f)).rows,0);
 assert.equal((await f.db.query('SELECT count(*)::int AS n FROM bzs_private.intake_sessions')).rows[0].n,0);
 assert.equal((await f.db.query('SELECT count(*)::int AS n FROM bzs_private.intake_transport_claims_v1')).rows[0].n,0);
 assert.equal(Number((await f.db.query('SELECT revision FROM bzs_private.upload_quota_config_v1')).rows[0].revision),0);
 // Admission audit remains by design; no capacity or stage path was granted.
});

test('concurrently submitted competing global reservations admit one complete manifest under exact byte cap',async t=>{
 const f=await fixture(t,{quota:true,mode:null,globalLimit:INITIAL_BYTES,sellerLimit:INITIAL_BYTES});
 const aq2=await f.authorize(S2,SID2),m=JSON.stringify(f.manifest);
 const result=await Promise.allSettled([
  f.db.query('SELECT bzs_private.staged_manifest_begin_v2($1,$2,$3,$4,$5)',[S1,SID,f.aid,'synthetic craft',m]),
  f.db.query('SELECT bzs_private.staged_manifest_begin_v2($1,$2,$3,$4,$5)',[S2,SID2,aq2,'synthetic craft',m]),
 ]);
 assert.equal(result.filter(x=>x.status==='fulfilled').length,1);assert.match(String(result.find(x=>x.status==='rejected').reason),/UPLOAD_QUOTA_LIMIT/);
 assert.equal(Number((await totals(f)).charged),INITIAL_BYTES);assert.equal((await totals(f)).rows,4);
 assert.equal((await f.db.query('SELECT count(*)::int AS n FROM bzs_private.intake_transport_claims_v1')).rows[0].n,1);
 // Each of the four committed holds updates the durable quota revision;
 // the rejected competing transaction rolls back its versioned writes.
 assert.equal(Number((await f.db.query('SELECT revision FROM bzs_private.upload_quota_config_v1')).rows[0].revision),4);
});

test('seller quota caps aggregate sessions while another seller can use remaining global capacity',async t=>{
 const f=await fixture(t,{quota:true,globalLimit:3*INITIAL_BYTES,sellerLimit:INITIAL_BYTES});
 const aid2=await f.authorize(S1,SID2);
 await assert.rejects(f.begin({user:S1,session:SID2,authorization:aid2}),/UPLOAD_QUOTA_LIMIT/);
 const aid3=await f.authorize(S2,SID3);
 await f.begin({user:S2,session:SID3,authorization:aid3});
 assert.equal(Number((await totals(f)).charged),2*INITIAL_BYTES);
});

test('initial holds reserve full bucket limit plus exact canonical bytes; replay and failed attempt allocation do not double charge',async t=>{
 const f=await fixture(t,{quota:true,globalLimit:INITIAL_BYTES,sellerLimit:INITIAL_BYTES});
 assert.equal(Number((await totals(f)).charged),INITIAL_BYTES);
 assert.equal(Number((await quotaRow(f,'CANONICAL',0)).ceiling_bytes),4);
 assert.equal(Number((await quotaRow(f,'STAGE',0)).ceiling_bytes),STAGE_MAX);
 await f.begin();
 const a=await f.slot(0,'first'),row=await quotaRow(f,'STAGE',0,a.attempt_id);
 assert.equal(Number((await totals(f)).charged),INITIAL_BYTES);assert.deepEqual(await f.slot(0,'first'),a);
 await f.call('reject',[a.attempt_id,'ABANDONED']);
 await assert.rejects(f.slot(0,'second'),/UPLOAD_QUOTA_LIMIT/);
 assert.equal(await f.count(),1);assert.equal(Number((await totals(f)).charged),INITIAL_BYTES);
 await reconcile(f,row,0);
 assert.equal(Number((await totals(f)).charged),INITIAL_BYTES-STAGE_MAX);
 const b=await f.slot(0,'second');assert.equal(b.attempt_no,2);
 assert.equal(Number((await totals(f)).charged),INITIAL_BYTES);
});

test('capability fence requires valid private bucket cap, cannot be shortened, and expired replay cannot mint again',async t=>{
 const f=await fixture(t,{quota:true}),a=await f.slot(0,'photo');
 const until=new Date(Date.now()+2*3600000).toISOString();
 await f.db.exec("UPDATE storage.buckets SET file_size_limit=9000000 WHERE id='bzs-raw-staged'");
 await assert.rejects(f.call('fence',[a.attempt_id,until]),/STAGING_BUCKET_LIMIT_UNVERIFIED/);
 await f.db.exec("UPDATE storage.buckets SET file_size_limit=8388608 WHERE id='bzs-raw-staged'");
 const row=await f.call('fence',[a.attempt_id,until]);
 assert.deepEqual(await f.call('fence',[a.attempt_id,until]),row);
 await assert.rejects(f.call('fence',[a.attempt_id,new Date(Date.now()+10000).toISOString()]),/CAPABILITY_FENCE_CONFLICT/);
 // Simulate elapsed real wall time in the fixture; no production clock change.
 await f.db.query("UPDATE bzs_private.upload_quota_rows_v1 SET capability_fence_until=clock_timestamp()-interval '1 hour' WHERE reservation_id=$1",[row.reservation_id]);
 await assert.rejects(f.call('fence',[a.attempt_id,until]),/CAPABILITY_FENCE_EXPIRED/);
});

test('retained accounting waits for closed capability and actual bytes; release only after terminal absence, exact replay',async t=>{
 const f=await fixture(t,{quota:true}),a=await f.slot(0,'photo');
 const row=await f.call('fence',[a.attempt_id,new Date(Date.now()+7200000).toISOString()]);
 await f.add('bzs-raw-staged',a.stage_key);await f.record('verify',a);
 await assert.rejects(reconcile(f,row,4),/CAPABILITY_NOT_CLOSED/);
 await f.db.query("UPDATE bzs_private.upload_quota_rows_v1 SET capability_fence_until=clock_timestamp()-interval '1 hour' WHERE reservation_id=$1",[row.reservation_id]);
 await assert.rejects(reconcile(f,row,4,false),/CAPABILITY_NOT_CLOSED/);
 const retained=await reconcile(f,row,4);assert.equal(retained.state,'RETAINED');assert.equal(Number(retained.charged_bytes),4);
 assert.equal(Number((await totals(f)).charged),INITIAL_BYTES-STAGE_MAX+4);
 assert.deepEqual(await reconcile(f,row,4),retained);
 await assert.rejects(reconcile(f,row,0),/QUOTA_PROVIDER_PROOF_MISMATCH/);
 await f.add('bzs-raw',a.canonical_key);await f.record('promote',a);
 const canon=await quotaRow(f,'CANONICAL',0);assert.equal((await reconcile(f,canon,4)).state,'RETAINED');
 // Simulated successful provider deletion; real Storage metadata must never be deleted with SQL.
 await f.db.query("DELETE FROM storage.objects WHERE bucket_id='bzs-raw-staged' AND name=$1",[a.stage_key]);
 const released=await reconcile(f,row,0);assert.equal(released.state,'RELEASED');assert.equal(Number(released.charged_bytes),0);
 assert.deepEqual(await reconcile(f,row,0),released);
 assert.equal(Number((await totals(f)).charged),INITIAL_BYTES-STAGE_MAX);
});

test('abandonment freezes both transports and releases unused canonical/stage holds only after proof, including after withdrawal',async t=>{
 const f=await fixture(t,{quota:true});
 await f.withdraw();
 await f.call('abandon');
 const before=await f.call('quota');assert.ok(before.abandoned_at);
 const after=await f.call('abandon');assert.equal(after.abandoned_at,before.abandoned_at);
 await assert.rejects(f.slot(0,'new'),/AI_CONSENT_WITHDRAWN/);
 await assert.rejects(f.legacy(),/AI_CONSENT_WITHDRAWN/);
 for(const row of before.reservations)assert.equal((await reconcile(f,row,0)).state,'RELEASED');
 assert.equal(Number((await totals(f)).charged),0);assert.equal((await totals(f)).rows,4);
});

test('file-backed restart preserves quota reservations, release replay, and late arrivals freeze new capacity',async t=>{
 const f=await fixture(t,{quota:true,persistent:true,globalLimit:3*INITIAL_BYTES,sellerLimit:3*INITIAL_BYTES});
 const a=await f.slot(0,'photo');await f.reopen();
 assert.deepEqual(await f.slot(0,'photo'),a);assert.equal(Number((await totals(f)).charged),INITIAL_BYTES);
 const row=await quotaRow(f,'STAGE',0,a.attempt_id);
 await f.call('reject',[a.attempt_id,'ABANDONED']);
 const released=await reconcile(f,row,0);await f.reopen();
 assert.deepEqual(await reconcile(f,row,0),released);
 // A late object violates the absence/closed proof; retain evidence and block issuance.
 await f.add('bzs-raw-staged',a.stage_key);
 const anomalous=await reconcile(f,row,4);assert.equal(anomalous.state,'ANOMALY');assert.equal(Number(anomalous.charged_bytes),STAGE_MAX);
 assert.equal((await f.db.query('SELECT blocked FROM bzs_private.upload_quota_config_v1')).rows[0].blocked,true);
 await assert.rejects(f.slot(0,'fresh'),/UPLOAD_QUOTA_UNAVAILABLE/);
 assert.equal(await f.count(),1);
 const aid2=await f.authorize(S2,SID2);
 await assert.rejects(f.begin({user:S2,session:SID2,authorization:aid2}),/UPLOAD_QUOTA_UNAVAILABLE/);
});

test('foreign reservation/path/false absence denied; oversize observed object charged as anomaly and blocked',async t=>{
 const f=await fixture(t,{quota:true}),a=await f.slot(0,'photo'),row=await quotaRow(f,'STAGE',0,a.attempt_id);
 await assert.rejects(reconcile(f,row,0,true,{user:S2}),/AI_LISTING_NOT_AUTHORIZED/);
 await assert.rejects(f.call('reconcile',[row.reservation_id,'s2/fake',0,true]),/INVALID_QUOTA_PROOF/);
 await f.add('bzs-raw-staged',a.stage_key);await assert.rejects(reconcile(f,row,0),/QUOTA_PROVIDER_PROOF_MISMATCH/);
 const anomaly=await reconcile(f,row,STAGE_MAX+1);
 assert.equal(anomaly.state,'ANOMALY');assert.equal(Number(anomaly.charged_bytes),STAGE_MAX+1);
 await assert.rejects(f.call('fence',[a.attempt_id,new Date(Date.now()+7200000).toISOString()]),/UPLOAD_QUOTA_UNAVAILABLE/);
});

test('mode and quota helpers have no runtime grants; mode cannot be mutated even by a mistaken trusted UPDATE',async t=>{
 const f=await fixture(t,{quota:true});
 const r=await f.db.query(`SELECT n.nspname,p.proname,has_function_privilege('anon',p.oid,'EXECUTE') AS anon,
 has_function_privilege('authenticated',p.oid,'EXECUTE') AS phone,has_function_privilege('service_role',p.oid,'EXECUTE') AS service
 FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
 WHERE p.proname LIKE 'transport_%_v1' OR p.proname LIKE 'quota_%_v1' OR p.proname IN ('staged_manifest_begin_v2','staged_plan_slot_unreserved_v1')`);
 assert.ok(r.rows.length>=12);assert.ok(r.rows.every(x=>x.nspname==='bzs_private'&&!x.anon&&!x.phone&&!x.service));
 await f.db.exec('SET ROLE '+FIXTURE_ROLE);
 try{
  await assert.rejects(f.db.query('SELECT * FROM bzs_private.upload_quota_rows_v1'),/permission denied/);
  await assert.rejects(f.db.query("UPDATE bzs_private.intake_transport_claims_v1 SET mode='LEGACY'"),/permission denied/);
 }finally{await f.db.exec('RESET ROLE');}
 await assert.rejects(f.db.query("UPDATE bzs_private.intake_transport_claims_v1 SET mode='LEGACY' WHERE session_id=$1",[SID]),/INTAKE_MODE_IMMUTABLE/);
});

test('reduced operator budget denies a new capability even on a previously held stage allocation',async t=>{
 const f=await fixture(t,{quota:true,globalLimit:2*INITIAL_BYTES,sellerLimit:2*INITIAL_BYTES});
 const a=await f.slot(0,'photo');
 await f.db.query('UPDATE bzs_private.upload_quota_config_v1 SET global_limit=$1,seller_limit=$1',[INITIAL_BYTES-1]);
 await assert.rejects(f.call('fence',[a.attempt_id,new Date(Date.now()+7200000).toISOString()]),/UPLOAD_QUOTA_LIMIT/);
 assert.equal((await quotaRow(f,'STAGE',0,a.attempt_id)).capability_fence_until,null);
 assert.equal(Number((await totals(f)).charged),INITIAL_BYTES);
});

test('abandoned manifest cannot reopen or release a still-fenced signed capability',async t=>{
 const f=await fixture(t,{quota:true}),a=await f.slot(0,'photo');
 const row=await f.call('fence',[a.attempt_id,new Date(Date.now()+7200000).toISOString()]);
 await f.call('abandon');
 await assert.rejects(f.begin(),/STAGED_INTAKE_ABANDONED/);
 await assert.rejects(f.slot(3,'voice'),/STAGED_INTAKE_ABANDONED/);
 await assert.rejects(f.legacy(),/INTAKE_TRANSPORT_CONFLICT/);
 await assert.rejects(reconcile(f,row,0),/CAPABILITY_NOT_CLOSED/);
 await assert.rejects(f.db.query('UPDATE bzs_private.intake_transport_claims_v1 SET abandoned_at=NULL WHERE session_id=$1',[SID]),/INTAKE_MODE_IMMUTABLE/);
 assert.equal(Number((await totals(f)).charged),INITIAL_BYTES);
});

test('transport quota proposal refuses loading without explicit disposable fixture role',async t=>{
 const db=new PGlite();t.after(()=>db.close());
 const ddl=await readFile(new URL('../proposals/transport_mode_quota_v1.sql',import.meta.url),'utf8');
 await assert.rejects(db.exec(ddl),/FIXTURE_ONLY_PROPOSAL/);
 await db.exec('ROLLBACK');
 assert.equal((await db.query("SELECT to_regclass('bzs_private.upload_quota_rows_v1') AS r")).rows[0].r,null);
});
