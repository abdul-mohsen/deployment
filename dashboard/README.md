# Dokku Control Plane

Argo-CD-inspired web UI for the Dokku tenants on this server.

- Application grid with Health, Sync, Live, and Desired state
- Per-app actions: start / stop / restart / rebuild
- Tenant-first actions: select a tenant, then update version / restart / stop / delete
- Compatible version picker: one release tag maps to backend and frontend images
- Release notes page with broken-version status
- Live log streaming (SSE) + durable ring-buffer logs/activity + downloadable dump
- Grouped command index (read-only/status, deployment/lifecycle, backup/restore,
  cleanup/deletion) with impact and confirmation cues
- Durable activity history for tenant, app, and command operations
- Command forms backed by `scripts/deployctl.sh` with streamed output
- Built-in ZATCA/NATS actions: `logs-zatca-daemon.sh` (`zatca logs`),
  `sync-tenant-nats.sh` (`nats sync`), and `verify-zatca-environment.sh`
  (`stack verify`) in the Scripts catalog, Fleet header quick actions
  (`Sync NATS`, `Verify ZATCA`), and per-tenant Quick links (`Sync NATS`,
  `Verify NATS`)
- Command output and tenant activity panels show idle/running/success/failure
  states, retain the most recent 200 browser-side activity lines across
  refreshes (an interrupted run is shown as failed), support server-backed
  **Refresh** / **Clear** controls (`POST /api/tenants/{name}/activity/clear`,
  `POST /api/scripts/{name}/activity/clear`), and emit periodic SSE keepalive
  heartbeats (`: keepalive`) during long-running operations so reverse proxies
  do not drop idle streams
- Command palette (Ctrl/Cmd+K)
- Single-admin login (bcrypt) with signed cookie session
- Public `/version` build metadata endpoint and footer identity

The live app log pane is bounded in the browser to the newest 2,000 lines and
1 MiB of UTF-8 text. Older lines are evicted as new output arrives; an
individual line larger than the byte cap is truncated to fit. Log text is
rendered through DOM text nodes, so ANSI escape sequences and other untrusted
characters remain inert, while HTTP(S) URLs stay clickable. The server-side
`LOG_BUFFER_LINES` ring buffer remains the source for initial snapshots and
downloads. Run the deterministic browser regression with
`cd e2e && npm run test:log-retention` from the dashboard directory.

## Deployment model

One container per environment (dev box, prod box). The container mounts
`/var/run/docker.sock` and shells out via `docker exec dokku dokku ...`, so
no SSH keys, no Dokku CLI install inside the dashboard image, no extra
runtime besides the docker socket.

## Configuration

| Var                   | Required | Default         |
| --------------------- | -------- | --------------- |
| `ADMIN_USER`          | yes      | —               |
| `ADMIN_PASSWORD_HASH` | yes      | — (bcrypt)      |
| `DASHBOARD_ENV`       | no       | `dev`           |
| `LISTEN`              | no       | `:8080`         |
| `DOCKER_BIN`          | no       | `docker`        |
| `DOKKU_CONTAINER`     | no       | `dokku`         |
| `BASE_DOMAIN`         | no       | `dev.ifritah.com` |
| `PUBLIC_PROTOCOL`     | no       | `http` in dev, `https` in prod |
| `SESSION_KEY`         | no       | random per boot |
| `LOG_BUFFER_LINES`    | no       | `2000`          |
| `LOG_DIR`             | no       | `/opt/dashboard-logs` |
| `TENANT_STATE_DIR`    | no       | `/opt/tenant-state` |
| `BACKUP_DIR`          | no       | `/opt/tenant-backups` |
| `STORAGE_ROOT`        | no       | `/opt/tenant-data` |
| `COOKIE_SECURE`       | no       | `false`         |
| `DASHBOARD_SNAPSHOT_WORKERS` | no | `8`             |
| `DASHBOARD_ENV_FILE`  | no       | —               |
| `TENANT_NAME_PREFIX`  | no       | —               |
| `STORAGE_ROOT`        | no       | `/opt/tenant-data` |
| `MYSQL_HOST`          | no       | `127.0.0.1`   |
| `MYSQL_PORT`          | no       | `3306`        |
| `MYSQL_ADMIN_USER`     | no       | `dokku_admin`  |
| `MYSQL_ADMIN_PASSWORD` | no       | —             |
| `MIGRATION_DB_USER`     | no       | falls back to `MYSQL_ADMIN_USER` |
| `MIGRATION_DB_PASSWORD` | no       | falls back to `MYSQL_ADMIN_PASSWORD` |
| `BACKUP_BEFORE_MIGRATION` | no    | `1`            |
| `MIGRATION_STATUS_INTERVAL` | no | `5m`           |
| `OBSERVABILITY_UI_URL`  | no      | — (optional OpenObserve base URL, `http`/`https` only) |
| `DOZZLE_UI_URL`         | no      | — (optional Dozzle base URL, `http`/`https` only) |

`MYSQL_ADMIN_USER` and `MYSQL_ADMIN_PASSWORD` identify the least-privileged
deployment account used for direct MySQL operations. They do not need to be
the MySQL root credentials. `MYSQL_ROOT_USER` and `MYSQL_ROOT_PASSWORD` remain
accepted as legacy fallbacks for existing installations.

`MIGRATION_DB_USER` and `MIGRATION_DB_PASSWORD` are optional dedicated schema
credentials. They must have DDL access scoped to tenant databases. If omitted,
schema replay uses the deployment account, then the tenant application account
for legacy compatibility. The migration ledger is verified immediately after
creation; missing tables or insufficient privileges are reported explicitly.

Backend image migrations run before backend image swaps and require a verified
backup by default. The tenant page reports the migration ledger status and
supports an immediate per-tenant check. Set `MIGRATION_STATUS_INTERVAL` to
control the background check interval; values below 30 seconds use the default.
An image without a readable migrations directory is rejected instead of being
treated as migration-free.

Version picker values are Docker image tags. Full tenant flows (create, update, and
tenant sync) default to `dev`, because that tag is published for both apps in the
branch-image workflow. The picker also supports release, channel, branch, and PR tags;
select a tag marked `both repos` for a full tenant flow:

```sh
BACKEND_IMAGE=ssdawweq/ifritah-api
FRONTEND_IMAGE=ssdawweq/ifritah-web
APP_IMAGE_VERSIONS=v0.0.1
APP_IMAGE_VERSION_DEFAULT=dev
# APP_IMAGE_VERSION_DEFAULT=v0.0.1  # omit in dev to default to dev
```

Role-specific actions (database init, deploy, rollback, and image pinning)
identify the backend or frontend target and may use a tag published only for
that repository. The dashboard rejects missing or incompatible tags before
starting a runner. Database init (`scripts/init-tenant-db.sh`) executes
tenant-user MySQL queries via Docker (`mysql:8.0` with
`--add-host=host.docker.internal:host-gateway`) to match Docker-subnet-only
tenant grants (`usr_<tenant>@${MYSQL_TENANT_HOST}`), and fails closed if schema
verification or seed role assignment queries fail.

Use `TENANT_NAME_PREFIX` when dev and prod dashboards share one server or MySQL. Canonical formula: with `TENANT_NAME_PREFIX=dev-`, creating tenant `acme` creates Dokku apps `dev-acme-backend` / `dev-acme-frontend`, URL `dev-acme.<BASE_DOMAIN>`, and database `tenant_dev_acme` (hyphens become underscores). Use `TENANT_NAME_PREFIX=prod-` for prod so prod creates `tenant_prod_acme` instead. `dashboard/docker-compose.dev.yml` forwards `TENANT_NAME_PREFIX` when set in the host environment and falls back to `install.env` / `config.env` when unset. When `TENANT_NAME_PREFIX` (or an explicit `TENANT_DB_PREFIX=tenant_dev_` / `tenant_prod_`) is set in `config.env`, `zatca-daemon` automatically scopes tenant discovery to matching `db_name` rows in `zatca_master`. For two dashboards on one server, set `TENANT_NAME_PREFIX` in each dashboard's `dashboard.env` and either point each dashboard/daemon at its own `DEPLOY_CONFIG_FILE` or set `TENANT_DB_PREFIX` explicitly for the daemon.

The tenant details page reads the deployed `APP_IMAGE_VERSION` from the
running app, so the Sync form remains on the selected tag instead of falling
back to a catalog placeholder.

The per-tenant auto-redeploy toggle is persisted as
`<TENANT_STATE_DIR>/<tenant>.json`. When `auto-pull.sh` runs on the host, mount
the same directory into the dashboard container so a disabled tenant is not
redeployed by the poller. `auto-pull.sh`, `setup-dev-tenant.sh`, and
`webhook-server.sh` accept `--config` / `--env-file` (failing closed if an
explicit path is missing) and forward `--config` to their downstream script
calls (`backup-tenant.sh`, `deploy-all.sh`, `create-tenant.sh`, and
`set-tenant-image.sh`).

Backup, restore, and tenant lifecycle commands run in sidecar containers. The
`BACKUP_DIR` and `STORAGE_ROOT` host paths must be mounted into the dashboard
container and be writable by the runner so file archives and restores persist
on the server. Before executing `scripts/deployctl.sh`, the runner stages
`scripts/`, `dashboard/docker-compose*.yml` into `/tmp/dep/dashboard/`, and
`config.env`/`install.env` (stripping CRLF). Both `sync-tenant-nats.sh`
(`nats sync`) and `verify-zatca-environment.sh` (`stack verify`) are available
in the Scripts catalog, Fleet header quick actions, and per-tenant Quick links;
ensure the runner image (`SCRIPT_RUNNER_IMAGE`) provides `python3` for
`verify-zatca-environment.sh --nats-only` and post-sync verification, and a
`mysql` CLI for `--db-only`.

`BASE_DOMAIN` is a hostname only (for example, `ifritah.com`), and
`PUBLIC_PROTOCOL` is the one scheme used for generated tenant/site links and
frontend API URLs. Production rejects `localhost`, `localtest.me`, loopback
domains, and HTTP public URLs; local development may use `http` and local
hostnames.

When the dashboard can read `DEPLOY_CONFIG_FILE` (normally
`/opt/deployment/config.env`), its `BASE_DOMAIN` and `PUBLIC_PROTOCOL` values
override stale values inherited from Compose's `dashboard.env`. This keeps
generated links tied to current deployment configuration instead of persisted
Dashboard environment state. Recreate the Dashboard after changing the file.

`LOG_DIR` is a persistent, writable directory mounted by both Compose
profiles. The dashboard stores application log lines and recent operation
activity as private JSONL files there, then reloads them on startup. Keep this
directory on durable server storage and include it in the server backup policy.
`STORAGE_ROOT` is mounted into script runner sidecars so user-created and
automatic backups include tenant persistent files. Set the `MYSQL_*` values in
the dashboard environment when SQL backups or accounting exports are enabled.

Publishing `BACKEND_IMAGE:v0.0.1` and `FRONTEND_IMAGE:v0.0.1` makes `v0.0.1` selectable as a compatible pair. Re-pushing without changing `VERSION` overwrites that same image tag; increment `VERSION` only for a new feature or bug-fix release.

Release notes are best kept in GitHub Releases, then mirrored into `dashboard/releases.json` for the server dashboard, or into `APP_IMAGE_RELEASES_FILE` when set. A release is not ready from a tag string alone: both components must have an immutable digest and OCI version/revision identity validated against the selected image manifests. Broken status is still added when a deployed app is unhealthy. The versioned file shape is:

```json
{
  "schema_version": 1,
  "releases": [{
    "id": "vX.X.X",
    "channel": "stable",
    "title": "Short release title",
    "notes": ["Human-written release note."],
    "components": {
      "backend": {
        "image": "owner/api:vX.X.X",
        "digest": "sha256:<64 hex characters>",
        "version": "vX.X.X",
        "source_commit": "<git sha>",
        "repository": "owner/backend",
        "workflow_run": "123"
      },
      "frontend": {
        "image": "owner/web:vX.X.X",
        "digest": "sha256:<64 hex characters>",
        "version": "vX.X.X",
        "source_commit": "<git sha>",
        "repository": "owner/frontend",
        "workflow_run": "456"
      }
    }
  }]
}
```

Generate or validate a catalog deterministically without Docker credentials:

```sh
go run ./cmd/release-manifest generate -input release.json -previous releases.json -output releases.json
go run ./cmd/release-manifest validate -manifest releases.json
```

`validate -dockerhub` additionally checks Docker Hub tag/digest and OCI config
labels. A failed or unavailable remote check remains `not-ready`; remote checks
are runtime-only when the registry is private or unreachable. A release input
may omit the unchanged component only when `-previous` supplies its last
known-good digest.

The equivalent shell workflow uses the same command vocabulary:

```sh
sudo ./scripts/deployctl.sh tenant status acme
sudo ./scripts/deployctl.sh tenant update acme --backend-image repo/ifritah-api:v0.0.1 --frontend-image repo/ifritah-web:v0.0.1
sudo ./scripts/deployctl.sh fleet sync repo/ifritah-api:v0.0.1 --type backend --tenant acme
```

## Local perf check

With a local Dokku container and at least 10 tenant pairs:

```sh
DASHBOARD_LOCAL_DOKKU_PERF=1 go test ./internal/web -run TestLocalDokkuSnapshotTenTenants -count=1 -v
```

The dashboard grid uses cached snapshots and a bounded parallel summary collector. Increase `DASHBOARD_SNAPSHOT_WORKERS` only if the host can handle more concurrent Docker inspect work.

Health data keeps lifecycle state separate from the HTTP probe. The legacy
`state` and `http` app fields remain available; new API/SSE fields include
`lifecycle_state`, `probe.status`, `probe.http_code`, `probe.checked_at`,
`probe.error`, and `probe.unavailable_reason`. HTTP `404` is an HTTP result,
while HTTP `000` is shown with the probe failure or unavailable reason rather
than being treated as a lifecycle state. Snapshot events also expose
`dokku_status`, `dokku_checked_at`, and `dokku_error`; the legacy `healthy`
boolean remains available.
`GET /api/status` returns the cached status snapshot. It keeps the legacy
`image`, `version`, and `http` fields and adds separate liveness, internal
health, external routing, and provenance results. Each app includes an
`identity` object with the non-secret channel, version, full/short commit,
source image ref, resolved digest, workflow run, deployment time, and
verification status. A `000` result includes an actionable `reason`; a stale
snapshot is reported with `status: "stale"` rather than being treated as live.

Generate a password hash:

```sh
go run ./cmd/hashpw 'your-password'
# -> $2a$10$....
```

Set `DASHBOARD_ENV_FILE` to a writable mounted copy of `dashboard.env` to enable password changes from the UI. The production compose file mounts `./dashboard.env` at `/app/dashboard.env` and writes the new `ADMIN_PASSWORD_HASH` there.

The dashboard stores application logs and lifecycle activity as private JSONL
files under `LOG_DIR`; mount that directory on durable storage to retain the
history across dashboard restarts.

Generate a session key (so sessions survive restarts):

```sh
openssl rand -hex 32
```

## Run locally (dev)

```sh
# First run: create the ignored OpenObserve credentials file and edit its
# operator credentials/token.
cp observability/openobserve.env.example observability/openobserve.env
chmod 600 observability/openobserve.env

# dev-up.sh derives SCRIPTS_HOST_PATH, rebuilds the dashboard, and restarts
# the dashboard plus the OpenObserve + Dozzle profile in one command.
bash ./dev-up.sh
# Dashboard:   http://localhost:8088
# OpenObserve: http://127.0.0.1:5080
# Dozzle:      http://127.0.0.1:8089
# Login: admin / admin   (override via ADMIN_USER / ADMIN_PASSWORD_HASH env)
```

The OpenObserve services are defined in
`docker-compose.openobserve.yml`, not `docker-compose.dev.yml`. The script
starts them with the `openobserve` profile. List their status with:

```sh
docker compose --env-file observability/openobserve.env \
  -f docker-compose.openobserve.yml --profile openobserve ps
```

For one-command, read-only startup diagnostics:

```sh
cd ..
bash scripts/diagnose-openobserve.sh
```

The diagnostic script prints OpenObserve service status, startup logs, and
healthcheck output. It does not start, stop, recreate, or print env values.

To invoke Compose directly, provide the host checkout path explicitly:

```sh
SCRIPTS_HOST_PATH="$(cd .. && pwd)" docker compose -f docker-compose.dev.yml up --build
```

The dashboard talks to whatever container is named `dokku` on the **same Docker
daemon as the host's socket**. If you don't have a Dokku container locally, the
UI still loads but the apps grid will be empty and the Dokku pill will say
`down` — that proves the container, network, auth, and live updates work.

## Deploy on a server

```sh
cd /opt/deployment/dashboard
cp docker-compose.prod.yml /opt/dashboard/
cat > /opt/dashboard/dashboard.env <<EOF
ADMIN_USER=admin
ADMIN_PASSWORD_HASH=$(go run ./cmd/hashpw 'pick-something-strong')
SESSION_KEY=$(openssl rand -hex 32)
TENANT_NAME_PREFIX=prod-
EOF
# Set BASE_DOMAIN and PUBLIC_PROTOCOL in /opt/deployment/config.env.
cd /opt/dashboard
docker compose -f docker-compose.prod.yml up -d --build
```

Then expose it via Dokku just like any other app, e.g. as `admin-prod`:

```sh
dokku apps:create admin-prod
dokku ports:set admin-prod http:80:8080
dokku domains:set admin-prod admin.prod.ifritah.com
dokku letsencrypt:enable admin-prod
```

(Or front it with the host's nginx — the container already binds to
`127.0.0.1:8080`.)

## Security notes

- `/var/run/docker.sock` is **root-equivalent** on the host. Treat the
  dashboard like sudo: strong password, short-lived sessions, TLS in front.
- `SESSION_KEY` controls cookie integrity — set it to a stable 32-byte hex
  value or every restart logs everyone out.
- Password changes rewrite `ADMIN_PASSWORD_HASH` in `DASHBOARD_ENV_FILE`; keep
  that file writable only by the dashboard container and server admins.
- The container does not need its own `dokku` user; commands execute inside
  the dokku container via `docker exec`.

## Build identity

Published dashboard images carry separate channel, Docker tag, semantic
version, image reference, commit, workflow, and build-time fields. The image
workflow publishes `latest`, `prod`, and immutable short/full commit tags,
then verifies the published manifest and OCI labels before it succeeds.
Operators can inspect the image identity and mounted deployment-script revision
at `/version` or `/api/build-info`. Production script execution is refused when
the two revisions differ or either revision is unknown.
`/healthz` keeps its plain `ok` response and adds the version and commit in
headers. The deployment startup script resolves the pulled manifest digest
and passes it to the running container, so the dashboard can be traced from
the selected tag to the exact image.
