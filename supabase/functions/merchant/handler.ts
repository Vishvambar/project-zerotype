// Supabase-only staging HTTP adapter. No service role key is needed for these
// seller/partner RPCs. Verified user JWT is forwarded unchanged to PostgREST.
import { BridgeFault } from "./ai_gateway.ts";
import type { MerchantBridge } from "./merchant_bridge.ts";
type JsonObject = Record<string, unknown>;
type Rpc = { name: string; args: JsonObject; itemsOnly?: boolean };
type Config = { url: string; publishableKey: string };
const ID = /^[A-Za-z0-9_.:-]{1,128}$/;
const MAX_BODY = 65_536;
const MAX_RESPONSE = 2 * 1024 * 1024;
const AUTH = /^Bearer [^\s]{1,8192}$/i;
const ERRORS: Record<string, number> = {
  SELLER_AUTH_REQUIRED: 401, PARTNER_AUTH_REQUIRED: 401,
  NOT_FOUND_OR_NOT_AUTHORIZED: 404, PRODUCT_NOT_FOUND: 404,
  ORDER_NOT_FOUND: 404, CANCEL_CASE_NOT_FOUND: 404, RETURN_CASE_NOT_FOUND: 404,
  INVALID_COMMAND: 422, INVALID_PRICE: 422, INVALID_STOCK: 422,
  PRICE_CONFIRMATION_REQUIRED: 422, INVALID_ORDER_LINES: 422, INVALID_REASON: 422,
  ORDER_TOTAL_TOO_LARGE: 422, INVALID_RETURN_DISPOSITION: 422, UNEXPECTED_RETURN_DISPOSITION: 422,
  INVALID_CANCEL_LINES: 422, INVALID_CANCEL_RESOLUTION: 422, INVALID_RETURN_LINES: 422,
  INVALID_INSPECTION_LINES: 422, INSPECTION_MISSING_LINES: 422, INSPECTION_QUANTITY_EXCEEDED: 422,
  IDEMPOTENCY_CONFLICT: 409, STALE_REVISION: 409, PUBLICATION_PENDING: 409,
  STOCK_BELOW_RESERVED: 409, PRICE_REQUIRES_CONFIRMED_UNLISTING: 409, PRICE_REQUIRES_NO_RESERVATIONS: 409,
  PRODUCT_NOT_VISIBLE: 409, QUOTE_PRICE_CHANGED: 409, INSUFFICIENT_STOCK: 409, ORDER_ALREADY_EXISTS: 409,
  PARTNER_REASSIGNMENT_REQUIRED: 409, INVALID_ORDER_TRANSITION: 409, CANCELLATION_PENDING: 409,
  ITEM_CANCELLATION_PENDING: 409, USE_ITEM_RETURN_WORKFLOW: 409, STOCK_LIMIT_EXCEEDED: 409,
  STOCK_RESERVATION_MISMATCH: 409, ITEM_CANCELLATION_NOT_ALLOWED: 409, CANCEL_CASE_EXISTS: 409,
  CANCEL_CASE_LIMIT: 409, CANCEL_QUANTITY_EXCEEDED: 409, INVALID_CANCEL_CASE_TRANSITION: 409,
  RETURN_REQUIRES_DELIVERED_ORDER: 409, RETURN_CASE_EXISTS: 409, RETURN_CASE_LIMIT: 409,
  RETURN_QUANTITY_EXCEEDED: 409, RETURN_NOT_RECEIVED: 409, INVALID_ITEM_RETURN_TRANSITION: 409,
  ORDER_LIFECYCLE_NOT_PORTED: 409, PRODUCT_NOT_AUTHORIZED: 404, EVENT_NOT_FOUND: 404, EVENT_CURSOR_NOT_FOUND: 404,
  NOT_PUBLISHABLE: 409, PREPARED_MEDIA_REQUIRED: 409, NOT_VISIBLE: 409, EVENT_NOT_PENDING: 409,
  PUBLICATION_STATE_CONFLICT: 409, EXTERNAL_ID_CONFLICT: 409, PUBLICATION_ALREADY_ACCEPTED: 409,
  VISIBILITY_RESULT_REQUIRED: 409, INVALID_VISIBILITY_OUTCOME: 422, EXTERNAL_ID_REQUIRED: 422,
  UNEXPECTED_EXTERNAL_ID: 422, INVALID_PAGE_LIMIT: 422, INVALID_EVENT_PAGE_SIZE: 422, INVALID_PARTNER_RECORD_KIND: 422,
  STATEMENT_NOT_FOUND: 404, INVALID_STATEMENT_LINES: 422, PAYOUT_REFERENCE_REQUIRED: 422,
  INVALID_PAYOUT_AMOUNT: 422, STATEMENT_MERCHANDISE_MISMATCH: 422, STATEMENT_TOTAL_TOO_LARGE: 422,
  ORDER_NOT_READY_FOR_STATEMENT: 409, STALE_STATEMENT_REVISION: 409, STATEMENT_REFERENCE_CONFLICT: 409,
  SUPPORT_CASE_NOT_FOUND: 404, INVALID_SUPPORT_REQUEST: 422, INVALID_SUPPORT_NOTE: 422, INVALID_SUPPORT_REFERENCE: 422,
  SUPPORT_CASE_CLOSED: 409, INVALID_SUPPORT_TRANSITION: 409, INVALID_RECONCILIATION_WINDOW: 422,
  PRIVACY_CONFIRMATION_REQUIRED: 422, AI_LISTING_NOT_AUTHORIZED: 404, AI_CONSENT_WITHDRAWN: 409,
};
class InputError extends Error {
  readonly status: number;
  readonly code: string;
  constructor(status: number, code: string) { super(code); this.status=status; this.code=code; }
}
/** Send only known safe API results or codes, never raw upstream errors. */
function json(value: unknown, status = 200): Response {
  return new Response(JSON.stringify(value), {
    status, headers: { "Content-Type": "application/json", "Cache-Control": "no-store" },
  });
}
/** Validate IDs from path/body against exactly the existing commerce contract. */
function id(value: unknown): string {
  if (typeof value !== "string" || !ID.test(value)) throw new InputError(422, "INVALID_COMMAND");
  return value;
}
/** Read at most a bounded number of bytes rather than trusting Content-Length. */
async function boundedText(body: ReadableStream<Uint8Array> | null, limit: number): Promise<string> {
  if (!body) return "";
  const reader = body.getReader();
  const chunks: Uint8Array[] = [];
  let received = 0;
  try {
    for (;;) {
      const next = await reader.read();
      if (next.done) break;
      received += next.value.byteLength;
      if (received > limit) {
        await reader.cancel();
        throw new InputError(413, "BODY_TOO_LARGE");
      }
      chunks.push(next.value);
    }
  } finally { reader.releaseLock(); }
  const bytes = new Uint8Array(received);
  let offset = 0;
  for (const c of chunks) { bytes.set(c, offset); offset += c.length; }
  return new TextDecoder("utf-8", { fatal: true }).decode(bytes);
}
/** Require a JSON object and command ID for every mutation; reject extra path identity fields. */
async function commandInput(request: Request): Promise<{ key: string; body: JsonObject }> {
  const key = id(request.headers.get("Idempotency-Key"));
  if (request.headers.get("content-type")?.split(";")[0].trim().toLowerCase() !== "application/json")
    throw new InputError(415, "INVALID_COMMAND");
  try {
    const body: unknown = JSON.parse(await boundedText(request.body, MAX_BODY));
    if (!body || typeof body !== "object" || Array.isArray(body)) throw new InputError(422, "INVALID_COMMAND");
    return { key, body: body as JsonObject };
  } catch (error) {
    if (error instanceof InputError) throw error;
    throw new InputError(422, "INVALID_COMMAND");
  }
}
/** Translate only known routes, without forwarding arbitrary RPC names or tenant metadata. */
async function route(request: Request): Promise<Rpc> {
  const u = new URL(request.url);
  // Supabase gateway can preserve the function name; no arbitrary prefixes accepted.
  const prefix = ["/functions/v1/merchant/api/v2/commerce/", "/merchant/api/v2/commerce/", "/api/v2/commerce/"].find(x => u.pathname.startsWith(x));
  if (!prefix) throw new InputError(404, "NOT_FOUND");
  let parts: string[];
  try { parts = u.pathname.slice(prefix.length).split("/").map(decodeURIComponent); } catch { throw new InputError(422, "INVALID_COMMAND"); }
  if (!parts.every(x => ID.test(x))) throw new InputError(422, "INVALID_COMMAND");
  const [a,b,c,d,e,f,g] = parts;
  const n = parts.length;
  const isRecords=request.method==="GET"&&a==="partners"&&n===3&&["catalogue","orders"].includes(c);
  const isEventPage=request.method==="GET"&&a==="partners"&&n===4&&c==="events"&&d==="page";
  const page=(defaultLimit:number)=>{
    for(const key of u.searchParams.keys()) if(!["after","limit"].includes(key)||u.searchParams.getAll(key).length!==1) throw new InputError(422,"INVALID_COMMAND");
    const limit=u.searchParams.get("limit");const after=u.searchParams.get("after");
    if(limit!==null&&(!/^[0-9]{1,3}$/.test(limit)||Number(limit)<1||Number(limit)>100))throw new InputError(422,"INVALID_PAGE_LIMIT");
    return {p_after:after===null?null:id(after),p_limit:limit===null?defaultLimit:Number(limit)};
  };
  const isOperations=request.method==="GET"&&(a==="operations"&&n===1||a==="partners"&&c==="operations"&&n===3);
  if(isOperations){
    for(const key of u.searchParams.keys())if(key!=="older_than_hours"||u.searchParams.getAll(key).length!==1)throw new InputError(422,"INVALID_COMMAND");
    const h=u.searchParams.get("older_than_hours");
    if(h!==null&&(!/^[0-9]{1,3}$/.test(h)||Number(h)<1||Number(h)>168))throw new InputError(422,"INVALID_RECONCILIATION_WINDOW");
    return a==="operations"?{name:"bzs_operations",args:{p_hours:h===null?24:Number(h)}}:{name:"bzs_partner_operations",args:{p_seller:b,p_hours:h===null?24:Number(h)}};
  }
  if(u.search&&!isRecords&&!isEventPage)throw new InputError(422,"INVALID_COMMAND");
  if (request.method === "GET") {
    if(isRecords)return {name:"bzs_partner_records",args:{p_seller:b,p_kind:c,...page(50)}};
    if(isEventPage)return {name:"bzs_partner_events",args:{p_seller:b,...page(100)}};
    if(a==="partners"&&n===3&&c==="events")return {name:"bzs_partner_events",args:{p_seller:b,p_after:null,p_limit:100},itemsOnly:true};
    if(a==="partners"&&n===4&&c==="catalogue")return {name:"bzs_partner_product",args:{p_seller:b,p_catalog:d}};
    if(a==="partners"&&n===4&&c==="orders")return {name:"bzs_partner_order",args:{p_seller:b,p_order:d}};
    if (a==="support"&&n===1)return {name:"bzs_support_list",args:{}};
    if (a==="support"&&n===2)return {name:"bzs_support_get",args:{p_case:b}};
    if (a==="partners"&&c==="support"&&n===3)return {name:"bzs_partner_support_list",args:{p_seller:b}};
    if (a==="partners"&&c==="support"&&n===4)return {name:"bzs_partner_support_get",args:{p_seller:b,p_case:d}};
    if (a==="earnings"&&n===1)return {name:"bzs_earnings",args:{}};
    if (a==="orders"&&n===3&&c==="statements")return {name:"bzs_seller_statements",args:{p_order:b}};
    if (a==="partners"&&c==="orders"&&n===5&&e==="statements")return {name:"bzs_partner_statements",args:{p_seller:b,p_order:d}};
    if (a === "privacy" && n === 1) return {name:"bzs_intake_privacy_list",args:{}};
    if (a === "me" && n === 1) return {name:"bzs_me",args:{}};
    if (a === "catalogue" && n === 1) return {name:"bzs_catalogue",args:{}};
    if (a === "catalogue" && n === 2) return {name:"bzs_get_product",args:{p_catalog:b}};
    if (a === "orders" && n === 1) return {name:"bzs_orders",args:{}};
    if (a === "orders" && n === 2) return {name:"bzs_get_order",args:{p_order:b}};
    if (a === "orders" && n === 3 && ["cancellations","returns"].includes(c))
      return {name:"bzs_seller_cases",args:{p_order:b,p_kind:c==="returns"?"return":"cancel"}};
    if (a === "partners" && c==="orders" && n===5 && ["cancellations","returns"].includes(e))
      return {name:"bzs_partner_cases",args:{p_seller:b,p_order:d,p_kind:e==="returns"?"return":"cancel"}};
    throw new InputError(501,"NOT_PORTED");
  }
  if (request.method !== "POST") throw new InputError(405,"METHOD_NOT_ALLOWED");
  if(a==="partners"&&c==="events"&&n===5&&e==="ack"){
    const key=id(request.headers.get("Idempotency-Key"));
    if(request.body!==null){const data=await boundedText(request.body,MAX_BODY);if(data.trim()!==""&&data.trim()!=="{}")throw new InputError(422,"INVALID_COMMAND");}
    return {name:"bzs_ack_event",args:{p_seller:b,p_event:d,p_key:key}};
  }
  const {key,body}=await commandInput(request);
  if(a==="privacy"&&n===2&&b==="withdraw"){
    if(Object.keys(body).length!==2||typeof body.session_id!=="string"||typeof body.confirmed!=="boolean")throw new InputError(422,"INVALID_COMMAND");
    return {name:"bzs_intake_privacy_withdraw",args:{p_session:id(body.session_id),p_confirmed:body.confirmed}};
  }
  if(a==="support"&&n===1)return {name:"bzs_support_open",args:{p_key:key,p_body:body}};
  if(a==="support"&&n===3&&c==="action")return {name:"bzs_support_action",args:{p_case:b,p_key:key,p_body:body}};
  if(a==="partners"&&c==="support"&&n===5&&e==="action")return {name:"bzs_partner_support_action",args:{p_seller:b,p_case:d,p_key:key,p_body:body}};
  if(a==="catalogue"&&n===3&&c==="visibility")return {name:"bzs_visibility_request",args:{p_catalog:b,p_key:key,p_body:body}};
  if(a==="partners"&&c==="catalogue"&&n===5&&e==="visibility-result")return {name:"bzs_visibility_result",args:{p_seller:b,p_catalog:d,p_key:key,p_body:body}};
  if (a==="catalogue" && n===3 && ["stock","price"].includes(c))
    return {name:"bzs_catalogue_command",args:{p_catalog:b,p_key:key,p_operation:c,p_body:body}};
  if (a==="orders" && n===3 && c==="action")
    return {name:"bzs_seller_order_action",args:{p_order:b,p_key:key,p_body:body}};
  if (a==="orders" && n===3 && c==="cancellations") {
    const { case_id, ...rest }=body;
    return {name:"bzs_seller_case_command",args:{p_order:b,p_case:id(case_id),p_key:key,p_action:"cancel_request",p_body:rest}};
  }
  if (a==="orders" && n===5 && c==="returns" && e==="inspect")
    return {name:"bzs_seller_case_command",args:{p_order:b,p_case:d,p_key:key,p_action:"return_inspect",p_body:body}};
  if (a==="partners" && c==="orders") {
    if (n===4 && d==="reserve") return {name:"bzs_reserve_order",args:{p_seller:b,p_key:key,p_body:body}};
    if (n===5 && e==="statement")return {name:"bzs_report_statement",args:{p_seller:b,p_order:d,p_key:key,p_body:body}};
    if (n===5 && e==="event") return {name:"bzs_partner_order_event",args:{p_seller:b,p_order:d,p_key:key,p_body:body}};
    if (n===5 && ["cancellations","returns"].includes(e)) {
      const {case_id,...rest}=body;
      return {name:"bzs_partner_case_command",args:{p_seller:b,p_order:d,p_case:id(case_id),p_key:key,p_action:e==="returns"?"return_request":"cancel_request",p_body:rest}};
    }
    if (n===7 && e==="cancellations" && g==="resolve")
      return {name:"bzs_partner_case_command",args:{p_seller:b,p_order:d,p_case:f,p_key:key,p_action:"cancel_resolve",p_body:body}};
    if (n===7 && e==="returns" && g==="event")
      return {name:"bzs_partner_case_command",args:{p_seller:b,p_order:d,p_case:f,p_key:key,p_action:"return_event",p_body:body}};
  }
  throw new InputError(501,"NOT_PORTED");
}
/** Use the operator's exact HTTPS project origin; no client-selected hosts or service keys. */
export function createMerchantHandler(config: Config, transport: typeof fetch = fetch, bridge?: MerchantBridge) {
  const base=new URL(config.url);
  if (base.protocol!=="https:" || base.username || base.password || base.pathname!=="/" || base.search || base.hash ||
      !config.publishableKey || config.publishableKey.startsWith("sb_secret_"))
    throw new Error("Invalid Supabase staging config");
  // Legacy JWT-form anon keys are accepted only if the decoded role is anon.
  if (!config.publishableKey.startsWith("sb_publishable_")) {
    try {
      const segments=config.publishableKey.split(".");
      if (segments.length!==3 || JSON.parse(atob(segments[1].replace(/-/g,"+").replace(/_/g,"/"))).role!=="anon") throw new Error();
    } catch { throw new Error("Non-publishable Supabase key denied"); }
  }
  return async(request:Request):Promise<Response> => {
    const auth=request.headers.get("Authorization")??"";
    if (!AUTH.test(auth) || /^Bearer sb_(?:secret|publishable)_/i.test(auth) || request.headers.has("X-Seller-Id") || request.headers.has("X-API-Key"))
      return json({detail:"SELLER_AUTH_REQUIRED"},401);
    try {
      // Explicit server-side Auth verification before forwarding to PostgREST: no
      // trust in locally decoded JWTs, user_metadata, body ownership or legacy keys.
      const upstreamHeaders={Authorization:auth,apikey:config.publishableKey};
      const verified=await transport(new URL("/auth/v1/user",base),{headers:upstreamHeaders,redirect:"error",signal:AbortSignal.timeout(8000)});
      if (!verified.ok) return json({detail:verified.status===401||verified.status===403?"SELLER_AUTH_REQUIRED":"AUTH_UNAVAILABLE"},verified.status===401||verified.status===403?401:503);
      const user=JSON.parse(await boundedText(verified.body,MAX_RESPONSE));
      if (!user || user.role!=="authenticated" || typeof user.id!=="string" || !/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/.test(user.id)) return json({detail:"SELLER_AUTH_REQUIRED"},401);
      if(bridge?.matches(request)) return await bridge.handle(request,{userId:user.id,authorization:auth});
      const rpc=await route(request);
      const result=await transport(new URL("/rest/v1/rpc/"+rpc.name,base),{
        method:"POST",headers:{...upstreamHeaders,"Content-Type":"application/json"},body:JSON.stringify(rpc.args),redirect:"error",signal:AbortSignal.timeout(12000),
      });
      const data=JSON.parse(await boundedText(result.body,MAX_RESPONSE));
      if (result.ok) return json(rpc.itemsOnly ? data.items : data);
      const safe=typeof data?.message==="string" && Object.hasOwn(ERRORS,data.message)?data.message:null;
      if (safe) return json({detail:safe},ERRORS[safe]);
      return json({detail:result.status===401?"SELLER_AUTH_REQUIRED":"COMMERCE_UNAVAILABLE"},result.status===401?401:503);
    } catch (error) {
      if(error instanceof BridgeFault){
        const result=json({detail:error.code},error.status);
        if(error.status===429)result.headers.set("Retry-After","60");
        return result;
      }
      if (error instanceof InputError) return json({detail:error.code},error.status);
      return json({detail:"COMMERCE_UNAVAILABLE"},503);
    }
  };
}
