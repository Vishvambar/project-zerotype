import { createMerchantHandler } from "./handler.ts";
import { createMerchantBridge } from "./merchant_bridge.ts";
import { importDelegationKey } from "./delegation.ts";

// Host-only configuration; never supplied by a phone or emitted in errors.
const url=Deno.env.get("SUPABASE_URL")??"";
const publishableKey=Deno.env.get("SUPABASE_PUBLISHABLE_KEY")??Deno.env.get("SUPABASE_ANON_KEY")??"";
const aiOrigin=Deno.env.get("BZS_AI_ORIGIN");
const encodedKey=Deno.env.get("BZS_AI_DELEGATION_PKCS8_BASE64");
const keyId=Deno.env.get("BZS_AI_DELEGATION_KEY_ID");
const serviceKey=Deno.env.get("BZS_SUPABASE_SECRET_KEY")??Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
let bridge;
if(aiOrigin&&encodedKey&&keyId&&serviceKey){
 const privateKey=await importDelegationKey(Uint8Array.from(atob(encodedKey),c=>c.charCodeAt(0)));
 bridge=createMerchantBridge({projectUrl:url,publishableKey,serviceKey,ai:{origin:aiOrigin,key:privateKey,keyId}});
}
// Missing AI bridge settings leave the previously verified commerce-only API
// working. Unported AI paths fail closed; no fallback to a pilot credential.
Deno.serve(createMerchantHandler({url,publishableKey},fetch,bridge));
