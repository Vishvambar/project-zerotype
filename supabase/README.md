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
  projection is not implemented yet; reserved-only read fails closed on other
  lifecycle states.

Prepared image bytes remain in the staging schema to preserve the present
receipt contract; moving them to private Supabase Storage is a separate
migration with immutable object references, content SHA-256, access checks and
retry/cleanup logic. Never upload real images to this stage.

## Test and release gates

Run from `supabase/tests`: `npm ci --ignore-scripts`, then `npm test`.
PGlite runs actual PostgreSQL SQL in-process, with simulated Auth UUIDs and
two seller/partner enrollments; it does not certify hosted Auth, PostgREST,
Edge Functions or independent connections. The native CI test uses a
disposable PostgreSQL service and verifies concurrent reservation/replay.
No actual Supabase keys or project needed.

| Remaining milestone | Binary acceptance condition |
| --- | --- |
| Order lifecycle | Seller accept/pack, partner handoff/delivery, full and item cancellations/returns; exact stock and immutable original prices under retry/concurrency |
| Partner outbox and reporting | Monotonic sequence/cursor, seller/partner permissions, visibility acceptance vs visible distinction, reconciliation and exact itemized settlements |
| Support and audit | Same seller-only closure and assigned-partner response semantics; durable admission and consent; retention/withdrawal design |
| AI bridge | Edge Functions with verified auth and server-only Ed25519 delegation; exact receipts/media; pinned operator-configured AI endpoint; no user URL or raw evidence leakage |
| Storage | Private buckets, exact prepared image hash, ownership and explicit consent, versioned object references, recovery and deletion semantics |
| Mobile integration | Supabase Auth session and existing API routes through Edge Functions, real user token validation, existing English/Hindi/Marathi UX retained, no service secret in APK |
| Hosted validation | Scoped staging Supabase project; Auth/PostgREST/Storage/Edge behavior and key rotation, cross-tenant attacks, replay, restore, native device and GPU checks |
| Production | Actual SNP sandbox and commercial approval, legal/privacy and operations, actual seller pilot, stable GPU hosting (Kaggle is testing only) |

Do not run the hosted migration until owner-provided staging project access
is available and staging schema/cutover reviewed. The old APK and FastAPI
runtime remain unchanged and runnable. Never deploy from feature branch
automatically; CI is testing only. Do not replace old production data or
delete existing objects. A future import must preserve original receipt
hashes, command fingerprints/responses, ordered outbox and all audit evidence,
with before/after row counts/hashes and rollback plan.

Reference: [Auth](https://supabase.com/docs/guides/auth),
[Row Level Security](https://supabase.com/docs/guides/database/postgres/row-level-security),
[Edge Function limits](https://supabase.com/docs/guides/functions/limits).
