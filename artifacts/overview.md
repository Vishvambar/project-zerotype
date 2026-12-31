# BazaarSetu (Project ZeroType) — Overview

> **Frontend V2 branch:** The original guided listing UI is preserved on the
> original `main` branches (baseline `6bbe83d`), not in this application.
> This branch uses the standalone local-first Capture → Story → Review → Confirm
> workflow. A private AI pilot and CPU-tested authenticated merchant gateway now
> exist; production mobile identity, live marketplace and payments remain unconnected.
> The older backend descriptions below are reference material only.

**BazaarSetu** (बाज़ारसेतु) is a voice-first, zero-typing mobile cataloging application that helps Indian artisans, weavers, and local sellers create ONDC-ready product listings using only their phone camera, spoken descriptions, and tactile touch controls.

---

## Current Project State

| Component | Location | Status | Purpose |
| :--- | :--- | :--- | :--- |
| **Flutter Mobile App** | [`lib/`](file:///home/ammar/Programs/project-zerotype/lib) | Active | 23-language onboarding (Single/Bilingual), open-ended multi-angle capture with early GPU pre-analysis, product-adaptive voice interview (Groq Whisper + Qwen + Bhashini NMT + Device Neural TTS), unified voice+visual descriptions, interactive SAM 2 cutout refinement, fair-price corridor, System 2 MCQ verification UI, and 1-tap ONDC publishing. |
| **Beckn Backend (BPP)** | [`beckn_backend/`](file:///home/ammar/Programs/project-zerotype/beckn_backend) | Live on Render | Always-on FastAPI ONDC Beckn Provider Platform (`/beckn/*`, `/api/v1/bpp/*`), Supabase PostgreSQL persistence, and dual Supabase Storage buckets (`raw-craft-images` vs `processed-craft-images`). |
| **AI Backend (GPU)** | [`ai_backend/`](file:///home/ammar/Programs/project-zerotype/ai_backend) | Ready for Kaggle Dual T4 | **System 1** (`cuda:0`): BiRefNet-HR FP16 matting, SAM 2.1 interactive Keep/Remove refinement (GrabCut fallback), deterministic polish, and $1200 \times 1200$ canvas rendering. **System 2** (`cuda:1` + `cuda:0`): Gemma 4 12B QAT catalog intelligence, SigLIP ONDC taxonomy grounding & duplicate search, archetype-adaptive `voice_prompts`, and seller verification MCQs. |

---

## Key Design Principles

- **Strict Modality Partitioning**: Camera handles visual ingestion, voice handles craft narrative/details, and tactile touch handles pricing tiers and stock quantities.
- **Offline & GPU Resilience**: Catalog creation, draft saving, and ONDC publishing work even when the optional Kaggle GPU server (`KAGGLE_URL`) is offline; missing studio cutouts sync automatically in the background once the GPU server is reconnected.
- **Raw vs. Processed Image Isolation**: Original smartphone captures are stored in `raw-craft-images` for in-app reference and never exposed on ONDC `on_search`; only AI-processed studio photos in `processed-craft-images` are published to buyer apps.
- **Distress-Selling Protection**: Statutory minimum-wage Floor, Fair, and Premium pricing tiers ensure artisans never accidentally list below cost.

## Quick listing frontend preview (feature branch)

The default seller home now offers a four-stage local flow: capture photos, tell the product story
using voice, text or skip, review seller-entered fields and price/quantity, then explicitly
confirm an exact revision. The new preview keeps drafts separate from the legacy
catalogue. It does not invoke AI services, publish to ONDC, calculate fees or
fabricate missing attributes. Orders and earnings identify the missing integration.
The old catalogue and guided listing screens and Help entry point have been
removed. Seller profiles save locally without calling the BPP. The preview has English, Hindi and Marathi labels;
other languages use an explicit English fallback. Native media stays in app
storage; browser drafts retain bounded review thumbnails only, not original
images or voice across sessions. Devices with a shared profile do not have
authenticated tenant isolation. Backend integration and field evidence are future work.

The V2 language setup now offers only the three currently translated listing
languages (English, Hindi, Marathi) as native-script choices. First launch
requires an explicit selection; returning users can change it from Home.
The stored multilingual controller and backend language integrations are retained
for future work; the preview does not claim all 23 languages or bilingual listing UI.

The optional story step encourages a free-form artisan account rather than a
mandatory interview. Recording, playback, replacement, removal and editable text
are available. Review and confirmation show the original seller description and
voice reference separately; nothing claims to be AI-generated or transcribed.
Existing local drafts load with an empty story if they lack the new fields.


### Private development integration

The integration branch adds an optional private session client to the V2 app. Standalone capture and story still work by default. The connected flow keeps the original story separate from AI suggestions, resumes server progress, groups required seller confirmation, and displays a version-bound local-only receipt. See the README for the private endpoint setup and test limitations.
