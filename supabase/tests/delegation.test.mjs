import {test} from 'node:test';
import assert from 'node:assert/strict';
import {signDelegation,importDelegationKey} from '../functions/merchant/delegation.ts';
const sid='12345678-1234-4234-8234-123456789abc';
const root='/api/v2/listing-sessions';
const decode=x=>JSON.parse(Buffer.from(x,'base64url').toString());
test('all seven exact Ed25519 operations, TTL and fresh nonce',async()=>{
 const pair=await crypto.subtle.generateKey('Ed25519',true,['sign','verify']);
 const key=await importDelegationKey(new Uint8Array(await crypto.subtle.exportKey('pkcs8',pair.privateKey)));
 const rows=[['session:create',-1,'POST',root,60],['session:read',-1,'GET',root+'/'+sid,30],
 ['session:answer',3,'PATCH',root+'/'+sid+'/answers',30],['session:retry',4,'POST',root+'/'+sid+'/retry',30],
 ['session:approve',5,'POST',root+'/'+sid+'/approve',30],['receipt:read',6,'GET',root+'/'+sid+'/receipt',30],
 ['asset:read',6,'GET',root+'/'+sid+'/prepared-image',30]];
 const nonces=new Set();
 for(const [op,revision,method,path,ttl] of rows){
  const signed=await signDelegation(key,'fixture-key','seller1',sid,revision,op);
  const [h,p,sig]=signed.token.split('.');
  assert.deepEqual(decode(h),{alg:'EdDSA',typ:'baazarsetu-listing+jwt',kid:'fixture-key'});
  const claims=decode(p);assert.equal(claims.sub,'seller1');assert.equal(claims.sid,sid);assert.equal(claims.rev,revision);
  assert.equal(claims.op,op);assert.equal(claims.path,path);assert.equal(claims.method,method);
  assert.equal(claims.exp-claims.iat,ttl);assert.equal(claims.nbf,claims.iat);assert.equal(claims.iss,'baazarsetu-commerce-gateway');assert.equal(claims.aud,'baazarsetu-ai-listing');
  assert.equal(await crypto.subtle.verify('Ed25519',pair.publicKey,Buffer.from(sig,'base64url'),new TextEncoder().encode(h+'.'+p)),true);
  const changed=Buffer.from(JSON.stringify({...claims,sub:'seller2'})).toString('base64url');
  assert.equal(await crypto.subtle.verify('Ed25519',pair.publicKey,Buffer.from(sig,'base64url'),new TextEncoder().encode(h+'.'+changed)),false);
  nonces.add(claims.jti);
 }
 assert.equal(nonces.size,rows.length);
 for(const [seller,session,revision,op] of [
  ['default_artisan',sid,1,'asset:read'],['seller1','bad/path',1,'asset:read'],
  ['seller1',sid,-1,'asset:read'],['seller1',sid,0,'session:create'],['seller1',sid,1,'toString'],
 ]) await assert.rejects(signDelegation(key,'fixture-key',seller,session,revision,op),/INVALID_LISTING_SCOPE/);
});
