/** Resolve current Supabase-injected named keys without exposing their values.
 * Local/legacy deployments retain the previous single-key fallback.
 * If a named dictionary is malformed or missing its default, fail closed.
 */
type ReadEnv = (name:string)=>string|undefined;
function namedDefault(raw:string|undefined,type:"publishable"|"secret"):string|undefined{
 if(raw===undefined)return undefined;
 try {
  const keys:unknown=JSON.parse(raw);
  if(!keys||typeof keys!=="object"||Array.isArray(keys)||!Object.hasOwn(keys,"default"))throw Error();
  const value=(keys as Record<string,unknown>).default;
  if(typeof value!=="string"||!new RegExp("^sb_"+type+"_[A-Za-z0-9_-]{12,}$").test(value))throw Error();
  return value;
 }catch{throw new Error("Invalid provider-managed "+type+" key dictionary");}
}
export function resolveMerchantEnvironment(read:ReadEnv){
 const url=read("SUPABASE_URL")??"";
 const publishableKey=namedDefault(read("SUPABASE_PUBLISHABLE_KEYS"),"publishable")??
  read("SUPABASE_PUBLISHABLE_KEY")??read("SUPABASE_ANON_KEY")??"";
 // Explicit operator override remains available, but the normal hosted path
 // needs no duplicate service key configured or passed by the owner.
 const serviceKey=read("BZS_SUPABASE_SECRET_KEY")??
  namedDefault(read("SUPABASE_SECRET_KEYS"),"secret")??read("SUPABASE_SERVICE_ROLE_KEY");
 return {url,publishableKey,serviceKey};
}
