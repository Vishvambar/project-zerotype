# Seller manual draft when AI is temporarily unavailable — proposal

**Decision status:** source-verified proposal only, no Flutter/backend/runtime changes. Baseline `cbc093f147b0f9f7627a8bc66052bcab1245c5d7` on `feat/artisan-listing-integration`. The app already supports some manual work; do not replace it or confuse a local preview with a marketplace-ready product. This increment is about continuing useful seller work, not bypassing required preparation/review.

## What is already possible

| Situation | Existing actual behavior | Limitation |
|---|---|---|
| New photo, optional story, AI not yet started | [QuickListingScreen, story button and step progression](https://github.com/Vishvambar/project-zerotype/blob/cbc093f147b0f9f7627a8bc66052bcab1245c5d7/lib/views/quick_listing/quick_listing_screen.dart#L311-L348): with a configured connection the story screen offers “Continue manually offline” (L1097–1114); without it, same local review is default. | Secondary option is easy to miss; no category/group field on this local review. |
| Local manual details | [ListingDraft](https://github.com/Vishvambar/project-zerotype/blob/cbc093f147b0f9f7627a8bc66052bcab1245c5d7/lib/views/quick_listing/listing_draft.dart#L6-L122): original photos, optional seller story/voice/material/size/cost, explicit name, selling price, stock; exact paise and Devanagari input; local approval bound to same revision. Missing/zero stock or invalid price prevents local approval, not draft serialization. | No category/group storage or reviewed marketplace description field. Narrative is original seller text, not generated. A local approval is still a local preview. |
| App reopened while local seller workspace available | [ListingStore](https://github.com/Vishvambar/project-zerotype/blob/cbc093f147b0f9f7627a8bc66052bcab1245c5d7/lib/views/quick_listing/listing_store.dart#L57-L128) saves actual revision; [QuickListingScreen init](https://github.com/Vishvambar/project-zerotype/blob/cbc093f147b0f9f7627a8bc66052bcab1245c5d7/lib/views/quick_listing/quick_listing_screen.dart#L90-L103) resumes based on saved photos/story or connected session. | `_manualOnly` is an in-memory UI flag; saved story/steps guide local continuation. Cold-start offline access to a logged-out merchant workspace is not established here. |
| AI already started, then unavailable or rate-limited | [ConnectedListingScreen error/retry](https://github.com/Vishvambar/project-zerotype/blob/cbc093f147b0f9f7627a8bc66052bcab1245c5d7/lib/views/quick_listing/connected_listing_screen.dart#L120-L166) retains local original; [QuickListingScreen](https://github.com/Vishvambar/project-zerotype/blob/cbc093f147b0f9f7627a8bc66052bcab1245c5d7/lib/views/quick_listing/quick_listing_screen.dart#L479-L520) keeps existing connected session and resumes at connected step. Negative test explicitly says “saved connected draft cannot fall into offline approval.” | Cannot continue editing useful product details manually from this state without disturbing the existing connected attempt. Voice skip addresses only the voice stage, not whole AI outage. |
| Local preview saved, then seller wants partner catalogue | [CommercePanel](https://github.com/Vishvambar/project-zerotype/blob/cbc093f147b0f9f7627a8bc66052bcab1245c5d7/lib/views/commerce/commerce_panel.dart#L287-L325) offers preparation only from an existing reviewed connected record; [ApprovedProductScreen](https://github.com/Vishvambar/project-zerotype/blob/cbc093f147b0f9f7627a8bc66052bcab1245c5d7/lib/views/quick_listing/approved_product_screen.dart) shows original photos and local facts without resuming AI. | An offline preview is not imported/published on its own. This is intentional; preserving it is required. |

Existing test source (read, not rerun): `test/models/quick_listing_draft_test.dart` covers exact money, no fabricated fields, revision and optional unknowns; `test/services/quick_listing_store_test.dart` covers photo recovery, stale writes, same local draft, no demo persistence; `test/widgets/quick_listing_flow_test.dart` covers real local review and original text retention; `test/widgets/connected_listing_flow_test.dart` covers rate limit without automatic retry, connected review, approved snapshot, and never falling into offline approval. Historical recorded Flutter test status belongs to its original implementation revision, not this proposal. No SDK/widget execution was attempted.

## Minimal UX, not a new marketplace route

**Before AI:** make existing choice more obvious directly on the story screen (primary “Prepare with AI”, secondary “Enter details myself”). Do not insert another mandatory onboarding page. Reuse manual review form. Add seller-owned provisional group/category detail and optional short factual item description. The seller can select a plain group and type/category name or “Not sure”. The current connected review response is the authority for the actual pilot group/type choices; offline labels are **seller notes**, not verified ONDC codes or a cached canonical taxonomy unless later deliberately versioned and verified. Avoid guessing type from title. Keep price explicit and separate from cost; unknown facts remain blank. No AI-generated story, price, material, certification or fees.

**If AI is unavailable after starting:** retain the exact current connected draft and its retry/resume behavior. Show “Save details for later” as a separate local working-notes action, not “Approve offline”. Proposal-only editor may be opened alongside the existing session; it never alters the active connected draft, clears its connected status, cancels it, or replaces its review. Prepopulate ONLY facts originally entered directly by the seller, not unreviewed AI output; missing fields stay empty. Explicitly label that these notes are not yet part of the connected review. A local notes reference can make them discoverable beside the pending AI draft; no automatic replay, import, synchronization or replacement. If AI resumes, seller can compare and re-enter their relevant facts into the existing official review deliberately. If the old session requires a new photo, maintain normal retake/confirmation. Existing local preview workflow stays intact.

Media: notes can refer visibly to “photo still in original draft” and show a read-only preview if already locally available. Do not reuse raw file ownership or manipulate paths/deletion logic. A future standalone manual draft that needs its own original photo must explicitly retain a photo through the existing supported photo acquisition flow (or request seller to select it again); do not downgrade a cached thumbnail to original/prepared photo evidence. No photo proof → notes can be saved, but cannot be called complete. No factory-created duplicate products. A separate local notes item needs distinct local identity and an obvious association with the original pending item; a parent linked-note design is acceptable, not a second active catalogue product.

**No new backend path.** Local reviewed notes are neither an AI-reviewed receipt nor a commerce record. Do not introduce fake receipt, local approval on an active connected session, merchant import action, partner request, listing publication or a new route. Later business decision: a seller-owned fully connected manual listing could eventually be offered only with the same photo quality/preparation, authoritative taxonomy, statutory attributes, explicit seller review and existing contracted partner process. That is a separate design/review, not solved by this document. ONDC pilot-profile audit has unresolved partner/version/mandatory metadata; a manual category choice must not imply legal/partner compliance.

### Proposed seller-visible statuses

The following are illustrative **local UX state names**, not current server/API statuses; none imply external readiness.

| Local state | Seller action | What must remain unchanged |
|---|---|---|
| `MANUAL_DETAILS_INCOMPLETE` | Keep notes/edits; optional recording or description; return later | No market submission, no active connected-session mutation. |
| `MANUAL_DETAILS_REVIEWED_NOT_SUBMITTED` | Review exact current revision of explicitly entered name, group/type notes, positive price, stock and valid original photo | Never become a connected approved record. Uncertain group/type, missing original photo or zero stock keeps “incomplete”; local saving remains available. |
| Existing AI attempt pending / retryable | Resume existing AI flow, or save separate local notes | Original attempt and evidence stay intact; no automatic new attempt, no new receipt. |
| Existing AI review returns | Review and explicitly confirm the actual proposed fields; seller may use own saved notes for recall | Connected result must pass its normal photo/evidence/review requirements. Nothing auto-publishes. |
| Manual note edited after review | Return to incomplete/review-required | Previous reviewed version no longer current; no modification of a previously connected receipt. |

### EN / HI / MR localized copy (draft; native speaker field-check pending)

| Use | English | Hindi | Marathi |
|---|---|---|---|
| Alternative at story | Enter details myself | जानकारी खुद भरें | माहिती स्वतः भरा |
| When AI unavailable | AI is unavailable right now. Your photos and draft are safe. | AI अभी उपलब्ध नहीं है। आपकी फोटो और ड्राफ्ट सुरक्षित हैं। | AI सध्या उपलब्ध नाही. तुमचे फोटो आणि मसुदा जतन झाले आहेत. |
| Manual note action | Save details for later | जानकारी बाद के लिए सहेजें | माहिती नंतरसाठी जतन करा |
| Before save | These are your notes. Your AI draft stays as it is. | ये आपकी नोट्स हैं। आपका AI ड्राफ्ट वैसा ही रहेगा। | या तुमच्या नोंदी आहेत. तुमचा AI मसुदा तसाच राहील. |
| Group/type entry | Product group / Product type | उत्पाद समूह / उत्पाद का प्रकार | उत्पादन गट / उत्पादनाचा प्रकार |
| Unknown option | Not sure | पता नहीं | माहीत नाही |
| Reviewed local details | My details, saved on this device. Not checked or submitted. | मेरी जानकारी इस डिवाइस पर सहेजी गई है। जाँची या भेजी नहीं गई है। | माझी माहिती या डिव्हाइसवर जतन झाली आहे. तपासलेली किंवा पाठवलेली नाही. |
| Current seller price | Confirm selling price per item | प्रति वस्तु बिक्री मूल्य की पुष्टि करें | प्रति वस्तू विक्री किमतीची पुष्टी करा |
| Return to AI | Resume your AI listing | AI सूची जारी रखें | AI नोंद सुरू ठेवा |
| After connectivity returns | Check your saved notes while reviewing the AI details. | AI की जानकारी जाँचते समय अपनी सहेजी नोट्स देखें। | AI ची माहिती तपासताना तुमच्या जतन केलेल्या नोंदी पहा. |
| Original photo missing | Keep your draft. Add the original product photo when ready. | ड्राफ्ट रखें। तैयार होने पर उत्पाद की मूल फोटो जोड़ें। | मसुदा जतन करा. तयार झाल्यावर उत्पादनाचा मूळ फोटो जोडा. |

The “photos/draft safe” copy is conditional on successful actual local save; on device-write failure state “Could not save on this device. Try again” / “डिवाइस पर सहेजा नहीं गया। फिर कोशिश करें।” / “डिव्हाइसवर जतन झाले नाही. पुन्हा प्रयत्न करा.” Do not claim persistence before it succeeded.

## Frozen illustrative acceptance fixtures — not executed

All inputs synthetic; all assertions concern the proposed local UI/business state, not APIs. Existing app already passes its original local preview tests historically. The below is deliberately an implementation/owner test specification, not a fake standalone backend test. Build only once Flutter environment and genuine device review are available.

| Fixture | Expected result |
|---|---|
| M01: AI not started; original photo + “Clay lamp”, provisional Home/Kitchen + Pottery, ₹150.25, 4 units, no voice | Local notes/preview retain exact facts, explicit review of 15025 paise; no connected request; local status not verified/submitted. No product claims inferred. |
| M02: AI timed out after connected session assigned, original already retained | Original connected attempt remains pending/retryable and retains original input; local notes action is separate. After notes save no new listing/receipt, no auto-resume. |
| M03: Enter ₹१५०.२५, ४, leave material unknown, category unsure; close/reopen | Keep original numeric text or normalized exact value, same working notes, unknown material/category untouched. Incomplete yet savable; nothing reviewed/published automatically. Cold-start offline merchant sign-in not a claimed test. |
| M04: Enter ₹0, negative/invalid decimal, or zero stock | Can save partial notes; cannot confirm “details reviewed/ready”. No hidden inferred defaults. Genuine exact entered cost (if any) remains separate. |
| M05: Local notes include seller-written description; then change name/price/material | Review becomes pending for new local revision. Original human words preserved until explicitly corrected; prior reviewed snapshot/reference not treated as current. |
| M06: Original unavailable, only cached thumbnail or previous AI preview remains | Preserve notes; request original photo through existing capture/gallery. Do not mark verified/prepared/photo checked. |
| M07: AI returns after M02; proposed facts disagree with notes | Resume original connected review; display notes for comparison, ask seller to explicitly decide each actual fact, no automatic overwrite or second catalogue item. |
| M08: Local device write fails, then retry after restart | No “saved” notice before write success; preserve visible unsaved input and honest error; normal explicit retry. |
| M09: Manual local preview already saved with no connected receipt | My Products may show local details; Commerce catalogue gains no publish/import eligibility. No changes to existing connected approval invariants. |

Acceptance in real app: at least one actual Android run with AI unavailable before and after attempt, process restart, EN/HI/MR narrow-screen test; verify seller sees notes rather than technical states. Check that original photo/media and active connected review are preserved, no unexpected network operation arising from local editing. Ask partner about fully connected manual onboarding only after confirming desired product behavior. Owner must explicitly decide that future workflow; this proposal is a low-friction bridge only.
