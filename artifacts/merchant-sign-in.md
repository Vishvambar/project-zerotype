# Merchant-mode entrypoint (provider-neutral)
The default build remains the existing test/pilot UI. An explicit merchant build
requires a trusted operator-configured HTTPS resource server and OAuth/OIDC
provider. Incorrect or absent configuration must not fall back to the pilot.
This is source and fixture-tested wiring, not a deployed identity provider.

## Public configuration (not secrets)
- `BAAZARSETU_MODE=merchant`
- `BAAZARSETU_MERCHANT_ORIGIN=https://merchant.example` (replace with controlled resource server origin)
- `BAAZARSETU_OIDC_ISSUER=https://identity.example/` (replace with trusted issuer)
- `BAAZARSETU_OIDC_CLIENT_ID=public-native-client-id`
- `BAAZARSETU_OIDC_AUDIENCE=https://merchant.example/api`
- `BAAZARSETU_OIDC_RESOURCE_PARAMETER=audience` (Auth0-style); alternatively `resource` (RFC 8707) or `none` if the provider's documented audience mapper supplies it.
These are build-time public values, never credentials. CLI accepts these via
Flutter `--dart-define` when the operator explicitly authorizes a build. Do not
embed an IdP client secret, server signing key, provider API key or refresh
token in the app or `.env` asset.

## Native auth and token handling
- [RFC 8252](https://www.rfc-editor.org/rfc/rfc8252.html) external browser and
  authorization code + PKCE. Use pinned [flutter_appauth 13.3.0](https://pub.dev/packages/flutter_appauth/versions/13.3.0)
  rather than implementing PKCE/browser callback manually. Current callback is
  `com.projectzerotype.app:/oauth2redirect`, provisional pending the actual app
  owner/package, provider registration and verified domain/claimed HTTPS link
  decision. Register exact URI and native public client; no static shared secret.
- For the chosen provider, explicitly configure the strict merchant resource
  access-token contract in `beckn_backend/listing_gateway.md` (RFC 9068 JWT
  access token, exact issuer, audience, client ID, scope and independently
  provisioned seller enrollment). ID tokens are never merchant bearer tokens.
- The native driver asks for `openid offline_access seller:commerce`, forces
  interactive sign-in, exchanges through the system browser, requires bearer
  access token and expiry, and uses rotation in memory. Concurrent refresh calls
  coalesce, a lost refresh response is never retried with its old refresh token,
  and logout during refresh discards later token results. App restart requires
  sign-in; no persistent token store. A different seller returned by /me closes
  the old workspace; the server determines seller scope.
- Sign-out ends the app's session, clears in-memory credentials, and hides the
  seller workspace. It does not represent provider-side refresh token revocation
  or global SSO logout. The actual IdP revocation/end-session contract and
  persistent secure-login UX are separate operational decisions. Browser prompt
  for sign-in is requested again; actual provider behavior requires device test.
- Android defaults to no cleartext and no app-cloud backup via manifest flags.
  Explicit local testing only: Gradle property `baazarsetuAllowCleartext=true`
  (pilot only; never production). Merchant runtime still requires HTTPS.
  Local drafts remain on-device in origin+seller namespaces; this is not
  encrypted app storage or a full erasure implementation.

## Release gates that must not be skipped
1. Operator picks/provisions identity provider and native client, configures
   exact supported RFC 9068 token format and scopes. Enroll two distinct sellers
   and an independently assigned partner in the resource server; no self-claimed
   seller IDs. Confirm provider refresh rotation and short lifetime, issuer key
   rotation, end-session/revocation policy.
2. Test on the actual Android device: cancel browser, successful callback,
   expired token, switch accounts, relaunch, sign out, first-run language,
   malicious callback / duplicate redirect, loss of connectivity during refresh,
   different seller access denial, listing/photo/voice. Callback scheme ownership,
   app signing and native manifest merge need an authorized release build.
3. No release signing with debug keys. Keep merchant service configuration,
   Android encrypted-storage/backup and privacy deletion policies, and iOS
   AppAuth response-cache behavior under separate review before release.
4. No native APK or provider accounts created by this sprint; fixture tests only.

## Local draft lifecycle
New merchant capture media is stored under the verified merchant namespace
(derived from origin + seller), then draft UUID; pilot data keeps its existing
path. A seller may explicitly discard an unapproved, currently unconnected
draft from this device. A durable local tombstone precedes removal and fences
queued/stale saves and camera recovery across store instances. Scoped paths are
checked for symlinks; arbitrary saved paths, legacy/global capture locations,
gallery originals and other sellers' files are never deleted by this action.
If cleanup cannot be verified, the UI states that older/unconfirmed files may
remain. This does not revoke consent or remove private AI sessions, public
catalogue data, partner records, or backups. A prior server upload may still
exist even if a later edit cleared the local session reference. Server-side
withdrawal, processor propagation, encrypted local storage and managed retention
remain independent release gates.
