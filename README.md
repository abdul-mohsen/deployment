# Multi-Tenant Deployment

Server-side automation for a Dokku-based multi-tenant platform.

The primary operator entrypoint is now one git-style command:

```bash
sudo ./scripts/deployctl.sh <area> <command> [args]
```

Use `--plan` to see the underlying script before running it:

```bash
./scripts/deployctl.sh --plan tenant update acme --restart
# bash scripts/update-tenant.sh acme --restart
```

After changing `BASE_DOMAIN`, tenant **Sync**, **Rebuild**, and fleet deployment
rewrite persisted Dokku domain/URL values before image work starts. Repair all
existing tenants in one pass with:

```bash
sudo ./scripts/post-merge-cleanup.sh
```

For one tenant without changing its images:

```bash
sudo ./scripts/deployctl.sh tenant update hockun2 --routing-only
```

**Two repos own their own build:**

```
backend repo  →  push to dev  ──────────┐
frontend repo →  push to dev  ──────────┤       Docker Hub
                 push to main ────┐     │
                                  ▼     ▼
        myuser/ifritah-api:<tag>  myuser/ifritah-web:<tag>
                                  │                   │
              │ manual            │ webhook/dev deploy
                                  ▼                   ▼
          deployctl fleet sync   deployctl tenant update
                                  │                   │
                              prod tenants       dev tenant
```

- **Dev**: a single tenant; the `dev` branch publishes the shared `:dev` tag
  and webhook deployment can also pull the exact `VERSION` tag.
- **Prod**: ops runs `deploy-all.sh <image> --tenant <client>` per client when promoting a build.
- **App repos own**: Dockerfile, docker-compose for local dev, `.env.example`, and the GitHub Actions workflow that builds + pushes the image.
- **This repo owns**: server provisioning, tenant lifecycle, image polling, manual rollouts, backups, rollbacks.

## Repo layout

```
.gitignore
config.env.example          # copy to config.env on each server
README.md
scripts/                    # ops automation (run on the server)
  deployctl.sh              # one command: tenant/fleet/stack/setup/db/dokku/webhook
  setup.sh                  # one-time install: Dokku, MySQL wiring, cron, webhook
  setup-dev-tenant.sh       # creates the single dev tenant pinned to DEV_TAG
  create-tenant.sh          # provision a new prod tenant
  remove-tenant.sh
  update-tenant.sh
  deploy-all.sh             # MANUAL prod deploy (per-client or all)
  auto-pull.sh              # verified cron: dev-only auto-deploy from DEV_TAG
  rollback-tenant.sh
  set-tenant-image.sh       # pin a tenant to a specific image
  list-tenants.sh
  tail-logs.sh
  logs-zatca-daemon.sh        # read-only, secret-redacted ZATCA daemon logs
  backup-tenant.sh
  cleanup-old-files.sh
  webhook-server.sh         # optional: instant dev deploy on push
  webhook-tls.sh            # TLS in front of webhook
  webhook-deploy.service    # systemd unit
  Dockerfile.webhook
  lib.sh                    # shared helpers
templates/                  # COPY these into your backend / frontend repos
  README.md
  backend/
    Dockerfile
    docker-compose.yml
    .env.example
    .dockerignore
    .gitignore
    .github/workflows/deploy.yml
  frontend/
    Dockerfile
    docker-compose.yml
    .env.example
    .dockerignore
    .gitignore
    .github/workflows/deploy.yml
```

## ZATCA daemon and NATS

The optional ZATCA daemon is a separate, long-running Compose container on the
Dokku host, not part of the Dokku web app. `config.env` is the shared source for
the backend NATS client and daemon credentials: `NATS_URL`, `NATS_USER`, and
`NATS_PASSWORD`. The deployment scripts apply these values to new and updated
backend apps; the ZATCA Compose overlay passes the same credentials to the
daemon. The documented defaults leave the daemon disabled and both credentials
empty. Set both credentials when enabling the daemon; partial pairs are
rejected before tenant changes. Leave `NATS_URL` empty to derive it from
`NATS_PORT` in legacy mode or `ZATCA_NATS_PORT` when the daemon is enabled; if
setting it explicitly with the daemon enabled, use the same published port.

The Compose mapping publishes the NATS client port on all host addresses when
no host IP is specified. `NATS_PRIVATE_NETWORK_ONLY=true` does not configure
the host firewall. Before enabling the daemon, restrict the published port to
authorized private clients, then set
`NATS_PRIVATE_NETWORK_FIREWALL_CONFIRMED=true`. All backend tenants currently
share one NATS user without subject-level tenant permissions; do not treat this
as tenant isolation. Enabling the daemon also requires
`NATS_SHARED_CREDENTIALS_ACKNOWLEDGED=true`, a non-empty
`NATS_SHARED_CREDENTIALS_APPROVAL_ID`, and a future
`NATS_SHARED_CREDENTIALS_EXPIRES=YYYY-MM-DD`. These settings gate startup; they
do not verify the actual firewall configuration.

Tenant create, backend update/restart/scale, and backend fleet deployment
ensure and verify the host-gateway route before starting a backend container.
If a restart/scale-only update adds the missing option, it rebuilds the backend
so the new Docker option takes effect; a rebuild failure stops the update. The
rollout also stops if Dokku cannot install or report the route. After changing
`config.env`, use the tenant update/restart and daemon restart scripts so both
the Dokku app and daemon receive the new values. To isolate dev and prod
environments sharing a `zatca_master` registry, set `TENANT_NAME_PREFIX=dev-`
(or `prod-`) in `config.env` so tenants follow the canonical
`tenant_dev_<name>` / `tenant_prod_<name>` formula and `zatca-daemon`
automatically scopes discovery to `tenant_dev_` / `tenant_prod_` (or set
`TENANT_DB_PREFIX` explicitly; conflicting values fail closed). The daemon
retries tenant discovery; a schema failure in one tenant is reported without
stopping other ready tenants. During `scripts/restart-stack.sh`, Dokku and the
selected dashboard container(s) are started before `zatca-daemon`, so a ZATCA
readiness failure still exits non-zero (fail-fast) without leaving the
dashboard stopped.

### Verifying the configured environment, database access, and NATS connection

Run this on the Dokku host after updating the protected `config.env`, with
access to the Docker daemon (or run `--db-only` / `db verify-zatca` for direct
host-Bash MySQL verification with zero Docker calls, or `--nats-only` /
`nats verify` for direct NATS, JetStream, onboarding responder, and deployed
container NATS verification without MySQL — falling back cleanly to host-only
when Docker is unavailable):

```bash
sudo bash ./scripts/verify-zatca-environment.sh
# or via deployctl:
sudo bash ./scripts/deployctl.sh verify
sudo bash ./scripts/deployctl.sh setup verify
sudo bash ./scripts/deployctl.sh --config /secure/path/config.env stack verify --verbose
# direct host-Bash MySQL verification only (no Docker):
sudo bash ./scripts/verify-zatca-environment.sh --db-only --verbose
sudo bash ./scripts/deployctl.sh --config=/secure/path/config.env db verify-zatca --verbose
# direct NATS, JetStream, onboarding responder & deployed container NATS check (no MySQL):
sudo bash ./scripts/verify-zatca-environment.sh --nats-only
sudo bash ./scripts/deployctl.sh --config=/secure/path/config.env nats verify --tenant-db tenant_dev_acme
sudo bash ./scripts/deployctl.sh --config=/secure/path/config.env stack verify-nats
# sync drifted backend NATS credentials/host-gateway across tenants & re-verify live:
sudo bash ./scripts/deployctl.sh --config /secure/path/config.env nats sync --dry-run
sudo bash ./scripts/deployctl.sh --config /secure/path/config.env nats sync
```

This is the single read-only, verbose, start-to-finish setup verifier. It runs
six layered stages and finishes with a summary and numbered **Guided Next
Steps** without requiring manual daemon flags or per-shell path variables:

1. **Stage 1 — Configuration, Security Gates & File Drift**: checks LF line
   endings, file permissions, duplicate keys (with exact line numbers and
   whether values match or differ), `ZATCA_DAEMON_ENABLED`, all 7 required
   daemon settings in a single pass (never stopping at the first missing key),
   optional account pairs (`ZATCA_ADMIN_DB_*`, `ZATCA_SMTP_*`), same-user
   password consistency across `ZATCA_DB_USER`, `ZATCA_ADMIN_DB_USER`,
   `MYSQL_ADMIN_USER`, and `MYSQL_ROOT_USER`, `ZATCA_ENCRYPT_KEY` 32-byte
   AES-256 format, all 5 NATS security gates individually, TCP port ranges and
   backlog thresholds, `NATS_URL` vs `ZATCA_NATS_PORT` consistency,
   `TENANT_NAME_PREFIX` / `TENANT_DB_PREFIX` scoping and conflict detection
   (`config.tenant_scope`),
   quoting/`$`/`#` syntax hazards, sibling `install.env` (treating local
   `MYSQL_HOST` aliases like `host.docker.internal` and `127.0.0.1` as
   compatible) and `.env` drift (boolean-only comparison for passwords), and
   `setup-zatca-daemon.sh --validate-only`.
2. **Stage 2 — Host Tooling, Directories & Port Conflicts**: verifies `docker`,
   `python3`, host `mysql` CLI, `curl`, JetStream/build paths, and whether a
   legacy standalone `nats` container conflicts with `ZATCA_NATS_PORT`.
3. **Stage 3 — Compose Resolution, Container Runtime, Image & Env Parity**:
   resolves `dashboard/docker-compose.zatca.yml`, checks Bash-vs-Compose
   interpolation parity, verifies `NATS_MONITOR_HOST: "0.0.0.0"` in both
   Compose and the running container (required so Docker's loopback-only
   `127.0.0.1:8222:8222` port mapping can reach the monitor proxy without
   `curl error 56`), inspects running container health/restarts/networks/IPs,
   compares every mapped env key (showing `expected`/`actual` for non-secret
   keys only), and validates configured vs running image IDs and OCI source
   revisions.
4. **Stage 4 — Database Target & Live MySQL Verification**: prints non-secret
   target metadata (`user`, `host`, `port`, `master_db`, container IPs), flags
   container loopback (`localhost`/`127.0.0.1`) traps, runs the isolated Docker
   `zatca-check` (`--verify-db --json`) probe across enabled tenants and active
   branches using non-mutating `EXPLAIN` privilege checks (skipped in
   `--db-only` mode), and runs direct host-Bash `mysql` CLI verification
   without Docker:
   - Runtime TCP (`--no-defaults --protocol=TCP`), reporting `CURRENT_USER()`,
     `USER()`, `@@version`, master DB visibility, and redacted `SHOW GRANTS`.
   - Plaintext TCP probe (`--ssl-mode=DISABLED` / `--skip-ssl`, matching Go
     `zatca-daemon` plaintext DSN) to catch `REQUIRE SSL` /
     `require_secure_transport=ON`.
   - On runtime failure: Unix socket fallback (`--protocol=SOCKET`),
     `~/.my.cnf` option-file precedence check, shadowed earlier duplicate
     `ZATCA_DB_PASSWORD` line proof, onboarding (`ZATCA_ADMIN_DB_*`) and
     deployment control-plane (`MYSQL_ADMIN_*` / `MYSQL_ROOT_*`) TCP probes,
     read-only server variables (`bind_address`, `port`,
     `require_secure_transport`, `default_authentication_plugin`), non-secret
     `mysql.user` trap detection (host-precedence shadowing, anonymous users,
     `account_locked`, `ssl_type`, missing user; never reads password hashes),
     redacted account grants, and a cross-comparison `HINT | database.diagnosis`
     verdict. When Docker `zatca-check` passes while host `127.0.0.1` is
     denied, host TCP is reported as `INFO` so Docker-subnet-only grants never
     cause false failures.
5. **Stage 5 — Direct NATS Connection, Daemon Health, Readiness & JetStream**:
   - **Direct NATS wire-protocol verification** (stdlib Python 3, zero external
     client binaries; runs in both full mode and `--nats-only` mode): opens a
     direct TCP (or TLS STARTTLS for `tls://`) connection to the resolved NATS
     endpoint (`NATS_URL` or `127.0.0.1:${ZATCA_NATS_PORT:-4222}`, mapping
     `host.docker.internal` to `127.0.0.1` on the host), verifies the server
     `INFO` banner, TLS compatibility, `NATS_USER`/`NATS_PASSWORD` `CONNECT`
     authentication, `PING`/`PONG` round-trip latency, and a read-only
     JetStream `$JS.API.STREAM.INFO.ZATCA` stream query. On authentication
     failure, checks earlier shadowed duplicate `NATS_PASSWORD` lines in
     `config.env` without printing credentials. When `--tenant-db DB_NAME` is
     supplied (repeatable), sends a side-effect-free validation probe on
     `control.zatca.onboard.<DB_NAME>.0` (rejected synchronously by
     `DecodeOnboardRequest` before DB/Fatoora/alert work) to prove a live
     `zatca-daemon` onboarding responder is subscribed rather than returning
     NATS `503 No Responders`.
   - **Deployed NATS Server Container Inspection** (runs in both full mode and
     `--nats-only` when Docker is reachable and targeting local NATS): inspects
     the running deployed `zatca-daemon` (or standalone `nats`) container's
     live `4222/tcp` host port bindings (catching loopback-only `127.0.0.1`
     binds that pass on the host but reject Dokku containers over
     `host.docker.internal`) and live `NATS_USER`/`NATS_PASSWORD` parity
     against `config.env`, proving stale running-container credentials without
     leaking secrets when host auth fails.
   - **Live Daemon Monitor Health** (skipped in `--db-only` and `--nats-only`
     modes): runs authenticated `/healthz` and `/jsz` checks via
     `health-zatca-daemon.sh`, prints JetStream counters (`messages`,
     `consumers`, `pending`, `ack_pending`, `redelivered`), surfaces
     allow-listed redacted `/healthz` readiness reasons on HTTP 503, correlates
     `curl error 56` directly to Stage 3 `NATS_MONITOR_HOST` if misconfigured,
     and tails bounded secret-redacted daemon logs on failure.
6. **Stage 6 — Tenant Backend Wiring & Deployed Containers (Dokku)**: when
   Docker and the `dokku` container are running (runs in both full mode and
   `--nats-only`; skipped in `--db-only`), checks every `*-backend` app's
   Dokku config (`host.docker.internal:host-gateway`, `NATS_URL`, `NATS_USER`,
   boolean `NATS_PASSWORD` alignment, plus `HOST`, `DB_HOST`, and `DB_PORT` in
   full mode) **and** discovers and inspects each app's actual running deployed
   container (`Config.Env`, `HostConfig.ExtraHosts`, live `/etc/hosts`). For
   every running in-scope container (`TENANT_DB_PREFIX`), verifies live
   container NATS env parity and executes a live NATS connection, JetStream
   `ZATCA` stream query, and side-effect-free `control.zatca.onboard.<DBNAME>.0`
   responder probe using the running container's own live credentials and
   network path (`nsenter -n` into the container's network namespace first,
   falling back to `docker exec -i ... nc`, or host-side credential probe with
   an explicit `WARN` if neither is available). When no running container is
   found for a Dokku app, emits `WARN` and falls back to the host-side
   onboarding responder check.

By default, the verifier selects only the deployment repository's `config.env`;
it never falls back to `.env`, shell variables, or another file. Supported
flags (both `--flag VALUE` and `--flag=VALUE` forms work):

```bash
sudo bash ./scripts/verify-zatca-environment.sh --env-file=/secure/path/config.env
sudo bash ./scripts/verify-zatca-environment.sh --config /secure/path/config.env --install-env /secure/path/install.env --verbose
sudo bash ./scripts/verify-zatca-environment.sh --config /secure/path/config.env --db-only --verbose
sudo bash ./scripts/verify-zatca-environment.sh --config /secure/path/config.env --nats-only --tenant-db tenant_dev_acme
```

Each check reports `PASS`, `WARN`, `INFO`, `FAIL`, or `NOT VERIFIED`. Exit
status `0` means all required checks passed (`OVERALL PASS`), `1` means at
least one runtime, image, database, NATS, or health check failed or remains
unknown, and `2` means invocation or blocking selected-configuration validation
prevented verification. Overall success covers configuration, database access,
direct NATS connectivity, consumer readiness, and daemon health only; it does
not test external invoice submission. The verifier performs no persistent
database writes, JetStream message publishes, or invoice submissions (its
optional onboarding responder probe uses core NATS request/reply with an empty
validation-only payload that `zatca-daemon` rejects synchronously without side
effects), and centrally scrubs all passwords, encryption keys, tokens, DSN
credentials, and auth headers across every diagnostic line and container log
tail.

MySQL error 1045 means the server denied the tested daemon connection; it does
not prove the password is wrong. A successful Dokku admin test does not verify
the daemon connection's account/host match — compare the reported daemon
`user`, `host`, and Compose container IPs against MySQL host grants before
changing credentials. Different configured/running image IDs remain a mismatch
even if their validated source-revision labels match; matching labels do not
prove identical image artifacts, and the verifier points to the config-driven
refresh command. `dashboard/docker-compose.zatca.yml` sets
`NATS_MONITOR_HOST: "0.0.0.0"` inside the container while keeping the host
binding strictly loopback (`127.0.0.1:${ZATCA_NATS_MONITOR_PORT:-8222}:8222`);
if an older running container lacks `NATS_MONITOR_HOST=0.0.0.0`, recreate it
with `scripts/setup-zatca-daemon.sh --recreate` to resolve host `curl error 56`.

`verify-zatca-environment.sh` (`stack verify`) is also available in the
Dashboard UI under the Scripts catalog, Fleet header quick actions
(`Verify ZATCA`), and per-tenant Quick links (`Verify NATS`). The Dashboard
sidecar runner stages `dashboard/docker-compose*.yml` into
`/tmp/dep/dashboard/` so Compose parity checks resolve inside the runner
container. Ensure the runner image provides `python3` for `--nats-only` (and
post-sync verification) and a `mysql` CLI for `--db-only`.

### Viewing ZATCA daemon logs

Read secret-redacted ZATCA daemon container logs without direct `docker logs`
exposure using `scripts/logs-zatca-daemon.sh` (also available in the Dashboard
UI as **ZATCA daemon logs** under Read-only / status):

```bash
sudo bash ./scripts/deployctl.sh --config /secure/path/config.env zatca logs --tail 200 --with-health
sudo bash ./scripts/deployctl.sh --config /secure/path/config.env zatca logs --since 1h --grep error --timestamps
# CLI streaming follow mode:
sudo bash ./scripts/logs-zatca-daemon.sh --config /secure/path/config.env --follow
```

Aliases `setup zatca-logs` and `stack zatca-logs` dispatch to the same script.
Flags are strictly bounded (`--tail 1..5000`, validated `--since` duration or
RFC3339 timestamp, fixed-string post-redaction `--grep` up to 200 chars), all
configured ZATCA/NATS/DB/SMTP/OTLP secrets are redacted before display or
filtering, and `--with-health` prints container status plus a redacted
`/healthz` readiness summary without exposing `ZATCA_MONITOR_PASSWORD` in
process arguments. The container healthcheck in
`dashboard/docker-compose.zatca.yml` uses an Alpine BusyBox-compatible Basic
Auth `Authorization` header (`--header="Authorization: Basic ..."`) instead of
GNU-only `wget --user/--password` flags.

### Syncing drifted backend NATS credentials across tenants

If `verify-zatca-environment.sh --nats-only` reports Dokku or running-container
`NATS_URL`, `NATS_USER`, `NATS_PASSWORD`, or `host.docker.internal:host-gateway`
drift across tenant backends (for example after rotating NATS credentials in
`config.env`), run the idempotent backend-only sync command:

```bash
# preview what would change without mutating Dokku or restarting containers:
sudo bash ./scripts/deployctl.sh --config /secure/path/config.env nats sync --dry-run

# sync all in-scope *-backend apps, restart/rebuild only affected running containers, and re-verify live:
sudo bash ./scripts/deployctl.sh --config /secure/path/config.env nats sync

# target one tenant only, or also start/restart stopped apps that had drift:
sudo bash ./scripts/deployctl.sh --config /secure/path/config.env nats sync --tenant anime8
sudo bash ./scripts/deployctl.sh --config /secure/path/config.env nats sync --include-stopped
```

`scripts/sync-tenant-nats.sh` (also reachable via `deployctl fleet sync-nats`)
validates `config.env` NATS settings and security gates before changing any
app, skips already-synced running backends, leaves stopped apps stopped after
updating their Dokku config (unless `--include-stopped` is passed), uses
`dokku ps:rebuild` when `host-gateway` was missing and `dokku ps:restart` when
only NATS config changed, never touches frontends/databases/images, redacts
`NATS_PASSWORD` from all output, and runs `verify-zatca-environment.sh --nats-only`
afterwards (skip with `--no-verify` or `--no-restart`). `sync-tenant-nats.sh`
(`nats sync`) is also available in the Dashboard UI via the Scripts catalog,
Fleet header quick actions (`Sync NATS`), and per-tenant Quick links
(`Sync NATS`); automatic post-sync verification requires `python3` in the
Dashboard runner image unless `--no-verify` is selected.

### Refreshing the daemon image

`stack restart` restarts the platform and runs daemon setup, but it does not
build daemon source or force-recreate the daemon from a source checkout. To
deploy a daemon revision, set these paths once in the protected deployment
`config.env`:

```bash
ZATCA_DAEMON_SOURCE_DIR=/opt/src/zatca-daemon
ZATCA_DAEMON_SDK_CONTEXT=/opt/private/zatca-sdk
```

Paths can be absolute or relative to the directory containing `config.env`.
The source directory must be a clean Git checkout, and the private SDK
directory must contain `Apps/fatoora`.
Then run the no-argument refresh from any working directory using the script's
deployment-checkout path:

```bash
sudo bash /opt/deployment/scripts/rebuild-zatca-daemon.sh
```

By default, the script reads `config.env` beside the deployment checkout and
derives the exact revision from the clean source checkout's `HEAD`; explicit
`--source-dir`, `--revision`, `--sdk-context`, and `--config` flags remain
available for one-off overrides. The command requires Docker Engine, Docker
Compose V2, BuildKit, Git, and `flock`. It validates the protected daemon
configuration before building, rejects a dirty checkout or a SHA that does not
match `HEAD`, builds without layer cache while pulling current base images,
verifies the image's revision label, and recreates the daemon through the
existing container and queue-health checks. With `--recreate`, setup removes
an existing container whose name exactly matches `ZATCA_DAEMON_CONTAINER`
before Compose starts; it does not remove volumes, and it aborts if it cannot
inspect or remove the container. It does not edit `config.env`, run tenant
database migrations or issue tenant database writes directly, or push an image
to a registry. Once started, the daemon resumes its normal queue processing.

After verification, the new image is assigned to the configured local image
alias. Compose uses `pull_policy: missing`, so later stack operations use that
local image while the alias is present. If replacement or readiness fails, the
command exits nonzero, restores the alias and automatically recreates the
prior daemon container from a retained rollback image when one is available.
Queue volumes are preserved. The output distinguishes a complete rollback from
an alias-restore or readiness failure; it never reports success for the refresh.
If no prior image exists, the output reports that there is no rollback target.

## Server prerequisites

- Linux + Docker Engine
- MySQL on the host (or reachable via `host.docker.internal`)
- Wildcard DNS: `*.app.example.com → server IP`

## Master database migration readiness

Tenant provisioning checks host-MySQL connectivity before backing up or
changing the `zatca_master` schema. The deployment client and Goose use the
same configured account (`MYSQL_ADMIN_USER`/`MYSQL_ADMIN_PASSWORD`, with the
existing `MYSQL_ROOT_USER`/`MYSQL_ROOT_PASSWORD` fallback) and host settings;
hostnames are resolved for each client's execution context. The Goose-bridge
preflight uses the MySQL client, not the Goose binary. Goose then receives the
configured credentials in the MySQL driver's DSN format; do not URL-encode the
username or password.

Connection attempts are bounded to five seconds. A failed connectivity or
authentication check stops provisioning before migration side effects. For an
authentication rejection, verify the configured password and matching MySQL
`user@host` account; do not expose credentials in logs or support reports.

## Tenant company seed readiness

Tenant initialization (`scripts/init-tenant-db.sh`) executes tenant-user MySQL
queries via Docker (`mysql:8.0` with
`--add-host=host.docker.internal:host-gateway`) regardless of
`MYSQL_CLIENT_MODE`, matching Docker-subnet-only tenant grants
(`usr_<tenant>@${MYSQL_TENANT_HOST}`). It verifies the backend's effective
`HOST`/`DBNAME` against the database target it will migrate and seed, and fails
closed if schema verification (required base tables) or seed role/permission
assignment queries fail. It reads the first company row back after the
company/store seed and requires its `tenant_key` to match the master tenant
registry before reporting initialization complete or deploying the backend
image. A conflicting existing tenant key, target mismatch, seed error, or
failed read-back stops deployment without dropping the tenant database or
restoring a backup. Initializer MySQL client connections use a five-second
connect timeout; this does not limit query time. The `Company seed verified`
log is required evidence; a successful migration and table check alone does not
prove that the seed reached the database.

For recovery, compare the non-secret backend `HOST`/`DBNAME` with the
initializer's host/port and derived tenant database, then inspect the tenant
company row and matching `zatca_master.tenant` identity. Correct configuration
or repair the seed only after confirming tenant ownership; rerun the
initializer and preserve the existing database and migration state. The
reported `sudo` hostname, Dokku plugin, and PID-namespace warnings are separate
host/container diagnostics, not evidence that explains a missing company row.

## Runtime BuildIdentity verification

Backend `/healthz` confirms readiness only; it is not proof that the requested
build is running. During new tenant creation, after readiness succeeds,
deployment verifies the running container image against the requested
immutable identity and then compares the backend `/version` identity before
reporting provisioning success. Tenant updates and fleet deployment also use
the shared verifier and report its failure categories without changing their
existing readiness/retry ordering. Failures distinguish a running-image
identity problem, an unavailable `/version` response, and missing or
mismatching identity fields. An image-check failure can occur before
`/version` is requested, so an older generic
`/version`-mismatch message does not identify the actual failure.
The follow-up log proves that RepoDigest metadata is missing and the expected
and runtime image IDs differ, but `/version` was not reached. Dokku may wrap
the source image in a new image ID; because the log has no container ID or
wrapper source label, it cannot prove that explanation or rule out a
stale/extra container. Repeated mutable-tag pulls make tag drift plausible,
but do not prove it.

For tenant creation, if Docker reports no RepoDigest for a running container,
the gate accepts an exact match with the Docker image ID captured from the
resolved immutable image. If Dokku runs a generated wrapper with a different
image ID, it accepts that wrapper only when its `alternate-tags` metadata
contains the expected source digest. Missing or mismatching metadata fails
closed, and raw label text is never logged. A non-empty mismatching RepoDigest
always fails.
Tenant creation now resolves each image to an immutable digest and reads its
BuildIdentity labels from that reference. The backend digest is passed to both
Goose and Dokku; the resolved frontend digest is passed to Dokku. The mutable
requested tag is not re-resolved for image execution after identity
resolution, so it cannot select different content between backend migration
and deployment stages. The historical `anime6` log still cannot distinguish
tag drift from a stale or extra container; a new deployment is needed to
verify that the runtime image IDs match.
The non-production provenance override may relax incomplete labels but must
not continue without an immutable resolved image reference.

Field diagnostics name the missing or differing fields and show only
field-validated values. Do not copy raw `/version` JSON, credentials, tokens,
or credential-bearing URLs into logs or support reports. Hostname, Dokku
plugin, and container warnings remain separate unless evidence connects them
to the identity failure.

If identity verification fails after tenant migrations have run, deployment
refuses to roll back only the backend image and leaves tenant schema/data
untouched. Correct the image or runtime configuration while preserving the
tenant database and migration state. Before any manual image rollback, first
verify that a matching database backup is available. In tenant creation,
failure-state and audit write warnings are reported separately; they do not
replace the primary deployment error.

## Deployment logging and observability

The dashboard emits JSON `log/slog` events by default. Configure
`DASHBOARD_LOG_LEVEL` (`debug`, `info`, `warn`, or `error`) and
`DASHBOARD_LOG_FORMAT` (`json` or `text`) in `config.env`. Request access
events are correlated with Chi request IDs and contain only a route pattern,
status, duration, and normalized client IP; headers, cookies, query values,
and bodies are intentionally excluded. Recovered handler panics return a
generic 500 and log only panic type/request ID, never panic values or stacks.
The optional collector uses a pinned read-only Docker socket proxy behind a
pinned path-filter proxy; Alloy does not mount or directly reach the host
socket. Shell file logging is bounded and disables itself visibly if rotation
or writing fails.

Shell entrypoints add UTC operation fields and bounded failure diagnostics.
See [`docs/observability.md`](docs/observability.md) for the optional,
operator-only Alloy/Loki/Prometheus/Grafana profile, retention defaults, and
resource sizing. The profile collects only explicitly labelled dashboard
containers, not raw tenant application logs. Provisioned dashboards and
alert-triage/startup/uptime runbooks are linked from that document; alert
delivery remains opt-in and requires an operator-approved egress path.

The separate OpenObserve deployment-only pilot is documented in
[`docs/runbooks/openobserve-pilot.md`](docs/runbooks/openobserve-pilot.md).
It uses its own Compose file/profile (`dashboard/docker-compose.openobserve.yml`),
private loopback publication (OpenObserve UI on `127.0.0.1:5080` and read-only
Dozzle live container log/crash companion on `127.0.0.1:8089`), persistent
storage, disk-backed OTLP gateway queues, and native credentials file. Alloy
collects allow-listed logs from the dashboard, tenant apps, platform services
(`zatca-daemon`, `nats`, `dokku`), container crash/OOM lifecycle events, and
optional host Nginx JSON logs (`OBS_NGINX_LOG_DIR`), with optional NATS
JetStream (`--profile openobserve-nats`) and MySQL `performance_schema`
(`--profile openobserve-mysql`) exporters. The OpenObserve Alloy pipeline
preserves trusted container `service_name` values (without overwriting them
with `otel-collector`), forwards bounded canonical log/trace correlation fields
(`actor_id`, `user_role`, `branch_id`, `erp_doc_type`, `erp_doc_id`, `pos_id`,
`bill_request_id`, `db_name`), and scopes secret-key drops to real credential
keys so normal diagnostic logs are not dropped. Tenant application and ZATCA daemon
trace wiring remain off by default and are enabled only with
`OPENOBSERVE_TENANT_TELEMETRY_ENABLED=true`; the scripts attach apps to the
fixed internal network and configure private OTLP traces without copying
OpenObserve credentials into tenant apps. Optional `OBSERVABILITY_UI_URL` and
`DOZZLE_UI_URL` settings add external admin deep-links to the dashboard Fleet
header and per-tenant Quick links without proxying telemetry through Go.

## Initial setup

```bash
git clone <this-repo> /opt/deployment
cd /opt/deployment
cp config.env.example config.env
$EDITOR config.env

sudo ./scripts/setup.sh
sudo ./scripts/deployctl.sh setup dev-tenant        # creates the one dev tenant
```

`setup-dev-tenant.sh` accepts `--config` / `--env-file` (failing closed if an
explicit path is missing) and forwards `--config` to `create-tenant.sh`,
`set-tenant-image.sh`, and `deploy-all.sh`.

## ZATCA secret generation

From the repository root, run `bash scripts/generate-zatca-secrets.sh` to
create or fill `.env`. The script only operates on `.env` in the current
directory and rejects target-path arguments.

The script generates `ZATCA_DB_PASSWORD`, `NATS_PASSWORD`,
`ZATCA_ENCRYPT_KEY`, and `ZATCA_MONITOR_PASSWORD` without printing their
values. It fills only missing or empty assignments, preserves configured
values (including the encryption key), rejects duplicate assignments and
symlink targets, and sets the resulting file to mode `600`. `.env` is ignored
by Git. Set `ZATCA_DAEMON_IMAGE` manually; firewall and shared-credential
approval values must come from actual verification and review.

## Day-2 operations

| Task | Command |
|---|---|
| Create prod tenant | `sudo ./scripts/deployctl.sh tenant create acme` |
| Manual prod deploy (one client) | `sudo ./scripts/deployctl.sh fleet sync myuser/ifritah-api:v0.0.1 --tenant acme` |
| Manual prod deploy (all clients) | `sudo ./scripts/deployctl.sh fleet sync myuser/ifritah-api:v0.0.1` |
| Pin a tenant to a fixed image | `sudo ./scripts/deployctl.sh tenant pin acme --backend myuser/ifritah-api:v0.0.1` |
| Rollback | `sudo ./scripts/deployctl.sh tenant rollback acme --to myuser/ifritah-api:abc1234` |
| List tenants | `sudo ./scripts/deployctl.sh tenant list` |
| Tenant status | `sudo ./scripts/deployctl.sh tenant status acme` |
| Tail logs | `sudo ./scripts/deployctl.sh tenant logs acme --type backend` |
| Backup | `sudo ./scripts/deployctl.sh fleet backup` |
| Backup (user, protected) | `sudo ./scripts/deployctl.sh tenant backup acme --origin user --owner alice` |
| List backups | `sudo ./scripts/deployctl.sh tenant backups list acme` |
| Delete own backup | `sudo ./scripts/deployctl.sh tenant backups delete acme_20250101_120000 --owner alice` |
| Prune by policy | `sudo ./scripts/deployctl.sh fleet backups prune` |
| Restore / rollback | `sudo ./scripts/deployctl.sh tenant restore acme --from acme_20250101_120000` |
| Restart platform | `sudo ./scripts/deployctl.sh stack restart --env all` |

The old `scripts/*.sh` files remain as readable implementation units and compatibility entrypoints. New operations should be exposed through `deployctl.sh` first.

## Backups, restore & rollback

Every backup is a *set*: a manifest sidecar `<tenant>_<timestamp>.meta.json`
plus its `.tar.gz` (files) and `.sql.gz` (database) artifacts in `BACKUP_DIR`.
The manifest records the **origin**, **owner**, optional user **label**, and
whether the artifacts passed integrity verification (`gzip -t`, `tar -tzf`,
non-empty dump).

- **User backups** (`--origin user`) are protected: the retention policy never
  deletes them. Only the owner (or an operator with `--force`) can delete one.
- **Automatic backups** (`--origin auto`, the default) are retained for
  `BACKUP_RETENTION_DAYS` (default 30) and then pruned by policy.
- **Automatic deploys create a verified backup first.** `auto-pull.sh` takes a
  `--require-verified` backup before redeploying (forwarding `--config` to
  `backup-tenant.sh` and `deploy-all.sh`); if it can't be verified the deploy
  is skipped and retried next cycle. Opt out with
  `AUTO_BACKUP_BEFORE_REDEPLOY=0` (not recommended).
- **Auto-redeploy can be disabled per environment/tenant** by listing tenant
  names in `AUTO_REDEPLOY_DISABLED` or by unchecking the dashboard toggle.
  The dashboard writes `${TENANT_STATE_DIR:-/opt/tenant-state}/<tenant>.json`;
  this directory must be shared with the host poller.
- **Restore/rollback to any version** with `tenant restore <name> --from <id>`.
  It refuses corrupt backups and, by default, takes a fresh verified safety
  backup of the current state first so the restore itself is reversible.

Backups are managed only through the allow-listed `manage-backups.sh` /
`restore-tenant.sh` scripts (surfaced in the dashboard Scripts page). There is
no arbitrary shell surface.

## Bootstrapping the app repos

```bash
# In the backend repo:
cp -r /opt/deployment/templates/backend/. .
cp .env.example .env       # local dev only — never commit
docker compose up          # local dev stack

# In the frontend repo: same with templates/frontend
```

Each app repo CI reads `VERSION`, validates strict `vMAJOR.MINOR.PATCH`, and builds:
- `:vX.X.X` from `VERSION` → primary deploy tag. Re-running CI with the same version overwrites that tag.
- `:<sha>` on every push → immutable reference for rollbacks/debugging.

Backend and frontend releases are component-independent. A release catalog records
the selected image, immutable digest, semantic version, source repository/commit,
and workflow run for each component. When only one component changes, the
unchanged component reuses its previous known-good digest. The dashboard release
picker deploys the exact recorded component refs; CI fails if a component
`VERSION` is lower than its latest GitHub Release tag, while equal is allowed for
overwrite builds.

Release pairs may use the same `VERSION` value when published together, but
tenant deployments do not require backend and frontend versions to match:
component-only updates are supported. CI fails if `VERSION` is lower than the
latest GitHub Release tag; equal is allowed for overwrite builds.

Each app repo also ships a **PR branch-image workflow**
(`.github/workflows/qa-branch-image.yml`, templated in
`templates/{backend,frontend}/.github/workflows/qa-branch-image.yml`). On every
same-repository pull request it builds and pushes two tags to the configured
Docker Hub repo:

- `:pr-<branch-name>` — a safe, branch-derived mutable tag (always the latest
  build for that branch), and
- `:pr-<branch-name>-<shortsha>` — an immutable per-commit reference.

The dashboard's searchable image selector lists these tags straight from Docker
Hub for the configured account, showing only tags present in **both** the
backend and frontend repos so a branch build is only offered when both apps
have a matching image.

The regular deploy workflow also publishes the mutable `:dev` alias whenever
the source branch is `dev`, alongside the immutable commit-SHA tag. This keeps
the poller and dashboard's default development selection aligned across both
app repositories.

Dashboard images embed a non-secret build version and commit identity. The
published image exposes it through `/version`, the dashboard footer, and
`/healthz` response headers; its embedded web-bundle digest covers templates and
static assets so mixed UI bundles can be detected before publication.

## GitHub secrets to set in each app repo

| Secret | Required | Notes |
|---|---|---|
| `DOCKERHUB_USERNAME` | yes | |
| `DOCKERHUB_TOKEN` | yes | Docker Hub access token |
| `WEBHOOK_URL_DEV` | optional | for instant dev deploy |
| `WEBHOOK_SECRET` | optional | must match `WEBHOOK_SECRET` in `config.env` |

Polling (cron + `auto-pull.sh`) is the safety net and works without any webhook.
`setup.sh` installs and verifies the cron entry when Docker Hub is configured;
`status.sh` reports `active`, `absent`, or `error` with an actionable
diagnostic. Webhook and polling share the canonical
`/var/lib/auto-pull/<type>-<tag>.digest` state. A targeted webhook records only
the targeted tenant/component marker, so polling other tenants still compares
against the previous global digest. An all-tenant webhook records the global
marker only when `deploy-all.sh` reports every eligible tenant successful.
State updates are locked and written atomically only after deployment succeeds;
duplicate webhook deliveries are therefore safe to retry. Legacy
`<type>.digest` files remain readable for the configured `DEV_TAG`. Both
`auto-pull.sh` and `webhook-server.sh` accept `--config` / `--env-file`
(failing closed if an explicit path is missing) and forward `--config` to
downstream scripts (`backup-tenant.sh` and `deploy-all.sh` for `auto-pull.sh`;
`deploy-all.sh` for `webhook-server.sh`).

## Tenant image provenance and migration safety

`update-tenant.sh` and `deploy-all.sh` resolve every requested tag to a full
OCI repository digest before changing Dokku. The canonical runtime contract is:

`APP_IMAGE_VERSION`, `APP_IMAGE_COMMIT`, `APP_IMAGE_CHANNEL`, `APP_IMAGE_REF`,
`APP_IMAGE_DIGEST`, `APP_WORKFLOW_RUN_ID`, `APP_WORKFLOW_RUN_URL` (optional),
and `APP_BUILT_AT`. `APP_IMAGE_REF` is always the full repository plus tag;
`APP_IMAGE_DIGEST` is the independently observed immutable `sha256` digest.
`APP_DEPLOYED_AT` is deployment metadata, not build identity. Legacy aliases
(`APP_VERSION`, `APP_COMMIT`, `APP_BUILD_CHANNEL`, `APP_WORKFLOW_RUN`,
`APP_CREATED`, and related names) are written and read only for migration.

BuildIdentity uses the standard OCI labels
`org.opencontainers.image.version`, `org.opencontainers.image.revision`,
`org.opencontainers.image.source`, and `org.opencontainers.image.created`,
plus canonical custom labels `com.ifritah.build.channel`,
`com.ifritah.build.image_ref`, `com.ifritah.build.workflow_run_id`, and
`com.ifritah.build.workflow_run_url`. Workflow run IDs are numeric; the URL is
optional. Deployment verifies the image's RepoDigest explicitly and release
readiness uses the same identity validator. Older label aliases are accepted
only as a migration path.

After the swap, the app's `/version` response must report the same identity.
The last verified identity is stored per component in `zatca_master.tenant`;
failed attempts are recorded in `tenant_deployment_audit` without replacing
the last-known-good fields. Backend updates replay the migrations bundled in
the target image before the Dokku swap. A migration or verification failure
therefore cannot be reported as a successful deployment, and a later
component failure restores earlier components where a prior image exists.

The checks require a running Docker daemon, a reachable Dokku container,
`curl` or `wget` inside the Dokku container, and MySQL access for the master
database. These checks are intentionally not exercised as live deployments by
the repository tests. `TENANT_PROVENANCE_OVERRIDE=1` is accepted only with a
non-production `DEPLOY_ENV` and is intended for local/test images only.
