# Isolated merchant deployment package (not deployed)
Do not put the existing legacy `Dockerfile`, `main:app`, Render/Procfile preview
or private AI server directly on the public internet. Only the authenticated
merchant resource host should receive seller/partner traffic. The AI worker
requires its own private TLS route, caller delegation and durable evidence.

### Build reproducibility
The dedicated `Dockerfile.merchant` pins the official Python 3.12 slim image
digest resolved from the Docker registry on 31 December 2026 and all 22 exact
runtime wheel versions/hashes for **Linux amd64, Python 3.12**. Its Dockerfile-
specific allowlist omits legacy routes, private configs, keys, uploads, models,
tests and dotfiles. Non-root UID/GID 10001, one Uvicorn worker, no access logging.
Verify dependencies and image security periodically, do not treat a frozen lock
as proof of security. For any architecture change regenerate and retest the lock.

### Operator setup after explicit deployment approval
1. Prepare a private persistent encrypted volume, owned by UID/GID 10001, with
   restrictive directory permissions. The directory must contain all three
   SQLite ledgers (not an ephemeral container layer). Establish offline recovery
   and restore/reconciliation gates in `merchant-recovery.md`. No replica
   autoscaling over an untested shared SQLite filesystem.
2. Create a separate operator config directory with `config.json` corresponding
   to `merchant-config.example.json`; inside the container set database path to
   `/var/lib/baazarsetu/merchant.sqlite`, issuer verification key and AI private
   signing key to separate files under `/run/merchant/`. Private signing key
   mode 0600, UID 10001. Never place real keys/config in the repo/image.
3. Configure provider enrollment and separate secured HTTPS private AI hostname;
   restrict egress to required destinations and firewall AI ingress to the
   resource server. External trusted TLS reverse proxy terminates HTTPS and
   routes only permitted merchant endpoints; no raw AI storage exposed.
4. The example compose file binds only loopback, mounts config read-only,
   drops all capabilities, makes root filesystem read-only, and mounts a small
   private tmpfs. Set absolute `BAAZARSETU_CONFIG_DIR` and
   `BAAZARSETU_DATA_DIR` paths; after approval run
   `docker compose -f compose.merchant.example.yaml up --build -d`.
   Review the host firewall and external TLS proxy before actual deployment.
5. Before seller access, measure load/latency and define admission quotas,
   storage retention, operational alerts, certificate and issuer rotation,
   backup schedule, provider revocation, and partner contract reconciliation.
   Liveness `/health` is not GPU/partner readiness. Don't expose real seller
   data before the privacy and device/GPU quality release gates pass.
6. The feature-branch workflow builds the merchant image without publishing
   or deploying and validates fixture startup as a non-root user with network
   disabled. It uses ephemeral generated test keys only; no actual accounts.

Evidence: clean isolated 3.12 virtualenv, all packages installed offline with
required hashes, pip check passed; exact allowlisted source copied to a temporary
directory with merchant-only tests, 54/54 passed. Native Docker daemon was not
available in the Dot cloud, so use the GitHub smoke workflow for the image proof.
Official references: [Docker build best practices](https://docs.docker.com/build/building/best-practices/),
[Dockerfile-specific build context](https://docs.docker.com/build/concepts/context/),
[container configuration](https://docs.docker.com/reference/compose-file/container-spec/).

### AI admission control
The merchant audit database now also contains transient rolling-window counters.
The operator can set `seller_ai_attempts_per_minute` (default 4) and
`global_ai_attempts_per_minute` (default 20); these are conservative proposed
pilot admission limits, not measured capacity. Every admitted create/retry
attempt consumes a slot even if the result is lost or rejected downstream.
SQLite BEGIN IMMEDIATE serializes independent workers; a 429 with a conservative
60-second Retry-After stops the request before forwarding to AI. Current request
body limits still apply; this is not network-level rate limiting, GPU residency,
fair scheduling, a cap on outstanding private jobs, or measured throughput.
Configure proxy limits and verify resource usage on the actual GPU before live
seller use. Expired transient counters are pruned on admitted operations;
consent-attempt audit rows are not deleted by this policy.
