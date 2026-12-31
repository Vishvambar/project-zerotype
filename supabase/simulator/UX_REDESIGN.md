# Scenario-led simulator redesign (31 December 2026)

## Problem and audience

The owner successfully signed into the staging browser panel and reserved a synthetic item, but reported that the workflow is complex. This is a test operator companion (a buyer/logistics/marketplace role), not an artisan-facing production interface. Test operators should not need to know RPC names, idempotency keys, revision numbers, paise conversion, or JSON to verify a routine workflow. Engineers still need those controls to exercise deliberate failure conditions.

## Evidence and interpretation

| Research / guidance | Finding relevant here | Applied intervention | Limit |
|---|---|---|---|
| [Seckler et al., CHI 2014, Designing Usable Web Forms](https://research.google/pubs/designing-usable-web-forms-empirical-evaluation-of-web-form-improvement-guidelines/) | Controlled eye-tracking experiment with 65 participants; the bundle of 20 form improvements reduced completion time and submission attempts and increased satisfaction. | Default one unit, show only visible products with stock, display rupee totals, validate quantities, and generate technical fields internally. | Combined effect, not an estimate of how much any individual change improves our panel. |
| [Rosson & Carroll, Scenario-Based Design (2002)](https://acs.ist.psu.edu/ist521/papers/rossonC02.pdf) | Describe actual activities and use episodes to inform requirements, design and evaluation. | Organize around order, publication, return/cancellation, statement/support; present the next permitted step from real seller-side status, not a command dictionary. | Design framework, not experimental proof that this layout outperforms ours. |
| [Nielsen, Progressive Disclosure (2006)](https://www.nngroup.com/articles/progressive-disclosure/) | Keep frequent controls visible and defer specialist controls; avoid excessive levels and multi-page sequences for interdependent tasks. | One visible scenario at a time, order creation/progress together, single advanced disclosure for JSON/revision, loss, delay and stock racing. | Expert guidance; validate classification and navigation in observed use. |
| [Medhi et al., ACM TOCHI 2011, Designing Mobile Interfaces for Novice and Low-Literacy Users](https://www.microsoft.com/en-us/research/publication/designing-mobile-interfaces-for-novice-and-low-literacy-users/) | Ethnographic study of 90 participants in four countries; separate Indian studies found that graphical mobile banking interfaces improved task completion for their participants. | Plain-language task labels, explicit phone actions, text-labelled progress timeline, visible success/failure; avoid unexplained symbols. | Different audience and device; this does not establish artisan accessibility or dictate a text-free QA interface. |
| [W3C WCAG 2.2](https://www.w3.org/TR/WCAG22/) | Programmatically exposed status messages, labelled controls, focused navigation, sufficient target sizes. | Native controls, labelled inputs, aria-live feedback, current-step semantics, responsive layout and visible focus. | Design checks only; not a full WCAG conformance audit. |

## User journey

1. Sign in once with the synthetic partner (existing HTTPS public-key configuration; no password/token persistence).
2. Orders is the default. Pick the seller, inspect the preselected available product, quantity and total, and click **Create test order**. A server-confirmed reservation appears in the seller app.
3. The order progress panel explains which action to take on which device. The seller personally accepts and packs on Android; the operator refreshes and confirms pickup, then marks delivery. Nothing silently performs a seller decision.
4. In Catalogue, select the pending listing and accept before making it visible; rejection/unlisting are explicit. In Returns & cancellations, choose the order item and eligible quantity; stage-aware prompts require seller inspection before completion. Statements & support handles synthetic reports and ticket responses; seller closes tickets.
5. Advanced tests & diagnostics is one optional disclosure, retaining original controls and raw response. Simulate acknowledgment loss, delay, conflicting buyers or invalid revision there. Guided actions always use a fresh prepared command, no inherited fault injection or edited payload. The exact last request can be replayed after uncertain acknowledgment without duplicating stock effects.

## Before/after interaction analysis

For the normal single-product order at default quantity, after sign-in and seller selection, old workflow required product selection, Prepare, Send: three explicit controls. New flow preselects the first visible in-stock product and requires one explicit Create click; choosing a different product takes two controls. This is a task-path count, not a measured human speed or satisfaction improvement. Old technical ID/key/body and delay/loss controls are collapsed by default. The normal flow is intentionally not a multi-page wizard; order status refreshes in place.

## Engineering and failure review

- No changes to Auth, simulator scope, server RPCs, migrations, seller permissions or hosted staging data. Only test fixture accounts remain eligible, and the server validates revisions and all monetary/stock transitions. Scope changes clear the prior request and selected records. No auto-start or auto-advance, no real payments.
- State-driven UI prevents obvious illegal steps; it is not a security boundary. Missing order details prevent guided advancement; the actual database is re-read after any command; a failed refresh is reported. The server rejects race/stale revisions. Unknown request outcomes use the exact request retry, not automatic new orders.
- Separate support and listing states, seller-only actions, cancellation interlock, return inspection, stock bounds and intentional mismatch are regression-tested. Advanced remains useful for intentionally invalid actions.
- Limits: page is bounded to the first 100 records, real phone interaction/actual new UI use is pending owner testing, and synthetic staging does not establish production/ONDC readiness. No new AI, payment, network or backend dependency.

## Evaluation plan

Run `node --test supabase/tests/simulator-guidance.test.mjs supabase/tests/simulator-client.test.mjs` for state rules and auth/transport. Run Playwright browser regression (`supabase/tests/simulator-browser.cjs`, CI) with fake HTTP responses for click path, stock validation, separate seller action transitions, advanced acknowledgment loss/replay, scope isolation and logout. Full SQL/Edge tests independently exercise server state. Do not conflate mock browser passes with physical-device or hosted mutation evidence.

After installing the staging APK, use the existing reserved test fixture order rather than creating another just to repeat setup. Observe the panel on a second screen, measure time, wrong turns and requests for assistance from sign-in to successful delivery, and rate ease on a 1–7 scale. Ask the operator to test a return and a deliberate failure separately. Record real observations before declaring the redesign validated. Do not collect real seller credentials or personal data.
