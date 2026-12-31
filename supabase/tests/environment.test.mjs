import {test} from 'node:test';
import assert from 'node:assert/strict';
import {resolveMerchantEnvironment} from '../functions/merchant/environment.ts';
const modern={'SUPABASE_URL':'https://fixture.supabase.co','SUPABASE_PUBLISHABLE_KEYS':JSON.stringify({default:'sb_publishable_fixture12345',alternate:'sb_publishable_another12345'}),'SUPABASE_SECRET_KEYS':JSON.stringify({default:'sb_secret_fixture12345'})};
const resolve=values=>resolveMerchantEnvironment(key=>values[key]);
test('hosted default named keys are used without any extra secret or legacy key',()=>{
 assert.deepEqual(resolve(modern),{url:modern.SUPABASE_URL,publishableKey:'sb_publishable_fixture12345',serviceKey:'sb_secret_fixture12345'});
});
test('legacy deployment and explicit server-only override remain supported',()=>{
 assert.deepEqual(resolve({SUPABASE_URL:modern.SUPABASE_URL,SUPABASE_ANON_KEY:'legacy-anon',SUPABASE_SERVICE_ROLE_KEY:'legacy-service'}),{url:modern.SUPABASE_URL,publishableKey:'legacy-anon',serviceKey:'legacy-service'});
 assert.equal(resolve({...modern,BZS_SUPABASE_SECRET_KEY:'sb_secret_override12345'}).serviceKey,'sb_secret_override12345');
 assert.equal(resolve({SUPABASE_URL:modern.SUPABASE_URL,SUPABASE_ANON_KEY:'legacy-anon'}).serviceKey,undefined);
});
test('malformed or wrong-role modern dictionaries fail closed without leaking values',()=>{
 for(const raw of ['broken','{}','["sensitive"]',JSON.stringify({other:'sb_publishable_noDefault123'}),JSON.stringify({default:'sb_secret_wrongRole123'})]){
  assert.throws(()=>resolve({...modern,SUPABASE_PUBLISHABLE_KEYS:raw,SUPABASE_ANON_KEY:'legacy-anon'}),/^Error: Invalid provider-managed publishable key dictionary$/);
 }
 assert.throws(()=>resolve({...modern,SUPABASE_SECRET_KEYS:JSON.stringify({default:'sb_publishable_unsafe12345'})}),/Invalid provider-managed secret key dictionary/);
});
