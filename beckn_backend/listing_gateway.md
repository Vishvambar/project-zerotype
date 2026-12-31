# Trusted AI receipt integration

The commerce router accepts explicit seller/partner authentication dependencies,
plus authoritative receipt and prepared-image resolvers. The new ListingGateway
implements the two resolvers using short-lived, owner/session/revision-bound
Ed25519 JWTs and fixed private AI routes. Do not pass phone-provided seller IDs
or model-service origins. Do not put the signing key in the mobile client.

Host setup (not a production deployment):
1. Authenticate the real seller with an identity provider and map the verified
   subject to the enrolled seller. Authenticate partners separately.
2. Configure the private AI service in delegated mode with the gateway's
   public key. Load the matching private signing key only in gateway host
   configuration. Use HTTPS or explicit local loopback, restricted ingress,
   a stable storage volume and request-size/rate limits.
3. Inject gateway.resolve_receipt and gateway.resolve_prepared_image into
   commerce_router along with the real seller_auth and partner_auth.
   Do not expose the insecure legacy BPP router on this trusted host.

The commerce server stores an exact canonical receipt fingerprint and source
revision. It fetches the current approved receipt again before obtaining
media; changed receipt or media is rejected. It never follows the stored
source URL: a fixed signed endpoint returns exact verified image bytes.
Static WebP decoder timestamps are harmless; EXIF, XMP, unexpected text
metadata and multi-frame images remain rejected. No images are silently
rewritten after seller approval.

Tests:
    cd beckn_backend
    PYTHONPATH=. python -m unittest discover -s tests -v

Optional cross-repository CPU check (requires authorized AI checkout and its
CPU dependencies, no real keys, network or GPU):
    BAAZARSETU_AI_CHECKOUT=/path/to/private/ai \
      CUDA_VISIBLE_DEVICES='' HF_HUB_OFFLINE=1 TRANSFORMERS_OFFLINE=1 \
      python scripts/check_private_ai_bridge.py

The check uses actual private AI ASGI endpoints, actual CPU-prepared image,
injected visual observations and an ephemeral test-only Ed25519 key; it
imports the authoritative receipt and stages identical bytes in commerce.
Not evidence of live GPU behavior, real identity, partner enrollment or
ONDC publication. The legacy and pilot modes are not production authentication.
