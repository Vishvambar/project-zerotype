# BaazarSetu marketplace test lab

**Purpose:** operate simulated buyers, partner/logistics events and settlement reports while the seller uses the real native BaazarSetu workflow. This is a staging-only tool, not an independent fake marketplace and not an actual ONDC connection.

## Setup when you have an isolated Supabase staging project

1. Apply the existing additive migrations including `202612310013_simulator_guard.sql` to an **empty dedicated test project**, never production. Deploy the existing merchant Edge API using the steps in [the Supabase README](../README.md). No real users or credentials are part of this repository.
2. Create three synthetic email/password Auth test users: seller clay, seller textile, and partner operator. Copy only their Auth UUIDs to a local copy of [seed-staging.sql](seed-staging.sql). Read the file, replace three placeholder UUIDs and explicitly confirm the isolated project. Run once in that project's SQL editor. It refuses occupied commerce databases. Migration alone never enables simulation.
3. On your laptop from the cloned repo:
   ```bash
   python3 -m http.server 8767 --bind 127.0.0.1 --directory supabase/simulator
   ```
   Open **http://127.0.0.1:8767/**. Supply the dedicated staging project URL, publishable/anon key and synthetic **partner** login. The panel uses Auth and the narrow simulator RPC; no private backend/service-role keys. Password is cleared and access token only lives in memory.
4. On your Android phone, install the separately authorized `supabase-merchant` build for the same project, and sign in with the synthetic **seller** credentials. The current older pilot APK does not include this new mode. A staging APK must be built explicitly after project setup. The optional staging build mode is separate from pilot: configure repository variables `BAAZARSETU_STAGING_URL` and `BAAZARSETU_STAGING_PUBLISHABLE_KEY` with the public staging origin and publishable key, not a service secret; select `supabase-staging` in the explicit preview build workflow or use its staging opt-in only with owner approval. Resulting app package `com.projectzerotype.app.staging` and artifact `BazaarSetu-Supabase-Staging` coexist with the pilot APK. Do not share authentication credentials in chat or Git.
5. Before building a test APK, run `python3 supabase/ops/staging_smoke.py` from the repository root. The read-only tool asks for the fixture credentials locally, verifies distinct seller identities, scoped orders/catalogue and the simulator partner, then signs out. It does not create orders or print tokens. A failure blocks physical staging testing until the specific gate is fixed.
6. For AI listing tests, run Kaggle AI with the private delegated verifier and required secure configuration; set the fixed staging AI origin server-side. No seller or partner credentials go to Kaggle.

Why not host the panel directly from an Edge Function? [Supabase's official limits](https://supabase.com/docs/guides/functions/limits) state that GET HTML on the default shared domain is rewritten to plain text. This static companion runs locally with no new hosting account, additional domain or paid service. The phone still talks to the actual hosted staging backend.

## Guided workflow

Choose Orders, Catalogue, Returns & cancellations, or Statements & support. Normal actions generate the correct request automatically; read the next-step message and refresh after acting on the phone. **Advanced tests & diagnostics** exposes the original scenario controls, exact request/replay, delay/loss and diagnostics for deliberate fault testing. See the [research and evaluation rationale](UX_REDESIGN.md).

## Manual workflow checklist

| Step | Test-lab action | Expected result in seller app |
|---|---|---|
| 1. Catalogue | Select fixture seller; refresh. Two pre-seeded test catalogues are clearly marked TEST (commerce-only, not a real AI approval). | Exactly the corresponding seller's own stock and price. |
| 2. Listing | Create real test listing via phone and approve price; request publication. Open Catalogue, select the pending listing, Accept listing, then Make listing visible. | Pending, accepted, then visible; never confuse network acceptance with visibility. |
| 3. New order | In Orders, choose a visible product, review quantity and total, then **Create test order**. | New RESERVED order; available stock drops, stock cannot oversell. |
| 4. Seller actions | Accept and pack in app; refresh simulator; select order. | ACCEPTED/PACKED revision changes, not automatically done by simulator. |
| 5. Delivery | Click Confirm pickup, then Mark delivered; the panel uses current revisions. | HANDED_OVER then DELIVERED; reservation and stock conserved. |
| 6. Partial cancel | On a fresh eligible order, request item cancel for one unit. Confirm or reject case separately. | Pending request, then exact cancellation quantity; non-cancelled units remain. |
| 7. Return | On delivered order request return, mark received. Inspect in app (sellable 0 for damage, 1 for resale). Complete only after inspection. | Damaged unit not restocked, sellable units restored, current order/report state consistent. |
| 8. Statements | Choose Statements & support, select the order and send a matching or deliberately mismatched statement. Inspect generated lines in Advanced if needed. | Partner-reported match/mismatch, not proof of bank payout. Correct with next statement revision. |
| 9. Support | Open ticket in app; select and acknowledge, propose resolution; seller accepts in app. | Real staged case progression; only seller closes. |
| 10. Failures | Toggle lost acknowledgment or delay; replay exact command. Race two buyers for remaining stock. Modify revision, amount, quantity after preparing to test denial. | No duplicate order/stock decrement; exactly one competing reservation succeeds; stale or invalid commands rejected. No real network is involved. |
| 11. Isolation | Switch to other synthetic seller and refresh; sign into the separate seller account on phone. | Correct independent catalogue, orders and cases. Operator cannot inject an unmarked seller. |
| 12. AI unavailable | Separately pause the staging Kaggle demo (only when personally running it), retry listing in phone; restart/reconnect. | Existing approved products remain accessible; AI calls fail/retry explicitly. The panel does not spoof AI output or switch production routing. |

The panel's **Start fresh scenario ID** clears the command/replay controls, generates a new idempotency key and retains prior records. For a new stock run, adjust the synthetic stock via the seller app, respecting reserved units. No destructive reset button: the audit trail must survive and no real data can be erased. For completely fresh fixture data initialize a separate disposable staging database only with explicit authorization. The browser panel displays the first 100 records per collection and checks `operations` for total pending events and reservation mismatches. It does not silently advance seller decisions.

## Implementation and evidence

- Database opt-in defaults disabled. Distinct prefix-constrained fixture enrollment binds authenticated partner to test sellers. It denies ordinary partner/seller users, anonymous users, nonfixture vendor IDs, mixed real/fixture assignments, unknown actions, direct enrollment changes, and non-synthetic mutation identifiers.
- Each allowed operation delegates to the exact existing commerce RPC within the same transaction, retaining actor, revision, stock, money, idempotency and audit validation. No full CRUD, impersonation, privileged browser key, real payments, outbound SNP/BAP calls or unscoped reset.
- The browser UI uses the staging project Auth then verifies `bzs_simulator_scope`; no localStorage, passwords in logs, account signup or production URL.
- Local SQL and service tests exercise real persisted staged catalogue/order state through the simulator, including deny, exact replay, insufficient stock, premature delivery, partial cancel, damaged return, owner isolation, disabled gate.
- Delay is a deliberate 0–30 second client-side delay; acknowledgment-loss sim hides a completed response, then resends the exact body/key. Latency shown is measured HTTP round trip; not benchmarked GPU inference.
- Mocked browser transport and actual SQL semantics are separate checks. They do not establish hosted project, physical device, genuine GPU, external partner or production certification results.
