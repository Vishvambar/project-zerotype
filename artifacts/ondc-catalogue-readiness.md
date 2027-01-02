# BaazarSetu — offline retail catalogue export readiness (2 Jan 2027)

**Status: BLOCKED for actual external listing.** This is a source-backed mapping/readiness audit and a synthetic **item-fragment** diagnostic only. It is not a Seller NP implementation, certification, ONDC API request, actual partner validation or permission to publish. No ONDC provider, subscriber, seller, location, consumer-care identity or external listing ID has been obtained. All sample labels, prices, attributes and placeholder references are invented simply for offline shape testing. No private AI implementation is included.

## Sources and versions verified

- ONDC-Official/developer-docs [All RET Domains](https://github.com/ONDC-Official/developer-docs/blob/49fbb7375ada4d70fce63893e97a99d22f35e26e/protocol-network-extension/api-contracts/retail/All%20RET%20Domains.md), commit `49fbb7375ada4d70fce63893e97a99d22f35e26e`, explicitly points to the official [Retail API contract v1.2.0](https://docs.google.com/document/d/1brvcltG_DagZ3kGr1ZZQk4hG4tze3zvcxmGV4NMTzr8/edit) and [v1.2.5](https://docs.google.com/document/d/1E2OyVXh34YNEVOnS4rO3nPVoqTO3RsG2uh-BqnSrqgY/edit). Read 2 Jan; v1.2.0 complete public document text available with no immutable revision ID, specifically sections Catalog (Home & Kitchen), Catalog (Fashion), Full catalog refresh and June 2024 revision history. v1.2.5 main tab read at revision `AIABs5_7vBIDMnaEXb9rkfOAlkxrXFsQjH5r9ltBuc_x_1qefK7gmLv1ZbvH9Rk7h9derR40WJUMaT24XSOA-A`, version history most recent 25 Nov 2026; the Version compatibility section explains that 1.2.5 adds mutually enabled features on top of 1.2.0. The actual SNP contract and mutually enabled version remain unknown. Base 1.2.0 examples use `core_version`; do not construct a context from this item-only audit.
- Official [Category Taxonomy 1.2](https://docs.google.com/spreadsheets/d/1APAvavF_BNbTA89benAlGtv0GuFvpn2b6XXi4lSdTTw/edit), file modified 29 Dec 2026, read rows 2–3 of Home & Kitchen (RET16, sheet 2063907654), rows 2 and 9 of Fashion (RET12, sheet 1130527843). M/O flags are the published category-level attribute guide; suggestive enums/accepted variant values need partner confirmation. The exact category names are **Home Decor** and **Stoles and Scarves**; do not conflate internal craft groups with them.
- [ONDC-Official/ONDC-RET-Specifications branches](https://github.com/ONDC-Official/ONDC-RET-Specifications/branches): master README head `ef2929167d748f8a858c942a5549626d119e13cc` lists B2B and B2C exports; `draft-b2c-1.2.5` at `7a9c7e6955018ae8f758c22f3f78f7af7d8def4e` is explicitly draft. Neither is proof of domestic B2C release/partner adoption. Use published All RET Domains contract links rather than older retail-hyperlocal grocery/F&B specification.
- Official [log-validation-utility](https://github.com/ONDC-Official/log-validation-utility/tree/4d1336214435d1c3e125a0117832e21166c6843d), master head pinned `4d1336214435d1c3e125a0117832e21166c6843d` (repo updated Nov 2025). Actual schema source blobs: `schema/Retail/RET/on_search.ts` `2ecc36a1489e1de8bf1fa7bf9218c8b228681f0e`; `schema/Retail_1.2.5/RET/on_search.ts` `ff744b452c23fe0214dd17bfbc34bd619012f587`; `utils/enum.ts` `4309fbe034a5ff20c806d868afa11189b959dda5`. The public validator is a test aid, not a normative exhaustive contract. Its semantic cross-message checks, full envelope and current Pramaan workflow were not run.
- Current project exact integration `cbc093f147b0f9f7627a8bc66052bcab1245c5d7`. Refer to public repo source `lib/views/quick_listing/listing_draft.dart`, `listing_taxonomy.dart`, `approved_product_screen.dart`; `supabase/migrations/202612310010_verified_intake_receipt.sql` (approved receipt projection around lines 116–119), `202612310002_catalogue_rpc.sql` (catalogue projection around 26–29), `202612310006_publication_outbox.sql` (partner-facing fields around 18 and 88). Existing local-approved receipt/catalogue is intentionally narrower than ONDC; status is not external publication.

The recommended founder route remains a contracted existing SNP. Partner owns the network envelope, assigned provider/location/fulfilment IDs, correct version, exchange contract and actual service availability. The app should deliver a clear seller-approved catalogue record to that partner, not impersonate an SNP.

## Field / ownership gap matrix

| Target or prerequisite | Current public projection | Required handling before partner export |
| --- | --- | --- |
| Provider, store, fulfilment, assigned item identity | Internal catalogue ID; partner external ID only on confirmed publication | Partner maps stable item/SKU and actual provider/location/fulfilment association; no invented identifiers or fake acceptance. |
| Domain and category | Reviewed domain_code plus internal category string | Confirm exact taxonomy row and version, map group/type explicitly (e.g. pottery decorative vase to Home Decor only if appropriate). No generic internal labels copied as category_id. |
| Item name, short/long description | Product name and one English description | Preserve seller words/claims; review separate concise short and detailed long description if partner requires. No duplicate/fabricated facts. |
| Image/symbol | One prepared asset and evidence reference | Partner-approved deliverable image(s), matching seller-reviewed product; don't expose private original/media URLs or guess public accessibility. |
| Price currency/value | Explicitly confirmed integer paise | Serialize INR decimal string losslessly (e.g. 39950→399.50). Confirm partner pricing basis and valid maximum_value/MRP separately; never fabricate list-price discounts or taxes. |
| Unitized measure | Stock units, optional dimensions | Confirm sale unit/package quantity vs product size; a stock count or gram weight is not sale unitized value. |
| Availability/maximum per sale | available = on_hand − reserved | Pinned 1.2 item schema expects available.count string 99/0 (availability signal, not literal stock count). Keep actual stock separately and confirm partner stock synchronization/version behavior; separately obtain max order quantity, do not silently choose 99. |
| Time state/record update | Local status and operational revision | Capture true availability/update event timestamp and map enable/disable only when partner semantics defined; no fabricated on_search time. |
| RET16 Home Decor attributes | Optional material list + primary_color string | Taxonomy mandates brand, colour, colour_name and material. Brand not persisted; confirm real brand or partner-approved unbranded representation, no invented mark; color name ≠ confirmed hex. Normalize material only with verified enum/evidence. Dimensions/weight optional in this row, but shipping package facts may still be needed. |
| RET12 Stoles and Scarves attributes | Material list and color string; no dedicated receipt fields for gender, size, brand, size chart, fabric | Taxonomy marks gender, colour, size, brand, size_chart, fabric mandatory. Confirm real measurements/chart and fabric, avoid assuming free size/unisex. Sheet marks colour name O here, but June 2024 base contract requires colour name alongside hex for Fashion; retain both and confirm. Do not relabel scarf to a different category to satisfy stale validator. |
| Origin and packaged-commodity information | Not in approved receipt | Seller/partner verifies declared origin and whether statutory manufacturer/packer, address, generic commodity name and month/year or eligible back-label image apply. Do not infer origin from city/language or invent label contents. |
| Product code, tax classification and seller onboarding | No reliable brand/GTIN/EAN/HSN or taxable classification, no partner KYC proof in item receipt | Correct identifiers only if applicable and independently verified; partner decides GST/enrolment/HSN and legal obligations based on actual business/product. No tax advice, placeholder KYC, certificates or false origin. |
| Return/cancel/ship/COD/customer care | Separate synthetic commerce lifecycle, not seller terms fields in item projection | Partner-confirm actual booleans, return window, pickup/disposition, ship TAT, COD, customer-care contact and serviceability per location/category. No blanket defaults from simulation. |
| Offers, publication and acknowledgement | Local approval and separate external status | Keep local approval distinct from partner submission, accepted and visible. Partner controls permitted changes and offer/version semantics; no automatic publication. |

## Two deliberately synthetic sample SKU records

These are **not external payloads**. They illustrate what the current model can capture versus the evidence still missing. Both remain BLOCKED; complete diagnostic item fragments use explicitly fictional values only inside the local script.

| Field | Fixture A: decorative vase | Fixture B: cotton scarf |
|---|---|---|
| Internal ID | fixture-home-vase | fixture-fashion-scarf |
| Candidate domain/category | ONDC:RET16 / Home Decor | ONDC:RET12 / Stoles and Scarves |
| Name/description | Decorative clay vase, matte rust-coloured finish | Blue woven cotton scarf |
| Confirmed-price test amount | 45000 paise → 450.00 INR | 39950 paise → 399.50 INR |
| Example available stock | 7 local units | 3 local units |
| Candidate material/color | Clay / rust | Cotton / blue |
| Blocked mandatory category evidence | Brand, exact confirmed color hex+label, normalized material | Gender, exact confirmed color hex+label, actual size, brand, real size chart, confirmed fabric |
| Both blocked partner terms | Provider/store/item mapping, valid authorized prepared media, maximum sale quantity/MRP basis, origin and applicable legal labels, real shipping/return/COD/consumer care, version and serviceability | Same |

## Executed official item-schema diagnostic

Run isolated, offline, Node v24.24.0; Ajv 8.17.1, ajv-formats 2.1.1 and ajv-errors 3.0.0. The harness hashes exact upstream Git blobs and extracts only the nested regular item schema (with its official conditions); TS syntax-only transformation using Node stripTypeScriptTypes leaves schema object/enum values unchanged. Ajv settings mirror the source (allErrors, strict log, formats, custom timestamp comparison). The initial loader was incompatible with installed TypeScript; no fixture scores obtained on that attempt; final Node syntax loader executed successfully. No upstream files/enum lists vendored. Local placeholder .invalid image/chart and unresolved location/fulfilment strings are deliberately nonfunctional. No provider envelope, real subscriber, network request, official validator service, external log submission or acceptance.

Seven frozen variants × two SKUs × two published schema source paths = 28 diagnostic outcomes (8 accepted by fragment schema, 20 rejected, **not 8 compliant listings**). Both versions show the same qualitative outcomes:

| Variant | Home Decor | Stoles and Scarves |
|---|---|---|
| Synthetic contract-shaped item | Accepted | Rejected, category enum |
| Deliberately remove origin | Accepted | Rejected, category enum |
| Additionally remove mandatory brand | Accepted | Rejected, category enum |
| Remove price | Rejected, required | Rejected, required and category |
| Unknown root field with origin absent | Accepted | Rejected, category enum |
| Available count literal 7 | Rejected, expected 99/0 | Rejected, count and category |
| Arbitrary internal category | Rejected | Rejected |

The latest sheet contains Stoles and Scarves, but the exact pinned validator combinedCategory lacks it. The Home Decor shape passes even without mandatory brand/origin or with an unknown field. This is direct evidence that schema-only shape validation is insufficient; do not change real category to force a green result or remove origin. Both source paths report strict-schema warnings (4 and 9 respectively). Full semantic validator/official Pramaan and partner validation still needed. See exact report and script beside this file.

### Reproduce independently (local only)

Obtain official public validator source at exact commit above (do not execute its server); install only Ajv dependencies in an isolated scratch directory with `npm install --no-save --no-package-lock --ignore-scripts ajv@8.17.1 ajv-formats@2.1.1 ajv-errors@3.0.0`. From a local Node 24 environment where those modules resolve, run `NODE_PATH=/absolute/scratch/node_modules node artifacts/ondc-item-schema-diagnostic.cjs /absolute/pinned/validator > result.json`. Script validates source Git blob hashes first. Result SHA-256 `8f734dc35663538906581dcb8457ebbe064baf8bd5b81d8dd842c6a7ef8831b9`; script SHA-256 `7b1673247916b7cd38ceb91030c3852464b8405301ad60ba26aceac3e1ed8c94`. The script is intentionally outside production/default tests.

## Smallest future adapter and execution gates

1. Obtain actual partner catalogue import contract and approved taxonomy/version, field-specific rules, two sample fixture responses, identifier/stock handling, serviceability/return and tax-label requirements. Do not infer from network examples.
2. Start with two real consented product types after seller intake is ready. Ask mandatory category/tax/price/availability/care questions only when relevant; expose missing fields as actionable evidence gaps. Preserve seller-approved exact values, keep legal/mark verification separate, and make incomplete state explicit. For partner-owned common fields, collect partner confirmation once instead of asking seller repeatedly.
3. Implement a narrow pure mapping function from reviewed product and partner snapshot to partner-approved export format, with an independent strict field/conditional check against actual taxonomy; unknown/missing required fields must stop export. Preserve original prepared image evidence, integer-to-decimal conversion, id/version and exact availability rule; no invented maximum or default legal policies.
4. Test positive/negative fixtures including the current scarf enum mismatch through partner-approved validator/certification, no silent drop or auto category replacement; verify external accepted versus visible status. Do not deploy, sign, onboard or publish until owner approval and partner sandbox/real-world evidence. This branch adds only docs/diagnostic; no app, backend, SDK or migration changes.
