// Staged WebCrypto signer for the existing private AI protocol. No endpoint
// is wired yet. Only an independently authenticated seller scope may be used.
const ROOT = "/api/v2/listing-sessions";
const SESSION = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;
const SELLER = /^[A-Za-z0-9_-]{1,80}$/;
const KEY_ID = /^[A-Za-z0-9_.:-]{1,128}$/;
export type Operation = "session:create" | "session:read" | "session:answer" | "session:retry" | "session:approve" | "receipt:read" | "asset:read";
const ROUTES = {
  "session:create": ["POST", ""],
  "session:read": ["GET", ""],
  "session:answer": ["PATCH", "/answers"],
  "session:retry": ["POST", "/retry"],
  "session:approve": ["POST", "/approve"],
  "receipt:read": ["GET", "/receipt"],
  "asset:read": ["GET", "/prepared-image"],
} as const;
/** Canonical URL-safe JOSE encoding, without key disclosure or padding. */
function b64url(bytes: Uint8Array): string {
  return btoa(Array.from(bytes, c=>String.fromCharCode(c)).join("")).replace(/\+/g,"-").replace(/\//g,"_").replace(/=+$/,"");
}
/** Import a dedicated private signing key from trusted server configuration. */
export async function importDelegationKey(pkcs8: Uint8Array<ArrayBuffer>): Promise<CryptoKey> {
  return crypto.subtle.importKey("pkcs8",pkcs8,{name:"Ed25519"},false,["sign"]);
}
/** Derive route, method, scope, fresh nonce and exact lifetime server-side. */
export async function signDelegation(key: CryptoKey, keyId: string, seller: string, session: string, revision: number, operation: Operation) {
  if(!KEY_ID.test(keyId)||!SELLER.test(seller)||seller==="default_artisan"||!SESSION.test(session)||
     !Object.hasOwn(ROUTES,operation)||!Number.isSafeInteger(revision)||
     (operation==="session:create"||operation==="session:read"?revision!==-1:revision<0)||
     key.type!=="private"||key.algorithm.name!=="Ed25519"||!key.usages.includes("sign")) throw new Error("INVALID_LISTING_SCOPE");
  const [method,suffix]=ROUTES[operation];
  const path=operation==="session:create"?ROOT:ROOT+"/"+session+suffix;
  const now=Math.floor(Date.now()/1000);
  const header={alg:"EdDSA",typ:"baazarsetu-listing+jwt",kid:keyId};
  const claims={iss:"baazarsetu-commerce-gateway",aud:"baazarsetu-ai-listing",sub:seller,sid:session,rev:revision,op:operation,method,path,
    iat:now,nbf:now,exp:now+(operation==="session:create"?60:30),jti:crypto.randomUUID()};
  const encoder=new TextEncoder();
  const payload=b64url(encoder.encode(JSON.stringify(header)))+"."+b64url(encoder.encode(JSON.stringify(claims)));
  const sig=await crypto.subtle.sign("Ed25519",key,encoder.encode(payload));
  return {token:payload+"."+b64url(new Uint8Array(sig)),method,path};
}
