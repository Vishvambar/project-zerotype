import { createMerchantHandler } from "./handler.ts";
// Edge function uses only publishable/anon key, never service_role for user RPCs.
// Auth is verified inside the handler on every request.
Deno.serve(createMerchantHandler({
  url: Deno.env.get("SUPABASE_URL") ?? "",
  publishableKey: Deno.env.get("SUPABASE_PUBLISHABLE_KEY") ?? Deno.env.get("SUPABASE_ANON_KEY") ?? "",
}));
