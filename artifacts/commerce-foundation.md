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
