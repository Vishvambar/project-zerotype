# Supabase-only merchant migration (staging; not a deployment)

Owner decision 31 Dec 2026: Supabase Auth + PostgreSQL RPC + private Storage +
Edge Functions, with Kaggle for AI **testing**. Preserve the existing tested
FastAPI/SQLite merchant app and pilot APK until full contract parity. Do not
point a real seller at these migrations yet. No real account, service-role key,
Supabase project URL, hosted deployment, payment or ONDC partner is configured.

## What is implemented

- `202612310001`: new isolated `bzs_private` schema derived from the existing
  commerce v3 schema, support ledger and minimal intake/admission audit.
  Native BIGINT for paise/revisions and a stable outbox identity sequence.
  All private tables enable RLS and deny public/anon/authenticated direct access.
  Legacy Supabase tables remain unchanged.
- `202612310002`: authenticated seller RPCs for identity, catalogue, exact
  product, stock and confirmed price. Operator-managed Auth UUID-to-seller
  enrollment; no self-enrollment or caller-supplied seller scope. Private
  security-definer helpers have empty search paths, qualified names and no
  client grants. Explicit confirmation, scalar validation, revision checks,
  tenant serialization, idempotent command response and outbox are atomic.
- `202612310003`: operator-managed mutually exclusive partner enrollment;
  assigned-partner reservation RPC, exact quote validation, atomic multi-line
  stock reserve and seller-only reserved order read. No direct stock editing
  by partner; no live partner or buyer payments. Every future writer must use
  the same seller enrollment row lock. Existing cancellation/return summary
  projection is handled in the following migration; reserved-only read remains
  deliberately fail closed on other lifecycle states.
- `202612310004`: seller acceptance/packing/cancel intent, partner handoff/delivery/cancel and rejection, full order projection including partial-case summaries. Aggregate partner return events explicitly denied (the old HTTP boundary already requires seller inspection).
- `202612310005`: quantity-level cancellation and return; partner-only resolution/physical receipt/completion, exact seller inspection, rejected claims and zero-sellable damaged items, immutable original quantities and paise.
- `202612310006`: publication request and exact receipt-bound prepared-byte hash, partner ACCEPTED vs VISIBLE/REJECTED and unlisting states; safe partner product/order projections, bounded sequence-based outbox and acknowledged-cursor handling.
- `202612310007`: itemized immutable statement revisions, exact gross/variance and partner-reported payout reference; never claim a bank payment.
- `202612310008`: support case ledger, scoped local dialogue, independent intent IDs, assigned-partner proposal and seller-only closure. No actual network grievance filing.
- `202612310009`: stable read-only projections and one-snapshot reconciliation of stock, stale orders and events. Flags only; does not release stock or change state.
- `202612310010`: service-role-only consent/admission and verified receipt import, Auth UUID re-bound to an enrolled seller, exact paise and immutable raw receipt SHA-256 version (not silently equal to earlier Python-canonical hash).
- `202612310011`: server-only prepared-image Storage, private restrictive policies even if broad client grants exist, durable plan/finalize journal, exact receipt and decoded image proof, partner-only read while seller-authorized, no direct object URL.
- `202612310012`: separately private raw evidence bucket + consent v2 + durable intake manifest, exact original-byte SHA and no upstream AI submission until the Storage archive is complete. Story/recordings remain private; no real data or retention/deletion action.
- `functions/merchant`: partial TypeScript Edge HTTP adapter preserving the existing URL contract for the implemented seller and assigned-partner actions. Explicit Auth user check using the operator project URL and publishable/anon key, then user JWT forwarded to allowlisted RPCs. Does not use privileged keys or issue direct table writes. Unported paths fail closed, not fake success. When configured with optional server-only bridge secrets, the same function handles listing sessions, raw archive, receipt import, prepared media and scoped partner asset retrieval. Local config explicitly disables gateway JWT precheck and verifies Auth /user for every request; no hosted Edge deployment yet.

Prepared bytes remain in the old fixture schema only for baseline parity. New trusted prepared assets use private Storage with immutable references, verified SHA-256, scope checks and recovery journaling. Never upload real images to this stage.

### Private Storage acknowledgement recovery (branch-only)

A Storage write can commit before its HTTP acknowledgement is lost. The Edge
bridge now handles an ambiguous transport exception with one bounded,
authorization-checked private readback at the already allocated immutable key.
It checks the exact SHA-256, MIME and byte count before resuming; rechecks
seller consent before and after the probe; and does not send a second write
or dispatch AI before the complete existing raw manifest is archived. A
missing/corrupt object, explicit provider failure, withdrawn consent or
aborted overall request still fails closed. Prepared images use the same
recovery helper, and catalogue finalization still requires exact receipt
validation. No client-facing path, migration, public object access, upsert,
additional automatic retry, or new dependency was introduced.

The isolated SQL/Edge tests inject committed/lost ACK, before-commit loss,
wrong bytes/MIME, cross-seller and changed-manifest attempts, consent withdrawal
before/during readback, client abort and prepared-image receipt replay. They do
not establish actual mobile-network performance or hosted Storage behaviour.
This change avoids repeating the entire phone intake for one proven
server-side failure path; it does not resume an interrupted phone-to-Edge
multipart transfer or turn the synchronous AI call into a durable queue.
Follow the separately documented device/Edge resource/weak-network release gates.
Official provider references: [standard uploads](https://supabase.com/docs/guides/storage/uploads/standard-uploads)
and [resumable uploads](https://supabase.com/docs/guides/storage/uploads/resumable-uploads).
No staging deployment, real data or APK build is part of this change.

### Manifest-first upload checkpoint contract (isolated proposal, not migration)

The acknowledgement-recovery branch still transfers the whole phone multipart
body to the Edge before a durable archive exists. A separate, test-only proposal
under `supabase/proposals/` now proves a narrower prerequisite for a future
resumable transport: persistent per-original checkpoints under the **existing
immutable, seller/consent-bound manifest**. The SQL is intentionally outside
`migrations/`; it creates no bucket or runtime grant, public RPC, signed token,
worker job, route or client change. It must never be loaded into a live database
as-is. The existing merchant handler and direct multipart flow are unchanged.
Only the disposable test database loads the proposal and grants selected
entrypoints to a separate NOLOGIN fixture-worker role.

- The server allocates one immutable attempt path per manifest slot, scoped by
  seller, session, slot, random attempt ID and expected SHA-256. Exact request-key
  replay returns the same attempt; restart snapshot reads persistent state without
  allocating a new path. A rejected attempt is retained, never overwritten, and
  a new attempt gets a different path. A partial unique index permits one active
  attempt per slot; the prototype caps attempts at three.
- Only a trusted server's bounded private response read produces a byte proof;
  Storage metadata and a client digest alone are insufficient. The proposal checks
  the exact stage key, existing private object metadata, expected SHA-256, count
  and MIME; mismatched proof quarantines the attempt. A separate exact canonical
  readback proof is required for promotion. Replays do not create another attempt
  or alter verified identity; missing upload/copy ACKs can be recovered by
  re-reading the same object rather than issuing a new path.
- Consent and active principal are rechecked on every stage operation using the
  same privacy/session lock order as the current raw ledger. Only when **every**
  original is promoted may the existing finalizer mark the raw manifest archived.
  No AI dispatch occurs. The future worker must re-read actual canonical bytes
  and recheck consent before use. SQL itself trusts the supplied server proof;
  local storage metadata fixtures do not certify hosted provider bytes.
- The file-backed SQL test closes/reopens the database between plan, verification,
  promotion and finalize and verifies the same state/attempt after ignored ACKs.
  Tests reject foreign actors, changed manifest, incorrect/missing/public object,
  bad proof, abandoned/late path resurrection, withdrawal, deactivated enrollment,
  direct table access and runtime-role execution. The byte-proof helper rejects
  empty, oversized, encoded, wrong-MIME and unsuccessful responses.

**Provider and production gates.** Supabase recommends resumable upload for
unstable connections and files above 6 MB, with 6 MiB TUS chunks. The resumable
upload URL may last up to 24 hours; the signed upload capability lasts 2 hours.
A signed capability bypasses subsequent policy checks and cannot be revoked
individually; a request accepted just before expiry can complete afterwards.
Therefore withdrawal/abandonment prevents promotion and AI use but does not
assert remote-transfer cancellation or deletion. Do not create capabilities until
private staging bucket policy, fixed path binding, no-upsert, exact expiry,
quota reservation, rate limits, cleanup after capability expiry and no sensitive
logging have been designed and tested. With three full 28 MiB attempts retained,
one maximum session could consume 84 MiB staging plus 28 MiB canonical before
prepared images or existing usage. At a conservative 800 MB planning limit, only
six such sessions fit; this is arithmetic, not measured usage. Attempt caps are
not quota gates. Do not delete storage metadata via SQL; use authorized Storage
API retention workflows if separately approved.

Before a production change, fence staged vs legacy intake mode for each session
(the current legacy raw finalizer remains independently available, deliberately
not converted by this isolated proposal); design a new, explicit upload notice and
the restricted server-only capability issuer; then integrate verified upload
transport, staging copy/readback, fresh scoped worker access, durable dispatch
queue and transaction/failure handling. Confirm real multi-connection races,
Deno/Edge CPU-memory limits, actual provider expiry/path behavior, device/network
interruptions, quota and cleanup before enabling. No APK, live Storage, hosted
migration or GPU/ASR was used here. This is a checkpoint contract, not an
implementation or benchmark of TUS transfer.

Sources: [Supabase resumable uploads](https://supabase.com/docs/guides/storage/uploads/resumable-uploads),
[upload FAQ and expiry/revocation](https://supabase.com/docs/guides/storage/uploads/faq),
[Storage policy permissions](https://supabase.com/docs/guides/storage/security/access-control),
and [signed upload token expiration changelog](https://supabase.com/changelog/storage-signed-url-expiration-required).

### Transport-mode fence and quota reservations (isolated proposal only)

The next test-only extension, `supabase/proposals/transport_mode_quota_v1.sql`,
depends on the earlier checkpoint fixture. It refuses installation without the
dedicated NOLOGIN fixture role. It is **not** a migration. Existing public legacy
wrappers are overridden **inside the disposable test database only** so both
paths exercise their real SQL contracts; production wrappers, Edge, app and
migration files remain unchanged. There is no new public RPC or runtime grant.

- **Immutable transport:** an existing raw manifest is LEGACY. A new manifest
  atomically claims LEGACY or STAGED under the same owner/consent/session lock as
  the raw ledger. The legacy raw plan, finalize and retry wrappers deny a staged
  session even with the same files; the staged path cannot adopt a legacy
  manifest. A trigger prevents accidental changes to mode, identity or reopening
  after explicit abandonment. Abandonment does not delete evidence. Before
  actual staged worker dispatch, fence the remaining legacy read/answer/approve
  routes and direct worker actions as well; this fixture does not route an AI job.
- **Quota reservation:** new staged manifest and transport claim roll back if
  full capacity cannot be reserved. Each original reserves exact canonical bytes
  and one **8 MiB staging bucket-ceiling** hold, not merely its claimed size.
  On first allocation that stage hold is linked to the exact attempt. New
  rejected-attempt replacements need an additional hold. Request-key replay
  never adds capacity. A single versioned global quota row serializes sums and writes
  after the session lock; an older repeatable-read writer must retry the whole
  transaction instead of using a stale snapshot (native concurrency test still
  required). Global and per-seller caps are explicit operator
  budget slices, not provider usage. No config means no reservation.
- **Capability and settlement:** actual signer is not implemented. Its future
  prerequisite records a durable, non-shortenable expiry/in-flight fence for
  the reserved OPEN path, checks the private bucket's configured size/MIME
  and current global/seller caps, and refuses expired replay or an already
  present object. A separate trusted reconciliation operation requires exact
  reservation/object identity, a provider-closed observation and elapsed fence.
  HELD charges the ceiling, RETAINED charges verified actual retained bytes,
  RELEASED charges zero once eligible terminal bytes are provider-confirmed
  absent. No deletion occurs. Rejected, withdrawn or abandoned data is not
  automatically free capacity. Unarchived abandoned manifests may release
  unused holds with proof; archived canonical evidence is not released here.
  Late/oversized/changed observed objects record an ANOMALY, retain conservative
  charged bytes and block all new staged capacities/capabilities until operator
  reconciliation. This cannot prevent unobserved out-of-band provider writes.

**Capacity correction:** for four originals totaling 28 MiB, the initial
conservative reservation is 32 MiB stage + 28 MiB canonical = 60 MiB. Three
allocated attempts per slot can hold 96 MiB stage + 28 MiB canonical = 124 MiB
before prepared media or other usage, larger than the earlier 112 MiB estimate
which assumed actual retained bytes never exceeded manifest totals. At an
illustrative 800 MB dedicated budget only six worst-case holds fit, and twelve
first-attempt maximum holds. Supabase's Storage plan/billing quota is averaged
across the billing period, not a live byte cap; a project-level budget slice
must be reconciled against actual current usage, partial uploads, existing
legacy/prepared/other projects, retention and safety margin. Do not allocate
the advertised Free 1 GB wholesale or assume deletion refunds prior usage.

The proposal tests submit competing SQL requests concurrently to embedded PGlite
(which serializes a single connection; not native independent-connection
proof), verify transaction rollback and exact global/seller sums, persistent
restart/replay, cross-tenant mode exclusion, quota reduction, terminal release,
capability fences, retained and late-object accounting. Only the test role can
call the new private functions. A disposal test refuses loading this proposal
without that role. No real upload token, provider, hosted DB, network, device,
AI, APK or migration work. Remaining prerequisites are a real native PostgreSQL
multi-connection lock/race test, actual bucket limit/expiry/copy/absence proofs,
quota reconciliation including non-staged usage and egress, explicit approved
retention/deletion policy, complete route/dispatch-mode isolation and durable
queue, device/TUS interruptions and authorization review. Source: [bucket
file limits](https://supabase.com/docs/guides/storage/uploads/file-limits),
[storage usage/billing](https://supabase.com/docs/guides/platform/manage-your-usage/storage-size),
[upload expiry/revocation](https://supabase.com/docs/guides/storage/uploads/faq).

## Test and release gates

Run from `supabase/tests`: `npm ci --ignore-scripts`, then `npm run typecheck` and `npm test`.
PGlite runs actual PostgreSQL SQL in-process, with simulated Auth UUIDs and
two seller/partner enrollments; it does not certify hosted Auth, PostgREST,
Edge Functions or independent connections. The native CI test uses a
disposable PostgreSQL service and verifies concurrent reservation/replay and the native fulfillment/inspected-return flow. The earlier 3-migration native run passed on PostgreSQL 16: https://github.com/Vishvambar/project-zerotype/actions/runs/52988168514 . Updated native CI must rerun; local Edge tests use simulated Auth/upstream HTTP responses, not a hosted Deno runtime.
No actual Supabase keys or project needed.

| Remaining milestone | Binary acceptance condition |
| --- | --- |
| Order lifecycle (staged implementation) | Confirm parity of the remaining negative cases and hosted/multi-connection operation; aggregate returns must not bypass inspection |
| Partner outbox and reporting (staged) | Monotonic sequence/cursor, seller/partner permissions, visibility acceptance vs visible distinction, reconciliation and exact itemized settlements |
| Support (staged) and audit | Same seller-only closure and assigned-partner response semantics; durable admission and consent; retention/withdrawal design |
| AI bridge | Edge Functions with verified auth and server-only Ed25519 delegation; exact receipts/media; pinned operator-configured AI endpoint; no user URL or raw evidence leakage |
| Storage | Private buckets, exact prepared image hash, ownership and explicit consent, versioned object references, recovery and deletion semantics |
| Mobile integration (staged) | Supabase Auth session and existing API routes through Edge Functions, real user token validation, existing English/Hindi/Marathi UX retained, no service secret in APK |
| Hosted validation | Scoped staging Supabase project; Auth/PostgREST/Storage/Edge behavior and key rotation, cross-tenant attacks, replay, restore, native device and GPU checks |
| Production | Actual SNP sandbox and commercial approval, legal/privacy and operations, actual seller pilot, stable GPU hosting (Kaggle is testing only) |

Do not run the hosted migration until owner-provided staging project access
is available and staging schema/cutover reviewed. The old APK and FastAPI runtime remain unchanged and runnable; the new mobile client must explicitly opt into Supabase merchant mode. Never deploy from feature branch
automatically; CI is testing only. Do not replace old production data or
delete existing objects. A future import must preserve original receipt
hashes, command fingerprints/responses, ordered outbox and all audit evidence,
with before/after row counts/hashes and rollback plan. Critical: the older support ledger stores only Python-canonical request hashes, not request JSON. The new PostgreSQL JSONB canonical representation differs. Never recalculate or silently weaken replay checks: old support command keys must be quarantined or a verified compatibility migration implemented before importing them, with no duplicated ticket effects. The current implementation assumes a fresh staging database only.

Reference: [Auth](https://supabase.com/docs/guides/auth),
[Row Level Security](https://supabase.com/docs/guides/database/postgres/row-level-security),
[Edge Function limits](https://supabase.com/docs/guides/functions/limits).

### Next gate: secure AI and private Storage bridge

The existing Python gateway is the contract reference, not a live host. The staged WebCrypto signer derives all seven exact operations and passes Node signature/tamper tests, Python PyJWT and actual private verifier tests: all 7 accepted, 7 replays and 8 malformed/expired/wrong-scope/header variants denied. Private AI branch a1b14b0 adds decoded safe-static-image validation and exact dimension/proof headers; 4 CPU helper tests and isolated actual byte verifier checks passed. The frontend Edge bridge uses this protocol and simulated upstream/providers; real GPU/hosted testing remains. Preserve the exact JWS token: issuer `baazarsetu-commerce-gateway`, audience
`baazarsetu-ai-listing`, type `baazarsetu-listing+jwt`, configured key ID,
seller/session/operation/method/path/revision, iat/nbf/exp/jti; create TTL
60 s and others 30 s. Verify cross-language signatures against actual existing
private AI verifier using generated test keys and exact claim/method/path
bindings, replay, stale revision, wrong tenant, and tampered asset tests.
No user token forwarded to Kaggle. A project-specific trusted AI origin is
operator configuration; do not accept client-submitted tunnel URLs in merchant
mode or log signing keys, user tokens or raw receipts. Existing direct pilot
may retain endpoint entry independently.

Supabase private Storage must distinguish raw evidence from prepared image
exports. Allocate tenant-and-session-bound object keys on the server; no
client arbitrary object URLs or cross-tenant reads. Issue short-lived
upload permissions only after valid seller membership and consent. Verify
actual byte count/hash, MIME, creation state and exact approved receipt before
allowing the AI worker or partner read. Store exact immutable prepared bytes,
asset SHA-256 and receipt hash before publication. Do not silently substitute
a stale image or mark a failed upload complete. Use a durable two-phase object
staging ledger and reconciliation to handle upload/database atomicity mismatch.

The current Python gateway accepts up to 3 photos plus optional voice,
each up to 25 MiB, with bounded multipart fields; a straight port that buffers
all files repeatedly may exceed Edge CPU/memory/runtime limits. Test Deno
streaming multipart/Storage transfer, worst-case sizes, content inspection,
and timeout/abort handling before enabling the route. The staged Edge bridge now enforces a deliberately smaller aggregate 28 MiB raw archive and 8 MiB per original, retains exact bytes, requires v2 Storage notice, and checks a request-scoped 120-second network deadline; no silent recompression. The existing pilot remains unchanged. Validate the new caps, actual Edge memory/CPU and real camera submissions before a seller pilot. Actual Kaggle tunnel changes are applied only
to the operator-controlled test secret. Do not use Kaggle for live sellers.

Use a new isolated staging Supabase project (not any existing team production
database). Owner/admin creates project and enters secrets through secure
provider settings, never chat or repository. Public project URL and
publishable key are enough for native app setup; the AI signing key and any
privileged Storage/backend credentials remain Edge-only. Current migrations
are intentionally not auto-deployed. Hosted Auth/PostgREST claims, API grants,
RLS, Storage signed upload/download, Deno runtime and native phone end-to-end
must be verified after staging access is provided.

## Native staging app (no APK or hosted deployment yet)

Explicit native mode selects the Supabase Auth login rather than the legacy
OIDC merchant host or development pilot:

```bash
flutter run \
  --dart-define=BAAZARSETU_MODE=supabase-merchant \
  --dart-define=BAAZARSETU_SUPABASE_URL=https://YOUR-STAGING-PROJECT.supabase.co \
  --dart-define=BAAZARSETU_SUPABASE_PUBLISHABLE_KEY=YOUR_PUBLIC_PUBLISHABLE_KEY
```

The operator must configure a separate staging project, Auth test seller and
partner accounts, and their exact UUID-to-actor enrollment before the app is
usable. The login screen uses enrolled test email/password accounts and
in-memory refresh-token rotation; no self-signup, password logging or local
credential persistence. This is the initial test login, not a proposal to
force rural artisans into email-based production login. Phone OTP/localized
onboarding requires separate provider/cost and field validation.

The app derives the fixed merchant endpoint `/functions/v1/merchant` from
the project HTTPS origin and verifies `/api/v2/commerce/me` before rendering
a seller workspace and after every changed access token. It forwards the
public API key and user JWT to the Edge origin only. Legacy root-only pilot
endpoint entry cannot override merchant mode. New intake notice explicitly
describes private cloud storage and preserves original bytes; oversized
files fail before sending, not silently recompressed. The production
retention/withdrawal path and actual device testing remain release gates.

Operator-only secrets needed later in the Edge Function environment:
`BZS_AI_ORIGIN` (trusted current Kaggle test tunnel origin),
`BZS_AI_DELEGATION_PKCS8_BASE64`, `BZS_AI_DELEGATION_KEY_ID`, and
Optionally `BZS_SUPABASE_SECRET_KEY` only if an explicit server-side override is required. The normal hosted deployment reads the provider-managed named default publishable and secret keys from the injected JSON dictionaries (legacy single-key environment remains supported). See [official Supabase environment variables](https://supabase.com/docs/guides/functions/secrets). Do not copy the automatically injected private key into chat or Git.
The corresponding public PEM/key ID goes only to the delegated AI server.
Use a dedicated generated key pair, never paste private keys into chat,
GitHub, mobile build flags or test fixtures. The new private AI branch
must include the prepared-image validation header milestone a1b14b0.

Before any live staging deployment: review target project identity,
backups and migrations (`supabase db push --dry-run` is inspection only),
configure test users and policies, then verify actual hosted Auth,
PostgREST, Edge and Storage with synthetic inputs. Feature-branch Actions
test only; the legacy APK remains unchanged until the owner requests a
new build. The AI GPU remains a temporary test dependency; do not put real
sellers on an ephemeral Kaggle tunnel.

## Test-only interactive marketplace simulator

The [simulator companion](simulator/README.md) lets an operator drive synthetic partner events against the same isolated staged database as the real mobile app. See the explicit setup, non-destructive fresh-scenario workflow, and manual test checklist. It remains disabled by default; staging project setup and a subsequent authorized APK are required for physical phone testing.

## Restore and live staging verification

[Operator recovery runbook](ops/RECOVERY.md) covers separate database/Storage backups, aggregate-only metadata verification and the restore acceptance gates. [Read-only hosted smoke](ops/staging_smoke.py) is run only after authorized staging setup using existing synthetic identities; it does not create real catalogue/order records and never prints credentials. Neither script is a hosted deployment or proof of a completed restore.

## Consent withdrawal (staged, not deployed)

[Privacy withdrawal and evidence lifecycle](ops/PRIVACY.md) specifies what the new consent pause does and does not do. Actual data erasure, processor cancellation, retention policy, approved catalogue unlisting and backup handling are separate gates; no real evidence is deleted by the new workflow.

### Native PostgreSQL concurrency evidence (fixture-only, not deployed)

The staged mode/quota proposal was tested using **PostgreSQL 17.12** from the
public Debian package, in a disposable loopback-only cluster. The harness
`supabase/tests/native-upload-quota.test.mjs` requires
`BZS_LOCAL_UPLOAD_PG_TEST=1`, a loopback test port (default 55417), and a server
whose `cluster_name` is explicitly `bzs_upload_fixture_only`. It creates and drops
random fixture databases only. Neither a production DSN nor Supabase URL may
be supplied. Use a fresh local PostgreSQL cluster with no external listener
and a disposable local database role; the harness explicitly checks the
cluster marker before any write. Local environment variable
`BZS_LOCAL_UPLOAD_PG_PASSWORD` is optional for locally configured fixture auth.
From `supabase/tests`, after `npm ci --ignore-scripts`, run
`BZS_LOCAL_UPLOAD_PG_TEST=1 npm run test:upload-native`. Do not opt in on a
shared or real cluster.

Before the new correction, the initial native suite passed 9/10: a
REPEATABLE READ transaction took an old snapshot, demonstrably waited behind
a concurrent withdrawal (independent backends and `pg_blocking_pids`), then
committed a staged manifest even after the withdrawal committed. An advisory
lock serializes lock acquisition, not the reader's MVCC snapshot. This was
an actual reproduced defect in the **proposal fixture** (not evidence of a
live incident; current production behavior and transaction configuration are
not established here).

New `proposals/privacy_snapshot_fence_v1.sql` is a **nondeployable**
fixture-only correction. Known-session privacy checks and withdrawals now
serialize on a versioned seller/session row after the original advisory
lock. A stale RR waiter fails SQLSTATE 40001; a whole-command re-execution
sees the withdrawal and is denied. Unknown-session probes allocate no
version rows; the fixture worker and runtime roles cannot access the table
or helper directly. Existing migrations and Edge handlers are unchanged.

Final native suite **14/14**: independent blocking for READ COMMITTED and
REPEATABLE READ global/per-seller holds; quota loser rollback, winner
rollback and subsequent success; staged and legacy winners under both
isolation levels; exact replay/reconnect, tenant denial; withdrawal races
under both levels; post-withdrawal stale capability refusal; cleanup and
reservation contention; no unknown-session row growth and no direct runtime
access. The harness verifies actual backend PIDs and server lock waits;
not mere concurrently submitted promises. It uses synthesized auth and
Storage metadata/proof, not provider operations or device uploads. No crash
recovery benchmark, real provider closure proof, signed capability issuance,
AI dispatch, real seller data, staging change, production policy or APK.

Before a release, independently review version-row lifecycle and write
amplification (all successful known-session consent checks become writes),
cross-session lock order/deadlock retries, tenant lifecycle/deactivation,
full runtime read/answer/approve/dispatch transport mode enforcement, exact
provider byte and closure proof, mobile interruption, and actual staging
transaction isolation/connection pooling. Retry only complete commands with
exact idempotency keys, never isolate-retry a stale SQL statement or issue an
external side effect before a transaction commits.

Primary references:
- PostgreSQL 17 transaction isolation:
  https://www.postgresql.org/docs/17/transaction-iso.html
- PostgreSQL 17 serialization failure handling:
  https://www.postgresql.org/docs/17/mvcc-serialization-failure-handling.html
- PostgreSQL 17 backend lock evidence:
  https://www.postgresql.org/docs/17/functions-info.html
