// Opt-in, disposable local PostgreSQL only. No external DSN or project credentials.
import {test} from 'node:test';
import assert from 'node:assert/strict';
import {readFile,readdir} from 'node:fs/promises';
import {randomUUID,createHash} from 'node:crypto';
import {setTimeout as delay} from 'node:timers/promises';
import pg from 'pg';
const enabled=process.env.BZS_LOCAL_UPLOAD_PG_TEST==='1';
const port=Number(process.env.BZS_LOCAL_UPLOAD_PG_PORT||55417);
const worker='bzs_checkpoint_fixture_worker';
const S1='11111111-1111-4111-8111-111111111111', S2='22222222-2222-4222-8222-222222222222';
const STAGE_MAX=8388608, INITIAL=2*STAGE_MAX+12;
const files=[Buffer.from([1,2,3,4]),Buffer.from([82,73,70,70,1,2,3,4])].map((bytes,i)=>({slot:i?3:0,kind:i?'voice':'photos',bytes:bytes.length,sha256:createHash('sha256').update(bytes).digest('hex'),suffix:i?'.wav':'.jpg'}));
const details=JSON.stringify({notice_version:'artisan-intake-v2-storage',language:'mr',photo_count:1,includes_voice:true,includes_story:true});
const mode='bzs_private.staged_manifest_begin_v2', legacy='public.bzs_trusted_raw_plan';
async function connect(db){
 assert.ok(Number.isInteger(port)&&port>=1024&&port<=65535);
 const c=new pg.Client({host:'127.0.0.1',port,user:'postgres',database:db,password:process.env.BZS_LOCAL_UPLOAD_PG_PASSWORD,connectionTimeoutMillis:5000,statement_timeout:12000});
 await c.connect();
 try{assert.equal((await c.query('SHOW cluster_name')).rows[0].cluster_name,'bzs_upload_fixture_only','Refusing to use a non-fixture PostgreSQL cluster');}
 catch(e){await c.end();throw e;}
 return c;
}
const sql=async(c,fn,args)=>(await c.query('SELECT '+fn+'('+args.map((_,i)=>'$'+(i+1)).join(',')+') AS value',args)).rows[0].value;
const args=s=>[s.user,s.session,s.auth,'synthetic craft',JSON.stringify(files)];
async function fixture(t,{global=INITIAL,seller=INITIAL}={}){
 const name='bzs_upload_'+randomUUID().replaceAll('-','');
 const admin=await connect('postgres'), clients=[];
 await admin.query(`DO $$ BEGIN
 IF NOT EXISTS(SELECT 1 FROM pg_roles WHERE rolname='anon') THEN CREATE ROLE anon NOLOGIN; END IF;
 IF NOT EXISTS(SELECT 1 FROM pg_roles WHERE rolname='authenticated') THEN CREATE ROLE authenticated NOLOGIN; END IF;
 IF NOT EXISTS(SELECT 1 FROM pg_roles WHERE rolname='service_role') THEN CREATE ROLE service_role NOLOGIN; END IF;
 IF NOT EXISTS(SELECT 1 FROM pg_roles WHERE rolname='${worker}') THEN CREATE ROLE ${worker} NOLOGIN; END IF;
 END $$;`);
 await admin.query('CREATE DATABASE '+name);
 t.after(async()=>{await Promise.allSettled(clients.map(c=>c.end()));try{await admin.query('DROP DATABASE '+name+' WITH (FORCE)');}finally{await admin.end();}});
 const open=async(role)=>{const c=await connect(name);clients.push(c);if(role)await c.query('SET ROLE '+role);return c;};
 const db=await open();
 await db.query(`CREATE SCHEMA auth; CREATE TABLE auth.users(id UUID PRIMARY KEY);
 CREATE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS $$ SELECT nullif(current_setting('request.jwt.claim.sub',true),'')::uuid $$;
 INSERT INTO auth.users VALUES ('${S1}'),('${S2}');
 CREATE SCHEMA storage; CREATE TABLE storage.buckets(id TEXT PRIMARY KEY,name TEXT NOT NULL,public BOOLEAN NOT NULL,file_size_limit BIGINT,allowed_mime_types TEXT[]);
 CREATE TABLE storage.objects(id UUID DEFAULT gen_random_uuid(),bucket_id TEXT REFERENCES storage.buckets(id),name TEXT,UNIQUE(bucket_id,name));
 ALTER TABLE storage.buckets ENABLE ROW LEVEL SECURITY; ALTER TABLE storage.objects ENABLE ROW LEVEL SECURITY;`);
 for(const f of (await readdir(new URL('../migrations/',import.meta.url))).filter(f=>f.endsWith('.sql')).sort())await db.query(await readFile(new URL('../migrations/'+f,import.meta.url),'utf8'));
 for(const f of ['manifest_checkpoint_v1.sql','transport_mode_quota_v1.sql','privacy_snapshot_fence_v1.sql'])await db.query(await readFile(new URL('../proposals/'+f,import.meta.url),'utf8'));
 await db.query(`INSERT INTO storage.buckets VALUES ('bzs-raw-staged','bzs-raw-staged',false,8388608,ARRAY['application/octet-stream']);
 INSERT INTO bzs_private.commerce_enrollments VALUES('s1','p1'),('s2','p2');
 INSERT INTO bzs_private.seller_principals(user_id,seller_id) VALUES('${S1}','s1'),('${S2}','s2');
 GRANT USAGE ON SCHEMA bzs_private TO ${worker};
 GRANT EXECUTE ON FUNCTION bzs_private.staged_manifest_begin_v2(UUID,TEXT,TEXT,TEXT,JSONB), bzs_private.staged_snapshot_v1(UUID,TEXT,TEXT),
 bzs_private.staged_plan_slot_v1(UUID,TEXT,TEXT,INTEGER,TEXT), bzs_private.staged_reject_open_v1(UUID,TEXT,TEXT,UUID,TEXT),
 bzs_private.quota_snapshot_v1(UUID,TEXT,TEXT), bzs_private.quota_fence_capability_v1(UUID,TEXT,TEXT,UUID,TIMESTAMPTZ),
 bzs_private.quota_abandon_manifest_v1(UUID,TEXT,TEXT), bzs_private.quota_reconcile_v1(UUID,TEXT,TEXT,UUID,TEXT,BIGINT,BOOLEAN) TO ${worker};`);
 await db.query('INSERT INTO bzs_private.upload_quota_config_v1(singleton,global_limit,seller_limit,blocked) VALUES(true,$1,$2,false)',[global,seller]);
 const auth=await open('service_role');
 const authorize=async(user=S1)=>{const session=randomUUID();const a=await sql(auth,'public.bzs_trusted_intake_admit',[user,session,'create',details]);return {user,session,auth:a.attempt_id};};
 const count=async()=> (await db.query(`SELECT (SELECT count(*)::int FROM bzs_private.intake_sessions) AS sessions,
 (SELECT count(*)::int FROM bzs_private.intake_transport_claims_v1) AS claims,
 (SELECT count(*)::int FROM bzs_private.upload_quota_rows_v1) AS rows,
 (SELECT coalesce(sum(charged_bytes),0)::text FROM bzs_private.upload_quota_rows_v1) AS charged,
 (SELECT revision::int FROM bzs_private.upload_quota_config_v1) AS revision`)).rows[0];
 return {db,open,authorize,count};
}
// Observe server-side evidence of lock contention, not merely overlapping JS promises.
async function blocked(observer,waiter,holder){
 const until=Date.now()+4500;
 do{
  const r=await observer.query('SELECT pg_blocking_pids($1) AS blockers,wait_event_type FROM pg_stat_activity WHERE pid=$1',[waiter.processID]);
  if(r.rows[0]?.blockers.includes(holder.processID)){assert.equal(r.rows[0].wait_event_type,'Lock');return;}
  await delay(20);
 }while(Date.now()<until);
 throw Error('Expected independent backend lock barrier not observed');
}
async function race(f,left,right,startLeft,startRight,{iso='READ COMMITTED',abort=false}={}){
 assert.notEqual(left.processID,right.processID);
 await left.query('BEGIN ISOLATION LEVEL '+iso);
 await right.query('BEGIN ISOLATION LEVEL '+iso);
 // Force a snapshot before the winner writes, especially at REPEATABLE READ.
 await right.query('SELECT txid_current_snapshot()');
 const win=await startLeft(left);
 const competing=startRight(right).then(value=>({value}),error=>({error}));
 try{await blocked(f.db,right,left);}
 finally{await left.query(abort?'ROLLBACK':'COMMIT');}
 const loser=await competing;
 await right.query(loser.error?'ROLLBACK':'COMMIT');
 return {win,...loser};
}
for(const iso of ['READ COMMITTED','REPEATABLE READ']){
 for(const limit of ['global','seller']){
  test('native '+iso+' '+limit+' cap with actual independent blocking and atomic loser rollback',{skip:!enabled,timeout:30000},async t=>{
   const f=await fixture(t,{global:limit==='global'?INITIAL:3*INITIAL,seller:INITIAL});
   const a=await f.authorize(),b=await f.authorize(limit==='global'?S2:S1);
   const l=await f.open(worker),r=await f.open(worker);
   const outcome=await race(f,l,r,c=>sql(c,mode,args(a)),c=>sql(c,mode,args(b)),{iso});
   assert.ok(outcome.error);
   if(iso==='REPEATABLE READ'){
    assert.equal(outcome.error.code,'40001');
    // Whole command, fresh transaction: quota is now exhausted.
    await assert.rejects(sql(r,mode,args(b)),/UPLOAD_QUOTA_LIMIT/);
   }else assert.match(outcome.error.message,/UPLOAD_QUOTA_LIMIT/);
   assert.deepEqual(await f.count(),{sessions:1,claims:1,rows:4,charged:String(INITIAL),revision:4});
   const re=await f.open(worker);assert.deepEqual(await sql(re,mode,args(a)),outcome.win);
   assert.equal((await f.count()).revision,4);
   await assert.rejects(sql(re,mode,args({...a,user:S2})),/AI_LISTING_NOT_AUTHORIZED/);
  });
 }
}
test('native quota winner rollback releases all transactional capacity; waiting manifest succeeds',{skip:!enabled,timeout:30000},async t=>{
 const f=await fixture(t),a=await f.authorize(),b=await f.authorize(S2),l=await f.open(worker),r=await f.open(worker);
 const outcome=await race(f,l,r,c=>sql(c,mode,args(a)),c=>sql(c,mode,args(b)),{abort:true});
 assert.ok(outcome.value);assert.equal(outcome.error,undefined);
 assert.deepEqual(await f.count(),{sessions:1,claims:1,rows:4,charged:String(INITIAL),revision:4});
 assert.equal((await f.db.query('SELECT session_id FROM bzs_private.intake_sessions')).rows[0].session_id,b.session);
});
for(const iso of ['READ COMMITTED','REPEATABLE READ'])for(const first of ['STAGED','LEGACY']){
 test('native '+iso+' competing '+first+' mode wins same session; other transport fails',{skip:!enabled,timeout:30000},async t=>{
  const f=await fixture(t),a=await f.authorize();
  const l=await f.open(first==='STAGED'?worker:'service_role'),r=await f.open(first==='STAGED'?'service_role':worker);
  const outcome=await race(f,l,r,c=>sql(c,first==='STAGED'?mode:legacy,args(a)),c=>sql(c,first==='STAGED'?legacy:mode,args(a)),{iso});
  if(iso==='REPEATABLE READ'){assert.equal(outcome.error.code,'40001');await assert.rejects(sql(r,first==='STAGED'?legacy:mode,args(a)),/INTAKE_TRANSPORT_CONFLICT/);}
  else assert.match(outcome.error.message,/INTAKE_TRANSPORT_CONFLICT/);
  assert.equal((await f.db.query('SELECT mode FROM bzs_private.intake_transport_claims_v1')).rows[0].mode,first);
  assert.deepEqual(await f.count(),{sessions:1,claims:1,rows:first==='STAGED'?4:0,charged:first==='STAGED'?String(INITIAL):'0',revision:first==='STAGED'?4:0});
 });
}
for(const iso of ['READ COMMITTED','REPEATABLE READ']){
 test('native '+iso+' consent withdrawal races with new manifest; fresh processing denied',{skip:!enabled,timeout:30000},async t=>{
  const f=await fixture(t),a=await f.authorize(),l=await f.open('authenticated'),r=await f.open(worker);
  await l.query("SELECT set_config('request.jwt.claim.sub',$1,false)",[a.user]);
  const outcome=await race(f,l,r,c=>sql(c,'public.bzs_intake_privacy_withdraw',[a.session,true]),c=>sql(c,mode,args(a)),{iso});
  assert.ok(outcome.error,'withdrawal committed before waiter finished; manifest must not be created');
  if(iso==='REPEATABLE READ')assert.equal(outcome.error.code,'40001');
  else assert.match(outcome.error.message,/AI_CONSENT_WITHDRAWN/);
  assert.deepEqual(await f.count(),{sessions:0,claims:0,rows:0,charged:'0',revision:0});
  await assert.rejects(sql(r,mode,args(a)),/AI_CONSENT_WITHDRAWN/);
 });
}
test('native independent cleanup replay frees exact held bytes once; new reservation waits for commit',{skip:!enabled,timeout:30000},async t=>{
 const f=await fixture(t),a=await f.authorize(),b=await f.authorize(S2);
 const l=await f.open(worker),r=await f.open(worker);
 await sql(l,mode,args(a));
 await sql(l,'bzs_private.quota_abandon_manifest_v1',[a.user,a.session,a.auth]);
 const snapshot=await sql(l,'bzs_private.quota_snapshot_v1',[a.user,a.session,a.auth]);
 const reconcile=async c=>{for(const row of snapshot.reservations)await sql(c,'bzs_private.quota_reconcile_v1',[a.user,a.session,a.auth,row.reservation_id,row.object_key,0,true]);};
 const outcome=await race(f,l,r,reconcile,c=>sql(c,mode,args(b)));
 assert.ok(outcome.value);assert.equal(outcome.error,undefined);
 assert.equal((await f.count()).charged,String(INITIAL));
 const re=await f.open(worker);await reconcile(re);
 assert.equal((await f.count()).charged,String(INITIAL));assert.equal((await f.count()).rows,8);
 await assert.rejects(sql(re,'bzs_private.staged_plan_slot_v1',[a.user,a.session,a.auth,0,'late']),/STAGED_INTAKE_ABANDONED/);
});

test('native stale RR capability issue after consent withdrawal fails; held bytes preserved for cleanup',{skip:!enabled,timeout:30000},async t=>{
 const f=await fixture(t),a=await f.authorize(),l=await f.open('authenticated'),r=await f.open(worker);
 await sql(r,mode,args(a));
 const scope=[a.user,a.session,a.auth];
 const slot=await sql(r,'bzs_private.staged_plan_slot_v1',[...scope,0,'photo']);
 await l.query("SELECT set_config('request.jwt.claim.sub',$1,false)",[a.user]);
 const fenceArgs=[...scope,slot.attempt_id,new Date(Date.now()+7200000).toISOString()];
 const outcome=await race(f,l,r,c=>sql(c,'public.bzs_intake_privacy_withdraw',[a.session,true]),c=>sql(c,'bzs_private.quota_fence_capability_v1',fenceArgs),{iso:'REPEATABLE READ'});
 assert.equal(outcome.error.code,'40001');
 await assert.rejects(sql(r,'bzs_private.quota_fence_capability_v1',fenceArgs),/AI_CONSENT_WITHDRAWN/);
 const q=await sql(r,'bzs_private.quota_snapshot_v1',scope);
 assert.equal(q.reservations.find(x=>x.attempt_id===slot.attempt_id).capability_fence_until,null);
 assert.equal((await f.count()).charged,String(INITIAL));
});
test('native unknown sessions allocate no fence rows; direct runtime access denied',{skip:!enabled,timeout:30000},async t=>{
 const f=await fixture(t),c=await f.open('service_role'),a=await f.authorize();
 const count=async()=> (await f.db.query('SELECT count(*)::int AS n FROM bzs_private.intake_privacy_fence_v1')).rows[0].n;
 const initial=await count();
 for(let i=0;i<5;i++)await sql(c,'public.bzs_trusted_privacy_check',[a.user,randomUUID()]);
 assert.equal(await count(),initial);
 await sql(c,'public.bzs_trusted_privacy_check',[a.user,a.session]);
 assert.equal(await count(),initial+1);
 for(const role of ['anon','authenticated','service_role',worker]){
  const actor=await f.open(role);
  await assert.rejects(actor.query('SELECT * FROM bzs_private.intake_privacy_fence_v1'),/permission denied/);
  await assert.rejects(sql(actor,'bzs_private.privacy_lock',[a.user,a.session]),/permission denied/);
 }
});
