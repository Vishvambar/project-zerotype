# Commerce foundation — artisan production engineering
31 December 2026 | CPU-tested application domain, not ONDC certification

## Why this milestone exists
The previous verified feature branch fixed a false phone-save state after AI
approval. That receipt still means only a private AI listing is approved; it
does not make an item discoverable on ONDC. The old BPP contract has default
seller/location/material/stock fields, an in-memory global catalogue, and
order endpoints that return ACK without order state. It is not an acceptable
production seller lifecycle. This milestone adds a separately wired durable
commerce domain and explicit partner boundary; it does not silently expose
the existing unauthenticated legacy routes.

## Architecture and contract
- `beckn_backend/app/commerce.py`: authoritative tenant-scoped SQLite
  transactions, versioned schema, persisted seller-to-partner binding,
  products, prepared assets, orders and order lines, idempotent commands,
  durable outbound work, append-only statement reports.
- `beckn_backend/app/routes/commerce_routes.py`: actual typed FastAPI router
  for seller and partner clients, created by a host with non-optional trusted
  seller/partner identity dependencies, approved receipt lookup, and private
  prepared-image resolver. Not mounted in legacy main.py. No default token,
  arbitrary seller header, network client or production endpoint is added.
- `tests/test_commerce.py`: hermetic HTTP / database contract tests using
  synthetic identities, actual small PNG bytes, no GPU/model/network/payout.

All write commands require an idempotency key. The transaction stores the
canonical request fingerprint, response and durable effects together; same
key / same payload replays the exact result, different payload conflicts.
Seller inputs are owner-scoped and expected revisions prevent stale edits.
A retry response is historical; the client should refresh current state.
Partner reassignment requires migration, never an implicit scope change.

### Seller
| Route (prefix /api/v2/commerce) | Behavior |
| --- | --- |
| GET /catalogue | Read own catalogue and on-hand/reserved/available stock |
| POST /catalogue/import | Reference authoritative AI receipt by session ID and exact revision; no client-provided receipt body |
| POST /catalogue/{id}/prepare-media | Stage exact reviewed studio image from private resolver, validate/decode bytes, reject text/private metadata, hash and bind to receipt |
| POST /catalogue/{id}/visibility | Queue publication or withdrawal request only |
| POST /catalogue/{id}/stock | Revision-checked physical count, not below reservations |
| GET /orders | Own order state and immutable merchandise totals |
| POST /orders/{id}/action | Accept, pack, or request cancellation |
| GET /earnings | Latest partner-reported statements (not actual bank payouts) |
| GET /orders/{id}/statements | Append-only report history |

### Assigned partner
| Route (prefix /api/v2/commerce/partners/{seller_id}) | Behavior |
| --- | --- |
| GET /events | Durable pending outbox (only assigned seller) |
| GET /assets/{asset_id} | Actual verified prepared image bytes only after explicit publication intent; private no-store response |
| POST /events/{event}/ack | Transport acknowledgement, not publication or payout |
| POST /catalogue/{id}/visibility-result | Explicit ACCEPTED vs VISIBLE vs REJECTED; UNLISTED confirmation; binds to original event and external ID |
| POST /orders/reserve | Atomically reserve all quoted lines, reject stale price, unavailable item, duplicate order or oversell |
| POST /orders/{id}/event | Verified handoff, delivery, cancel / reject cancellation, full-order return outcome |
| POST /orders/{id}/statement | Append itemized INR paise statement; explicit payout amount+reference or unknown; compare reported arithmetic |

### State invariants
- LOCAL_APPROVED → SUBMISSION_PENDING → SUBMISSION_ACCEPTED → VISIBLE;
  acceptance alone is not visibility. Missing exact prepared image blocks
  publication. Image resolver must authorize exact approved studio ref, not
  arbitrary URL or raw photo. Unlisting does not erase existing orders.
- RESERVED → ACCEPTED → PACKED → HANDED_OVER → DELIVERED. All lines reserve
  atomically; handoff reduces both physical and reserved stock once.
  Pre-handoff cancellation releases reservations only after partner event.
  A full return increases stock only if explicitly inspected as sellable.
- Partner-reported earnings are versioned and show absent payout evidence as
  unknown, a matching report as matching arithmetic, not actual bank proof;
  later order revisions mark older statements as needing review.
- Seller actions and partner events are different authority boundaries.
  Shipment/marketplace/payout status is never inferred from network transport
  success or AI prose.

## Verification
Test toolchain: Python 3.12.16, FastAPI 0.141.1, Pydantic 2.13.4,
httpx 0.29.0, pydantic-settings 2.16.4, Pillow 13.0.0, PyNaCl 1.6.2.
Installed the existing BPP requirements plus Pillow in an isolated venv.
`cd beckn_backend; PYTHONPATH=. python -m unittest discover -s tests -v`
passed 21/21 (15 new commerce + 6 legacy BPP). Ruff formatter/lint passed
the new modules and tests. The test suite includes an eight-way concurrent
reservation race (one reservation succeeds, seven are rejected), multi-line
rollback, replay and stale revisions, role/tenant isolation, exact paise,
actual image bytes and privacy gate, publication acceptance vs visibility,
order cancellation and return stock semantics, persistence across restart,
and report reconciliation with no fake payout. Fixture credentials are not
production authentication tokens. No APK or live requests were made.

## Production release blockers and next work
1. Wire a verified seller/partner auth and receipt+prepared-media resolver;
   existing private AI server must bind seller identity to approved receipt.
   Seller enrollment/partner assignment is presently trusted configuration.
   Do not mount new API alongside insecure legacy endpoints without review.
2. Real network partner contract, onboarding, authenticated callbacks and
   egress, retries/backoff / delivery workers, official domain schemas,
   certification and partner sandbox. The current outbox is durable but no
   real dispatcher exists; resume/retry uses event IDs and exact revisions.
3. SQLite is a single-service durable CPU implementation, not a multi-replica
   production database. PostgreSQL transaction isolation, private object
   storage, migration/backups, observability and explicit retention policies
   remain. Image BLOBs are bounded; metadata is rejected, not stripped.
4. Approved re-edit/version replacement, listing synchronization from
   authoritative partner, pagination/large-scale budgets, real order quote
   expiry, partial cancellation/returns, multi-fulfillment tracking and
   issue/grievance/operator handoff remain separate milestones. Current
   cancellations/returns are whole-order only. Seller decline is a request
   pending partner decision, never an invented marketplace cancellation.
5. Earnings UI must show exact statement report and missing data; bank/RSF
   independent reconciliation, fees/tax obligations and payout action remain
   external gates. No payment initiation code exists.
6. Next implement Flutter seller client and connected catalogue/orders/earnings
   with explicit disconnected/loading/retry states, idempotency and revision
   handling. Test with injected synthetic HTTP service before real partner;
   retain original verified listing and media evidence.

Related official contract sources: https://github.com/ONDC-Official/ONDC-RET-Specifications/blob/master/README.md
and https://ondc.org/pages/resources-guidance.html . The partner's current
applicable domain/contract version and responsibilities must be verified
before translating these internal states into network callbacks.

## Connected seller workspace (next verified milestone)

`lib/services/commerce_api.dart` implements the typed route client with bounded
responses, no redirects, HTTPS outside development loopback, verified seller
scope on both refreshed credential and returned record, exact integer-paise
display and stable idempotency keys based on the exact action and revision.
A local profile must match the injected authenticated commerce identity. Only
that seller's approved AI receipt reference can be imported; no phone-supplied
receipt or owner fields are sent.

`lib/views/commerce/commerce_panel.dart` exposes catalogue preparation, explicit
publication/removal requests, inventory count, seller order actions and
partner-reported earnings. It distinguishes accepted vs visible, cancellation
request vs partner confirmation, and reported payout vs independent bank proof.
`BazaarSetuApp(commerce: ...)` and QuickListingHome accept a separately
authenticated CommerceApi instance. The normal app remains disconnected until
the identity and approved receipt/media bridge is actually configured; a private
AI key is not a commerce login. No credentials or actual partner endpoint are
embedded. Use the authenticated host to manage sign-in/session lifetime.

Verification: 11 new focused Flutter tests passed (6 client, 5 widget);
128/128 full Flutter tests passed with analyzer clean on Flutter 3.50.4.
Tests include token scope mismatch/no request, mixed response owner rejection,
stable idempotency, explicit publish confirmation, approved receipt owner,
local-profile switch isolation, order actions and unknown payout. Initial widget
stream timing regression was reproduced and fixed using a bounded stream fold.
SDK CI mode is explicit to avoid the SDK's automatic cloud bot-detection
network probe. Tests use injected fixtures, not a live seller or GPU.

Next blocker verified in Vishvambar/bazarsetu-ai at d14cd345:
`api/listing_sessions.py:_authenticated` deliberately resolves all sessions to
default_artisan via the shared pilot API key; it does not authorize individual
sellers. The private AI branch is authorized for a distinct server-to-server
delegation, exact receipt/derived-image retrieval and owner-bound access
sprint. Preserve explicit single-seller mode; do not pass a spoofable seller ID
from the phone, reuse pilot keys for seller auth, or expose private media.


## Verified isolated gateway (31 Dec)
[Operator and integration contract](../beckn_backend/listing_gateway.md).
The authenticated merchant host now exists separately from legacy main.py.
The real cross-repository CPU check executes authenticated intake, review,
approval, exact receipt import and prepared WebP staging, including a second
tenant denied access. Provider login, real sellers, production deployment
and partner adapter remain gates; no live marketplace status is implied.


## Authenticated mobile binding
An injected MerchantSession verifies /api/v2/commerce/me using the host's
trusted URL and provider access token, then supplies both ListingSessionApi
and CommerceApi. Every changed token is re-verified before upload or commerce
requests; a token resolving to a different seller closes the session. Local
draft namespaces derive from both verified seller and origin, separate from
the editable pilot profile. Logout replaces the entire authenticated navigator
and hides drafts and test-endpoint controls. No provider is provisioned and
main.dart still starts the local/pilot app. Namespace isolation is not
device encryption; real shared-device authentication, secure storage, recovery
and seller consent remain release gates.

## Versioned intake acknowledgment
The merchant-only workflow shows a localized affirmative upload notice before
transmitting original photos/story/optional voice. Decline retains the local
draft and makes no network request. A new upload requires the matching
`artisan-intake-v1` field. The gateway persists a minimal tenant-bound,
versioned authorization-attempt record before forwarding; an unavailable
audit store stops the upload. The ledger has no story, audio, image, phone,
token or IP data. A recorded attempt is not proof that processing succeeded
or legally sufficient consent. Withdrawal/cancellation, data erasure,
operator privacy contact, processor agreements and retention implementation
remain separate launch requirements. No real media or credentials are collected
by these tests.

## Partner reconciliation and bounded event delivery
`GET /api/v2/commerce/operations` and
`GET /api/v2/commerce/partners/{seller_id}/operations` expose a read-only local
snapshot of reserved quantity mismatches, long-pending open orders (24-hour
default diagnostic, not a partner SLA), pending cancellations, aged outbox
events, and unresolved events for cancelled orders. The seller Orders tab
offers a one-tap check and explains that reservations must not be released
until confirmation. It never silently modifies stock, order or event state.
The assigned partner can page pending work with
`GET /partners/{seller_id}/events/page?limit=100&after=<event-id>` relative to the
commerce prefix; the cursor is tenant-bound and still works after its anchor
event is acknowledged. Poll a new round from the first page and use event IDs,
entity revisions and outcome reconciliation; an acknowledgment alone is not
external success. The older pending-list endpoint returns the first bounded
page. A real partner must define retry/cancellation semantics, reconciliation
queries and version-specific ONDC mapping before automatic delivery/release.

## One-action catalogue preparation
An approved seller can prepare the catalogue record and the exact reviewed
photo with one action in Products. The mobile API imports the authoritative
receipt, reads the current product by its owner-bound ID (not the historical
idempotent response), and stages only if the verified source session/revision
matches and media is not already staged. A failed/lost completion response is
recoverable: the imported record remains, and retry checks current state
before sending another stage command. Marketplace publication is still a
separate explicit seller confirmation and partner-authoritative outcome.

## Item-level returns (schema v2)
The merchant API supports partial and full returns through a separate item
case ledger, never by overwriting ordered quantities. An assigned partner
requests the exact delivered line counts; pending and completed cases together
cannot exceed purchased units. The partner confirms physical receipt, the
seller records sellable quantities for every case line, and only a confirmed
completion restores those inspected quantities exactly once. A rejection
before receipt releases the return allocation; a disputed received item
remains an unresolved case, not silently released or resold. Damaged units
do not return to stock. Original order amounts remain intact. Partner
statements become stale when the order revision changes, rather than the
system inventing a buyer refund or settlement.

Seller routes: GET /orders/{id}/returns and POST /orders/{id}/returns/{case}/inspect.
Partner routes: GET/POST /partners/{seller}/orders/{id}/returns and
POST /partners/{seller}/orders/{id}/returns/{case}/event. The isolated HTTP
route rejects legacy aggregate return events; older internal tests remain
for backward behavior and must not be used as a production wire mapping.

Version 1 commerce DBs migrate atomically to version 2 with new case/line
tables; tests preserve existing product, order and stock data, reject unknown
schema versions, and roll back a multi-line completion if any stock update
fails. Before any real deployment: stop older writers, back up and validate a
copy first, resolve any open legacy full-order returns with the actual partner,
verify exact category eligibility, returns windows, reverse logistics and
contracted refund/statement responsibilities. This is not ONDC certification.

## Local seller support (not IGM network submission)
The isolated merchant gateway exposes seller and assigned-partner support
endpoints. A seller may create an order-linked, product-linked or general
technical ticket. Linked records must actually belong to the seller.
The partner can acknowledge, request information, respond, propose a
resolution or attach a partner-reported network reference to a linked case;
only the seller can accept a proposed resolution to close a ticket.
Rejection and escalation-request actions preserve the history. Idempotent
commands and revision checks protect repeat/out-of-order messages. No
financial, inventory, order or network effects occur. The support ledger is
separate from commerce state, and must have private storage, retention and
operator access controls before deployment. First bounded case list is a
pilot limit; full pagination and seller-facing support UI remain next work.

This local system is deliberately separate from the actual ONDC IGM protocol;
network-linked cases require the selected SNP's documented contract and a
real reference. Non-order technical problems cannot be represented as a
network grievance. Actual applicable response deadlines, complaint contacts,
resolution officers, escalation and dispute rules must be confirmed with the
partner. See the official ONDC IGM guidance and policy chapter 6; never infer
a seller-wide SLA from consumer-facing examples.

The authenticated mobile workspace now exposes these local tickets from a
dedicated Support Tickets entry and contextual catalogue/order actions,
without restoring the previous generic Help flow. The seller selects a
localized topic, optionally adds short details, and opens a local ticket.
Case history attributes actions to seller or assigned partner. The seller
may respond, reject a proposed resolution, or request further review; only
a separately confirmed acceptance closes the case. Display any network
reference explicitly as partner-reported. No real IGM submission, state
change to payment or order, attachment capture, or claim of legal redress
is made. Pilot list is bounded; older cases and actual operator support
workflow need pagination and verified responsibility before deployment.

## Item-level pre-handoff cancellations (schema v3)
Seller or assigned partner may record a quantity-specific request against
the current reserved/accepted/packed order revision. Pending requests consume
only cancellation allocation, not stock; they block conflicting handoff and
whole-order cancellation until reconciled. Only a confirmed partner case releases
the exact requested reserved quantities once. Rejection leaves stock reserved
and frees request allocation. Original order quantities and gross merchandise
amount remain immutable; the seller sees active/cancelled quantities and a
separate remaining merchandise subtotal, never an inferred refund. Confirming
all quantities marks the order cancelled. Handoff consumes only uncancelled
units; return eligibility uses delivered active quantities. Reconciliation
subtracts confirmed item cancellations from the open reservation invariant.

Schema v1/v2 atomically migrate to v3 with cancellation case/line tables.
No actual deployment or migration is performed; operator backup, stopped old
writers and checked partner semantics remain gates. Seller UI requests exact
quantities and reason, tracks partner outcome and never releases stock by
itself. Partner can read cases and confirm/reject after authenticating.
Real network cancellation reason codes, quote trail, timing, return-to-origin
and refund responsibilities must be mapped by the selected SNP. This does not
claim ONDC certification or any payout.

### Support request intent and retry
A support request is an individual intent, not a hash of its description. A fresh
UUID v4 identifies each confirmed new client request; retrying an uncertain
response reuses its original UUID and exact payload. A definitive input/ownership
rejection clears the pending request, while a network failure retains the retry
action on the current screen (including if refreshing the queue fails). A later
identical problem can therefore create a new ticket, even after an older one is
closed. The server continues rejecting same-key/different-payload commands.
Pending retry UI is session-memory only: after app termination the seller must
inspect the existing queue before opening a new request. No raw support content
is written to mobile preferences by this change.

### Explicit seller repricing
An approved listing's original receipt, source revision and prepared image remain
unchanged. The seller may set a new price (integer paise, explicit boolean
confirmation, revision-checked) only while local/rejected/confirmed-unlisted and
with zero reserved units. Visible or pending inventory cannot be repriced in
place. Re-publication is a separate request, with the same previously assigned
external product reference; a different reference is rejected until an actual
partner migration contract exists. Historical order lines and quoted totals are
never updated; an old quote after re-publication is rejected. The UI shows a
seller-confirmed price revision distinct from original AI approval, and exact
rupees-to-paise parsing rejects rounding, negative and nonnumeric input.

### Seller statement explanation
The connected seller sees signed integer-paise line items (gross merchandise,
fees, tax, logistics, refunds, reversals, adjustments and credits), references,
latest and historical report revisions, and an order-linked support action.
The mobile client verifies owner/order, unique references, sequential history,
sum, reported payout difference, status and whether the order changed. Malformed
or inconsistent responses are not rendered as earnings. "Sum of reported lines"
does not imply the partner's calculation is independently correct or the bank
has paid. The actual commercial deductions and settlement contract remain a
live-partner validation gate.

### Partner operational reads
Assigned, authenticated partner principals can browse bounded current catalogue
and order pages, inspect an order revision and immutable statement reports.
Only publication-pending/accepted/visible/unlist-pending product records are
available to a partner; an unpublished or confirmed-unlisted product does not
leak the seller's private revised details. Projection omits receipt hashes,
private session IDs, raw images and voice, and seller original-approval internals.
Prepared assets still use the separate authorized asset route. Lexical ID
pagination is for current operational browsing, never an event-delivery cursor;
the acknowledged outbox event page is separate. No actual ONDC endpoint is
called and no external data exchange has been asserted.

## 2 Jan 2027 — mixed multi-quantity return CPU regression

**Scope:** synthetic local PGlite database on exact integration `cbc093f147b0f9f7627a8bc66052bcab1245c5d7`, deployed application/database untouched.

Source review: migration 005 (quantity limits, complete inspection per line, stock credit only on partner completion); migration 004 (returned/restocked/pending projections); migration 007 (immutable partner-reported financial statements). Existing tests already exercised single-unit damaged and inspected returns, rejected requests, partial cancellation and updated statements. The additional regression combines multiple units, two products, two overlapping open cases and mixed conditions. It passes unchanged business logic; no runtime code or threshold changes.

| Checkpoint | Pots on hand/reserved | Bowls on hand/reserved | Returned/restocked/pending |
|---|---:|---:|---:|
| Reserved 4 pots + 2 bowls | 5/4 | 4/2 | No cases |
| Delivered | 1/0 | 2/0 | No cases |
| Two pending cases: (2 pots+1 bowl), (2 pots) | 1/0 | 2/0 | 0/0/5 |
| Inspected first case: 1 sellable pot, 0 sellable bowls | 1/0 | 2/0 | 0/0/5 |
| First case completed (including exact repeat) | 2/0 | 2/0 | 3/1/2 |
| Second completed (1 sellable out of 2 pots) | 3/0 | 2/0 | 5/2/0 |

The extra pot claim is rejected. Missing/out-of-range inspection lines fail atomically, leaving every inspection count unset and case revision unchanged. Original merchandise remains 80,100 paise; no refund is inferred. A synthetic independently reported -12,345 paise refund line creates a new financial report (67,755 paise) with no stock effect, old report preserved and visibly stale. This is a bookkeeping test, not money movement or a recommendation for the real refund amount.

**Reproduce:** from `supabase/tests` after locked CPU test dependencies are installed, `node --test --test-name-pattern='mixed multi-item return|damaged return never|exact append-only statements|whole-order delivery consumes stock once|partial cancellation \\+ delivery \\+ inspected return' catalogue.test.mjs`. Node v24.24.0, PGlite 0.6.4. Target 1/1 (5.903s); selected regression 5/5 (18.833s), zero failures/skips. No hosted database or API used.

**Remaining policy/UX ambiguity:** a partner "received" transition denotes receipt of all quantities in the case; seller inspection records only sellable quantity, not separately physically received vs damaged/missing. Do not conflate "not sellable" with actual damage or partial parcel receipt. Partner policy must clarify split arrivals, loss, damaged goods evidence and refund rights before adding new states. Seller order card presently shows returned units/eligible units; case details display sellable counts and awaiting confirmation, but pending/restocked/not-sellable could be distinguished more plainly on the summary. Any mobile change needs actual Flutter/device verification. No UI changes here.

## 2 Jan 2027 — historical order quantity/price snapshot

**Scope:** exact previous test-only branch `5a9c1dfc13c1cbb9b41278c27c342e60d3f9fac0` (runtime identical to integration `cbc093f`). No production code changed. Existing isolated price, stock and quote validation did not cover the full order/reprice/return/report cycle. New frozen synthetic regression exercises the actual local functions with a seeded PNG from the existing fixture.

- Existing order reserved three pots at 15,025 paise each; original merchandise total 45,075. Increasing on-hand 5→7 keeps three reserved; reducing below reserved is rejected.
- After acceptance, the seller requests unlisting and the partner confirms. Price change is still rejected until reservations are cleared; one cancellation leaves two active, active value 30,050, original quantity/value unchanged.
- Packing and handover work even while unlisted. Handover consumes two units and clears those reservations (5 on hand, 0 reserved). A price change requires explicit seller confirmation; current listing price becomes 17,000 paise, original approved-price evidence remains 15,025.
- Actual republish and partner confirmation permit a new quote at 17,000; old 15,025 quote is rejected. The old order delivers, returns one inspected sellable unit and rests stock afterward at 6 on hand, 1 reserved (new order), 5 available. The original order line remains 3 × 15,025, original gross 45,075, active quantity 2, returned/restocked 1. Current order remains independently reserved at the new price.
- Explicit synthetic cancellation adjustment and refund reports mean 30,050→15,025 paise net. Old statement remains in history with stale order revision; no refund is inferred from inspection, no bank verification or payment execution.

**Reproduce:** in `supabase/tests`, `node --test --test-name-pattern='order snapshot survives|mixed multi-item return|damaged return never|exact append-only statements|whole-order delivery consumes stock once|partial cancellation \\+ delivery \\+ inspected return|stock never falls below reserved' catalogue.test.mjs`. Node v24.24.0/PGlite 0.6.4. Target 1/1, 5.421s; first combined attempt saw six pass before cloud disconnection; one recovery and exact rerun 7/7, 16.915s, zero failures/skips.

**Important remaining product identity contract:** current catalogue RPC supports stock and explicit price changes, not name/description updates. Existing order-line schema stores catalogue ID, quantity and price (migration 001/003), not historical display title, product revision or external item descriptor; seller order cards/return details look up current catalogue names. Do not invent a listing edit route for this sprint. Before allowing future name, variant, photo or description edits, agree partner quote/update contract, store immutable order-time display title, SKU/variant identity and catalogue/version reference as part of accepted quote, and show historical identity in order/packing/return screens. For old orders without evidence, label any current-name fallback as current catalogue label, never manufacture historical data. Test title/variant changes while accepted and later return; keep price, original quantity and adjustments separate. UI/device confirmation and actual partner policy remain required.

## 2 Jan 2027 — future order-line identity snapshot (non-deployable proposal)

**Gap verified at integration cbc093f / prior test branch fa7eb98:** migration 001 order-line table stores catalogue ID, quantity, unit price. Migration 003 takes a quote matching current price and inserts only those fields. The seller order card (`commerce_panel.dart:576`) resolves current product name via `_names` and passes the same current mapping to return/item-cancellation screens. Existing catalogue RPC supports stock and explicit price updates, not name/description/variant edits. Do not claim an actual historical-title regression in the current app or add an edit endpoint. This design is a prerequisite to a future editable catalogue.

**Minimal business contract for partner discussion:** an agreed published offer/content version distinguishes the item description, variant and price from ordinary operational stock/revision updates. When a new accepted quote references that version, persist the immutable order-time title, variant label, stable item/SKU identifier, content version, observed operational revision, original quantity and unit price. The existing product revision advances on stock changes, so it is not automatically a suitable offer/content version. Define version ownership, external product/SKU mapping, stale quote response, partner acknowledgement and legal invoice/evidence requirements first. Keep the existing accepted-order financial totals and actual order/return commands unchanged. Exact prior event repeat should use stored order-time data, not re-read a newer title. A materially different quote cannot silently replace the earlier row. Do not add fulfilment details that were not in the accepted offer.

**Read/display contract:** packing, cancellation, return and statement display joins to the original order-line identity snapshot. A legacy row with no historical snapshot remains unknown; current catalogue title may be displayed explicitly as "Current catalogue label", with no fabricated variant/version. Missing catalogue row uses item ID. Do not backfill current titles as historical facts. Returned quantity/restock and explicit reported financial adjustment remain separate.

**Independent local proof:** `node --test proposals/order-line-identity.test.mjs` from `supabase/tests` (Node v24.24.0, PGlite 0.6.4). Four frozen fixture tests passed 4/4 (10.540s), no skip: old title/variant/version vs new, normal stock revision vs content version; exact order-line repeat preserved, changed/stale quote refused; representative return and statement joins retain old data and explicit adjustment; historical-unknown legacy fallback labelled. These tests create only isolated local `fixture_*` tables; not a production schema, migration, API/RPC, real concurrent/transactional quote handler or network protocol. No default test entry point or runtime was modified. No live data or real payment action.

**Implementation gates, not actions taken:** partner confirms stable offer/content identity; design actual additive migration and transactional reservation integration; prove existing quote/cancellation/return/settlement regressions and concurrent version changes; test real UI title and variant display in Marathi/Hindi/English; enforce historical-unknown fallback; plan rollback and compatibility for older records. Do not start runtime changes until actual listing-edit scope is approved and partner constraints known.
