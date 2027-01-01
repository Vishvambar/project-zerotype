// TEST-ONLY helper; no route, caller-supplied URL, capability, or network call.
import { boundedBytes, BridgeFault, sha256 } from "../functions/merchant/ai_gateway.ts";

const MAX_ORIGINAL_BYTES = 8 * 1024 * 1024;
const ORIGINAL_MIME = "application/octet-stream";

/** Convert an already authenticated server-side Storage response into a bounded
 * byte proof. Actual content must be read; metadata, mobile SHA and ACKs are
 * not proof. Missing or encoded objects do not produce a checkpoint.
 */
export async function stagedMediaProof(response: Response): Promise<{
 sha256: string; bytes: number; mime: typeof ORIGINAL_MIME;
}> {
 if (!response.ok) throw new BridgeFault(503,"STAGED_OBJECT_UNAVAILABLE");
 if ((response.headers.get("content-type") || "").split(";")[0].trim().toLowerCase() !== ORIGINAL_MIME ||
  (response.headers.get("content-encoding") || "identity").toLowerCase() !== "identity")
  throw new BridgeFault(502,"STAGED_MEDIA_MIME");
 const bytes = await boundedBytes(response.body,MAX_ORIGINAL_BYTES,413);
 if (!bytes.length) throw new BridgeFault(502,"STAGED_EMPTY_OBJECT");
 return {sha256: await sha256(bytes), bytes: bytes.length, mime: ORIGINAL_MIME};
}
