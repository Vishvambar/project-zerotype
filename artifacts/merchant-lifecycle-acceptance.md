# Merchant lifecycle: CPU acceptance test

31 December 2026. One connected fixture scenario, rather than independent mocked
screens. An authorized private AI checkout at commit
`7a775e1d55993b7aca812445e018f6607d7be93b` is required. This does not expose its
source, weights, or images in this repository. The public host and delegated AI
worker run in-process via HTTP transports; the photo is processed by the CPU
studio path, visual/model observations injected by the existing delegation test
fixture. Partner outcomes are signed synthetic principals, not a live SNP,
customer, bank or delivery provider.

From `beckn_backend`, with the matching CPU-capable private AI environment:

```sh
CUDA_VISIBLE_DEVICES='' HF_HUB_OFFLINE=1 TRANSFORMERS_OFFLINE=1 \
BAAZARSETU_AI_CHECKOUT=/authorized/private-ai-checkout \
python scripts/check_private_ai_bridge.py
```

Verified result: one acceptance test passed (2.865 s in the cloud test runtime,
not representative of model, network or production latency).

| Check | Observed fixture result |
|---|---|
| Authenticated original intake | Seller A only; other seller cannot read session or preview; notice audit exists |
| Review and prepare | Explicit ₹100.50, 3 units; prepared image exact SHA-256 and bytes verified |
| Publication | Unpublished partner access denied; accepted does not mean visible; early reserve rejected |
| Reservation | 3 units reserved, replay does not double reserve; unassigned partner and other seller denied |
| Item cancellation | Request locks stock; premature handoff rejected; partner confirmation releases 1, leaving 2 reserved |
| Fulfillment | 2 handed over and delivered; on hand 1 / reserved 0 |
| Partial return | One received and inspected; no stock addition before partner completion; final on hand 2 / reserved 0 |
| Statements | Immutable gross 30150 paise; partner lines sum 9550; first reported payout 9000 (difference -550); corrected statement 9550 |
| Support | Local complaint linked to order, partner proposes, seller alone closes |
| Recovery | Reservation mismatch count 0; quiesced synthetic three-ledger backup and isolated restore retain exact final product/order and closed support case |

All amounts and actions here are fixtures, not transactions; do not claim paid
orders, ONDC connectivity, GPU model correctness, compliant data erasure or
field usability. The next release must repeat this workflow with real
identity/sandbox partner contract, signed Android build on seller devices,
separately approved privacy-retention workflow and actual GPU model validation.
