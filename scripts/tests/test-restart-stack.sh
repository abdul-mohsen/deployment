#!/usr/bin/env bash
# Local test for the changes in fix/auto-ensure-dokku.
# Uses an alpine container as a stand-in for "dokku" so we can exercise
# ensure_dokku_running / restart-stack.sh without needing a real Dokku install.
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$REPO_DIR"

PASS() { echo "PASS: $*"; }
FAIL() { echo "FAIL: $*"; exit 1; }

echo "=== 1. bash -n on changed scripts ==="
for f in scripts/lib.sh scripts/setup-dokku.sh scripts/setup.sh scripts/restart-stack.sh scripts/create-tenant.sh scripts/init-tenant-db.sh scripts/verify-mysql.sh scripts/list-tenants.sh scripts/tail-logs.sh scripts/update-tenant.sh scripts/rollback-tenant.sh scripts/remove-tenant.sh scripts/cleanup-broken-tenant.sh scripts/backup-tenant.sh scripts/deploy-all.sh scripts/set-tenant-image.sh scripts/setup-dev-tenant.sh scripts/auto-pull.sh scripts/post-merge-cleanup.sh; do
    bash -n "$f" && PASS "syntax $f" || FAIL "syntax $f"
done

echo
echo "=== 2. setup-dokku.sh reads install.env ==="
[ -f install.env ] && cp install.env install.env.bak
trap '[ -f install.env.bak ] && mv install.env.bak install.env || rm -f install.env' EXIT
cat > install.env <<EOF
DOKKU_PORT=18082
DOKKU_HOSTNAME=test.example.com
EOF

# Inject a fake `docker` to short-circuit before any real container ops.
STUB_DIR="$(mktemp -d)"
cat > "$STUB_DIR/docker" <<'STUB'
#!/usr/bin/env bash
if [ "$1" = "--version" ]; then echo "Docker (stub)"; exit 0; fi
if [ "$1" = "ps" ]; then exit 0; fi  # pretend no dokku container
if [ "$1" = "run" ]; then
    echo "STUB-DOCKER-RUN: $*" >&2
    exit 99   # bail out before any wait loop
fi
exit 0
STUB
chmod +x "$STUB_DIR/docker"

OUT="$(PATH="$STUB_DIR:$PATH" bash scripts/setup-dokku.sh 2>&1 || true)"
echo "$OUT" | grep -q '18082->80' && PASS "DOKKU_PORT from install.env honored" \
    || { echo "$OUT"; FAIL "expected '18082->80' in setup-dokku.sh output"; }
echo "$OUT" | grep -q -- '-p 443:443' \
    && { echo "$OUT"; FAIL "setup-dokku.sh must not publish 443"; } \
    || PASS "setup-dokku.sh does not publish 443"

echo
echo "=== 3. setup scripts do not manually reload nginx ==="
if grep -R -n -E 'sv reload /etc/service/nginx|nginx -s reload' scripts/setup-dokku.sh scripts/setup.sh; then
    FAIL "setup scripts should not manually reload nginx inside dokku"
else
    PASS "no manual nginx reload in setup scripts"
fi

echo
echo "=== 4. ensure_dokku_running prints log on failure ==="
# Source lib.sh and invoke ensure_dokku_running with stub docker that pretends
# the container exists but is stopped, and `docker start` fails.
cat > "$STUB_DIR/docker" <<'STUB'
#!/usr/bin/env bash
case "$1 $2" in
    "ps -a")       echo dokku ;;
    "ps --format") ;; # no running containers
    "start"*)      exit 1 ;;   # simulate start failure
    "logs"*)       echo "FAKE-DOKKU-LOG: oom killed" ;;
    *)             ;;
esac
STUB
OUT="$(PATH="$STUB_DIR:$PATH" bash -c "source scripts/lib.sh; ensure_dokku_running" 2>&1 || true)"
echo "$OUT" | grep -q 'FAKE-DOKKU-LOG' && PASS "log dumped on start failure" \
    || { echo "$OUT"; FAIL "expected log dump"; }

echo
echo "=== 4b. ensure_dokku_running preserves custom CONFIG_FILE variables ==="
CFG_ISO_REPO="$STUB_DIR/config-isolation-repo"
mkdir -p "$CFG_ISO_REPO/scripts" "$CFG_ISO_REPO/bin"
cp scripts/lib.sh "$CFG_ISO_REPO/scripts/lib.sh"
cat > "$CFG_ISO_REPO/config.env" <<'CFG'
MYSQL_HOST=repo-mysql
NATS_URL=nats://repo-nats:4222
BASE_DOMAIN=repo.example.com
TENANT_NAME_PREFIX=prod-
DOKKU_CONTAINER=dokku-repo
DOKKU_PORT=19999
DOKKU_HOSTNAME=repo.example.com
CFG
cat > "$CFG_ISO_REPO/install.env" <<'INST'
MYSQL_HOST=install-mysql
NATS_URL=nats://install-nats:4222
BASE_DOMAIN=install.example.com
TENANT_NAME_PREFIX=inst-
DOKKU_CONTAINER=dokku-install
DOKKU_PORT=19998
DOKKU_HOSTNAME=install.example.com
INST
cat > "$CFG_ISO_REPO/config.dev.env" <<'DEVCFG'
MYSQL_HOST=dev-mysql
NATS_URL=nats://dev-nats:4222
BASE_DOMAIN=dev.example.com
TENANT_NAME_PREFIX=dev-
DOKKU_CONTAINER=dokku-dev
DOKKU_PORT=18888
DOKKU_HOSTNAME=dev.example.com
DEVCFG
cat > "$CFG_ISO_REPO/scripts/setup-dokku.sh" <<'SETUPSTUB'
#!/usr/bin/env bash
echo "SETUP_DOKKU port=${DOKKU_PORT:-} host=${DOKKU_HOSTNAME:-}" >> "${SETUP_TRACE_FILE:?}"
SETUPSTUB
chmod +x "$CFG_ISO_REPO/scripts/setup-dokku.sh"
cat > "$CFG_ISO_REPO/bin/docker" <<'STUB'
#!/usr/bin/env bash
if [ "${1:-}" = "ps" ]; then
    [ -n "${STUB_RUNNING_CONTAINER:-}" ] && echo "$STUB_RUNNING_CONTAINER"
    exit 0
fi
exit 0
STUB
chmod +x "$CFG_ISO_REPO/bin/docker"

OUT="$(PATH="$CFG_ISO_REPO/bin:$PATH" STUB_RUNNING_CONTAINER=dokku-dev bash -c '
    set -euo pipefail
    source "$1/scripts/lib.sh"
    CONFIG_FILE="$1/config.dev.env"
    source "$CONFIG_FILE"
    ensure_dokku_running
    printf "MYSQL_HOST=%s\nNATS_URL=%s\nBASE_DOMAIN=%s\nTENANT_NAME_PREFIX=%s\nDOKKU_CONTAINER=%s\nDOKKU_PORT=%s\n" \
        "$MYSQL_HOST" "$NATS_URL" "$BASE_DOMAIN" "$TENANT_NAME_PREFIX" "$DOKKU_CONTAINER" "$DOKKU_PORT"
' _ "$CFG_ISO_REPO" 2>&1)"
echo "$OUT" | grep -qx 'MYSQL_HOST=dev-mysql' \
    && echo "$OUT" | grep -qx 'NATS_URL=nats://dev-nats:4222' \
    && echo "$OUT" | grep -qx 'BASE_DOMAIN=dev.example.com' \
    && echo "$OUT" | grep -qx 'TENANT_NAME_PREFIX=dev-' \
    && echo "$OUT" | grep -qx 'DOKKU_CONTAINER=dokku-dev' \
    && echo "$OUT" | grep -qx 'DOKKU_PORT=18888' \
    && PASS "ensure_dokku_running preserves sourced custom CONFIG_FILE vars" \
    || { echo "$OUT"; FAIL "ensure_dokku_running clobbered sourced custom CONFIG_FILE vars"; }

OUT="$(PATH="$CFG_ISO_REPO/bin:$PATH" STUB_RUNNING_CONTAINER=dokku-dev bash -c '
    set -euo pipefail
    source "$1/scripts/lib.sh"
    CONFIG_FILE="$1/config.dev.env"
    MYSQL_HOST=caller-mysql
    unset DOKKU_CONTAINER NATS_URL BASE_DOMAIN TENANT_NAME_PREFIX
    ensure_dokku_running
    printf "MYSQL_HOST=%s\nDOKKU_CONTAINER=%s\nBASE_DOMAIN=%s\n" \
        "$MYSQL_HOST" "${DOKKU_CONTAINER:-}" "${BASE_DOMAIN:-UNSET}"
' _ "$CFG_ISO_REPO" 2>&1)"
echo "$OUT" | grep -qx 'MYSQL_HOST=caller-mysql' \
    && echo "$OUT" | grep -qx 'DOKKU_CONTAINER=dokku-dev' \
    && echo "$OUT" | grep -qx 'BASE_DOMAIN=UNSET' \
    && PASS "ensure_dokku_running reads DOKKU_CONTAINER from CONFIG_FILE in subshell without mutating other vars" \
    || { echo "$OUT"; FAIL "ensure_dokku_running failed to read DOKKU_CONTAINER cleanly from CONFIG_FILE"; }

SETUP_TRACE_FILE="$CFG_ISO_REPO/setup-dokku.trace"
: > "$SETUP_TRACE_FILE"
OUT="$(PATH="$CFG_ISO_REPO/bin:$PATH" SETUP_TRACE_FILE="$SETUP_TRACE_FILE" STUB_RUNNING_CONTAINER="" bash -c '
    set -euo pipefail
    source "$1/scripts/lib.sh"
    CONFIG_FILE="$1/config.dev.env"
    MYSQL_HOST=caller-mysql
    BASE_DOMAIN=caller.example.com
    ensure_dokku_running
    printf "MYSQL_HOST=%s\nBASE_DOMAIN=%s\n" "$MYSQL_HOST" "$BASE_DOMAIN"
' _ "$CFG_ISO_REPO" 2>&1)"
grep -qx 'SETUP_DOKKU port=18888 host=dev.example.com' "$SETUP_TRACE_FILE" \
    && echo "$OUT" | grep -qx 'MYSQL_HOST=caller-mysql' \
    && echo "$OUT" | grep -qx 'BASE_DOMAIN=caller.example.com' \
    && PASS "ensure_dokku_running runs setup-dokku.sh with CONFIG_FILE env in subshell without clobbering caller vars" \
    || { echo "$OUT"; cat "$SETUP_TRACE_FILE"; FAIL "ensure_dokku_running setup-dokku.sh subshell isolation failed"; }
rm -rf "$CFG_ISO_REPO"

echo
echo "=== 5. tenant backend is internal-only ==="
if grep -n 'domains:add "$BACKEND_APP" "$TENANT_DOMAIN"' scripts/create-tenant.sh; then
    FAIL "backend must not get the public tenant domain"
else
    PASS "create-tenant does not add public backend domain"
fi
grep -q 'proxy:disable "$BACKEND_APP"' scripts/create-tenant.sh \
    && PASS "create-tenant disables backend proxy" \
    || FAIL "create-tenant must disable backend proxy"
grep -q 'domains:clear "$be"' scripts/post-merge-cleanup.sh \
    && grep -q 'proxy:disable "$be"' scripts/post-merge-cleanup.sh \
    && grep -q 'API_URL="\${public_url}/api"' scripts/post-merge-cleanup.sh \
    && PASS "cleanup removes existing backend public proxy and refreshes frontend URL" \
    || FAIL "cleanup must remove existing backend public proxy"
grep -q 'BASE_DOMAIN="\${BASE_DOMAIN:?BASE_DOMAIN not set in config.env}"' scripts/update-tenant.sh \
    && grep -q 'reconcile_tenant_routing "\$TENANT_NAME"' scripts/update-tenant.sh \
    && grep -q 'domains:clear "\$backend_app"' scripts/lib.sh \
    && grep -q 'APP_DOMAIN="\$tenant_domain"' scripts/lib.sh \
    && grep -q 'API_URL="\${public_url_value}/api"' scripts/lib.sh \
    && PASS "tenant update reconciles persisted routing values" \
    || FAIL "tenant update must reconcile persisted routing values"
grep -q 'reconcile_tenant_routing "\$tenant"' scripts/deploy-all.sh \
    && grep -q 'routing-only' dashboard/internal/web/web.go \
    && PASS "fleet and lifecycle actions reconcile routing before deploy" \
    || FAIL "fleet and lifecycle actions must reconcile routing before deploy"
grep -q 'ensure_tenant_network "$TENANT_NETWORK"' scripts/create-tenant.sh \
    && grep -q 'docker network inspect \$network' scripts/create-tenant.sh \
    && grep -q 'docker network create \$network' scripts/create-tenant.sh \
    && grep -q 'TENANT_NETWORK="${TENANT_APP_NETWORK:-web}"' scripts/create-tenant.sh \
    && grep -q 'find_existing_tenant_network' scripts/create-tenant.sh \
    && ! grep -q 'TENANT_NETWORK="tenant-${TENANT_NAME}"' scripts/create-tenant.sh \
    && ! grep -q 'network:create "\$TENANT_NETWORK" 2>/dev/null || info "Network \$TENANT_NETWORK already exists"' scripts/create-tenant.sh \
    && PASS "create-tenant uses a reusable tenant Docker network" \
    || FAIL "create-tenant must use one reusable Docker network and handle pool exhaustion"
OUT="$({
    awk '/^validate_docker_network_name\(\)/ {printing=1} /^while \[\[/ {exit} printing {print}' scripts/create-tenant.sh
    cat <<'STUB'
log() { echo "[+] $*"; }
warn() { echo "[!] $*"; }
info() { echo "[i] $*"; }
error() { echo "[x] $*" >&2; }
dokku() { [ "$1" = "network:create" ] && return 1; return 1; }
dokku_shell() {
    case "$*" in
        *"docker network inspect tenant-smoke"*) return 1 ;;
        *"docker network create tenant-smoke"*) echo "Error response from daemon: all predefined address pools have been fully subnetted" >&2; return 1 ;;
        *"docker network ls"*) echo "web"; return 0 ;;
        *"docker network inspect web"*) return 0 ;;
        *) echo "unexpected dokku_shell: $*" >&2; return 1 ;;
    esac
}
TENANT_NETWORK=tenant-smoke
ensure_tenant_network "$TENANT_NETWORK"
echo "TENANT_NETWORK=$TENANT_NETWORK"
STUB
} | bash 2>&1)"
echo "$OUT" | grep -q 'all predefined address pools have been fully subnetted' \
    && echo "$OUT" | grep -q 'TENANT_NETWORK=web' \
    && PASS "create-tenant reuses an existing tenant network when Docker pools are exhausted" \
    || { echo "$OUT"; FAIL "create-tenant must locally reproduce and handle Docker address-pool exhaustion"; }


echo
echo "=== 6. restart-stack.sh --help prints usage ==="
bash scripts/restart-stack.sh --help | grep -qi 'restart' && PASS "help works" \
    || FAIL "help missing"

echo
echo "=== 7. restart-stack.sh stops before starting ==="
if grep -q 'docker restart dokku' scripts/restart-stack.sh; then
    FAIL "restart-stack must not use docker restart dokku"
else
    PASS "restart-stack avoids docker restart"
fi
grep -q 'docker compose -f "$compose_file" down --remove-orphans' scripts/restart-stack.sh \
    && PASS "dashboard compose is stopped before start" \
    || FAIL "dashboard compose down is required"
grep -q 'docker stop --time "$DOKKU_STOP_SECONDS" dokku' scripts/restart-stack.sh \
    && PASS "dokku stop has explicit timeout" \
    || FAIL "dokku stop must use an explicit timeout"
grep -q 'docker kill dokku' scripts/restart-stack.sh \
    && PASS "dokku stop has kill fallback" \
    || FAIL "dokku stop must have a kill fallback"
grep -q 'dokku stopped' scripts/restart-stack.sh \
    && PASS "dokku stop prints completion" \
    || FAIL "dokku stop must print a completion line"
grep -q 'dokku_https_port' scripts/restart-stack.sh \
    && grep -q 'old unsupported 443 publish' scripts/restart-stack.sh \
    && PASS "old 443 publish triggers dokku recreate" \
    || FAIL "restart-stack must recreate old 443-published dokku containers"
grep -q 'docker compose -f "$compose_file" down --remove-orphans' scripts/restart-stack.sh \
    && grep -q 'run_with_timeout "$COMMAND_TIMEOUT_SECONDS"' scripts/restart-stack.sh \
    && PASS "dashboard compose down is bounded" \
    || FAIL "dashboard compose down must be bounded"

echo
echo "=== 8. restart-stack.sh accepts --env all ==="
bash scripts/restart-stack.sh --help | grep -q -- '--env all' \
    && PASS "help documents --env all" \
    || FAIL "help must document --env all"

echo
echo "=== 9. restart-stack.sh rejects unknown env ==="
OUT="$(bash scripts/restart-stack.sh --env staging 2>&1 || true)"
echo "$OUT" | grep -q "must be 'dev', 'prod', or 'all'" \
    && PASS "rejects unknown env" \
    || { echo "$OUT"; FAIL "should reject --env staging"; }

echo
echo "=== 10. stopped dokku with unavailable docker port is restarted ==="
STATE_FILE="$STUB_DIR/dokku-state"
echo stopped > "$STATE_FILE"
cat > "$STUB_DIR/docker" <<'STUB'
#!/usr/bin/env bash
state_file="${STATE_FILE:?}"
state="$(cat "$state_file" 2>/dev/null || echo absent)"

case "$1" in
    --version)
        echo "Docker (stub)"; exit 0 ;;
    ps)
        if [[ "$*" == *"--filter name=dokku"* ]]; then
            [ "$state" = running ] && echo -e "CONTAINER:\tdokku\tSTATUS:\tUp\tPORTS:\t127.0.0.1:18082->80/tcp"
            exit 0
        fi
        if [[ "$*" == *"--format {{.Names}}"* || "$*" == *"--format '{{.Names}}'"* ]]; then
            if [[ "$*" == *"-a"* ]]; then
                [ "$state" != absent ] && echo dokku
            else
                [ "$state" = running ] && echo dokku
            fi
            exit 0
        fi
        exit 0 ;;
    port)
        if [ "$state" = stopped ]; then
            exit 1
        fi
        [ "$2" = dokku ] && [ "$3" = "80/tcp" ] && [ "$state" = running ] && echo "0.0.0.0:18082"
        exit 0 ;;
    rm)
        [ "$2" = dokku ] && echo absent > "$state_file"
        exit 0 ;;
    run)
        echo running > "$state_file"
        echo fake-dokku-id
        exit 0 ;;
    exec)
        if [ "$2" = dokku ] && [ "$3" = dokku ] && [ "$4" = version ]; then
            echo "dokku version stub"
        fi
        exit 0 ;;
    logs)
        echo "stub dokku logs"
        exit 0 ;;
esac
exit 0
STUB
chmod +x "$STUB_DIR/docker"
OUT="$(STATE_FILE="$STATE_FILE" PATH="$STUB_DIR:$PATH" bash scripts/restart-stack.sh --env dev --dokku-only 2>&1 || true)"
echo "$OUT" | grep -q 'Dokku container already stopped' \
    && echo "$OUT" | grep -q 'Recreating Dokku container: missing' \
    && echo "$OUT" | grep -q 'dokku ready: dokku version stub' \
    && PASS "stopped dokku no longer exits during docker port probe" \
    || { echo "$OUT"; FAIL "stopped dokku should recreate/start even when docker port exits non-zero"; }

echo
echo "=== 11. stopped dokku with inspectable port is started, not recreated ==="
echo stopped > "$STATE_FILE"
cat > "$STUB_DIR/docker" <<'STUB'
#!/usr/bin/env bash
state_file="${STATE_FILE:?}"
state="$(cat "$state_file" 2>/dev/null || echo absent)"

case "$1" in
    ps)
        if [[ "$*" == *"--format {{.Names}}"* || "$*" == *"--format '{{.Names}}'"* ]]; then
            if [[ "$*" == *"-a"* ]]; then
                [ "$state" != absent ] && echo dokku
            else
                [ "$state" = running ] && echo dokku
            fi
        fi
        exit 0 ;;
    inspect)
        if [[ "$*" == *"80/tcp"* ]]; then
            echo 18082
        fi
        exit 0 ;;
    port)
        exit 1 ;;
    start)
        [ "$2" = dokku ] && echo running > "$state_file"
        exit 0 ;;
    exec)
        if [ "$2" = dokku ] && [ "$3" = dokku ] && [ "$4" = version ]; then
            echo "dokku version stub"
        fi
        exit 0 ;;
    logs)
        echo "stub dokku logs"
        exit 0 ;;
esac
exit 0
STUB
chmod +x "$STUB_DIR/docker"
OUT="$(STATE_FILE="$STATE_FILE" PATH="$STUB_DIR:$PATH" bash scripts/restart-stack.sh --env dev --dokku-only 2>&1 || true)"
echo "$OUT" | grep -q 'Dokku container already stopped' \
    && echo "$OUT" | grep -q 'Starting Dokku container' \
    && echo "$OUT" | grep -q 'dokku ready: dokku version stub' \
    && ! echo "$OUT" | grep -q 'Recreating Dokku container' \
    && PASS "stopped dokku with correct port starts without recreate" \
    || { echo "$OUT"; FAIL "stopped dokku with inspectable correct port should start without recreate"; }

echo
echo "=== 12. tenant DB initializer is wired ==="
if [ -e scripts/sql ]; then
    FAIL "deployment repo must not bundle backend schema/migrations"
else
    PASS "deployment repo does not bundle backend schema/migrations"
fi
grep -q -- '--backend-image' scripts/init-tenant-db.sh \
    && grep -q 'goose_run "\$image" up' scripts/init-tenant-db.sh \
    && grep -q -- '--entrypoint /app/migrate' scripts/lib.sh \
    && PASS "init-tenant-db runs goose (/app/migrate up) from the backend image" \
    || FAIL "init-tenant-db must run goose from the backend image"
grep -q 'TENANT_IMAGE_PULL_POLICY="${TENANT_IMAGE_PULL_POLICY:-always}"' scripts/init-tenant-db.sh \
    && grep -q 'docker pull "\$image"' scripts/init-tenant-db.sh \
    && PASS "init-tenant-db refreshes backend image before schema read" \
    || FAIL "init-tenant-db must pull backend image before reading schema"
grep -q '"\$(tenant_db_user)" "\$(tenant_db_password)"' scripts/init-tenant-db.sh \
    && PASS "init-tenant-db runs goose as the tenant DB user" \
    || FAIL "init-tenant-db must run goose as the tenant DB user"
if grep -q 'TENANT_ADMIN_MIGRATION_FILES\|migration_requires_admin\|apply_image_sql_file_as_admin\|verify_admin_trigger_privilege' scripts/init-tenant-db.sh; then
    FAIL "init-tenant-db must not special-case privileged trigger migrations"
else
    PASS "init-tenant-db applies migrations as tenant DB user only"
fi
if grep -R -n -E 'log_bin_trust_function_creators|GRANT[[:space:]]+SUPER' scripts/init-tenant-db.sh scripts/create-tenant.sh; then
    FAIL "tenant trigger fix must not enable log_bin_trust_function_creators or grant SUPER"
else
    PASS "tenant trigger fix avoids unsafe binlog trust and SUPER grants"
fi
if grep -R -n 'SET_USER_ID' install.env.example REQUIREMENTS.md scripts/init-tenant-db.sh scripts/verify-mysql.sh; then
    FAIL "deployment must not require global SET_USER_ID when backend migrations avoid triggers"
else
    PASS "deployment no longer requires SET_USER_ID"
fi
grep -q 'validate_tenant_schema' scripts/init-tenant-db.sh \
    && grep -q 'tenant_missing_required_tables' scripts/init-tenant-db.sh \
    && PASS "init-tenant-db verifies required base schema tables" \
    || FAIL "init-tenant-db must verify required base schema tables"
if grep -q 'TENANT_SCHEMA_IMAGE_PATH\|TENANT_MIGRATIONS_IMAGE_DIR\|TENANT_IGNORED_SCHEMA_FILES\|find_image_file\|apply_image_sql_file' scripts/init-tenant-db.sh; then
    FAIL "init-tenant-db must not copy schema or migration files from the backend image"
else
    PASS "init-tenant-db copies no schema or migration files from the backend image"
fi
grep -q 'tenant_registry_key "\$TENANT_DB_NAME"' scripts/init-tenant-db.sh \
    && grep -q 'tenant_key=VALUES(tenant_key)' scripts/init-tenant-db.sh \
    && PASS "init-tenant-db seeds company.tenant_key from the zatca_master registry" \
    || FAIL "init-tenant-db must seed company.tenant_key from zatca_master.tenant"
grep -q 'IMAGE_PULL_POLICY="${IMAGE_PULL_POLICY:-always}"' scripts/deploy-all.sh \
    && grep -q 'docker pull "\$image"' scripts/deploy-all.sh \
    && grep -q 'dokku_git_from_image "\$app" "\$resolved_ref"' scripts/deploy-all.sh \
    && grep -q 'No changes detected' scripts/lib.sh \
    && PASS "deploy-all refreshes image and rebuilds same-ref deploys" \
    || FAIL "deploy-all must pull image and handle same-ref git:from-image deploys"
grep -q 'init-tenant-db.sh" "\$TENANT_NAME"' scripts/create-tenant.sh \
    && grep -q -- '--backend-image "\$BUILD_RESOLVED_REF"' scripts/create-tenant.sh \
    && ! grep -q -- '--env "DB_USER=\$TENANT_DB_USER"' scripts/create-tenant.sh \
    && grep -q 'validate_tenant_env_overrides' scripts/init-tenant-db.sh \
    && grep -q 'init-tenant-db.sh" "\${seed_args\[@\]}"' scripts/create-tenant.sh \
    && PASS "create-tenant applies schema and seed phases" \
    || FAIL "create-tenant must call init-tenant-db.sh for schema and seed phases"
grep -q 'Name: "init-tenant-db.sh"' dashboard/internal/scripts/scripts.go \
    && grep -q 'Flag: "--backend-image"' dashboard/internal/scripts/scripts.go \
    && PASS "dashboard exposes init-tenant-db.sh" \
    || FAIL "dashboard catalog must expose init-tenant-db.sh"
for f in scripts/list-tenants.sh scripts/tail-logs.sh scripts/update-tenant.sh scripts/rollback-tenant.sh; do
    grep -q 'source "\$SCRIPT_DIR/lib.sh"' "$f" \
        && PASS "$f uses shared dokku wrapper" \
        || FAIL "$f must source lib.sh before calling dokku"
done
if grep -R -n -i -E 'atlas|TENANT_SCHEMA_IMAGE_PATH|TENANT_MIGRATIONS_IMAGE_DIR|TENANT_IGNORED_SCHEMA_FILES|MIGRATE_CMD|ensure_tenant_(provenance|audit)_columns' scripts/*.sh install.sh config.env.example install.env.example REQUIREMENTS.md README.md templates dashboard/internal/scripts; then
    FAIL "legacy migration knobs or Atlas references remain (see above)"
else
    PASS "no legacy migration knobs or Atlas references in deployment files"
fi
if grep -q -- '--migrate)' scripts/create-tenant.sh; then
    FAIL "create-tenant must not take a --migrate command; goose is fixed"
else
    PASS "create-tenant has no --migrate knob"
fi
if grep -q 'ALTER TABLE tenant\|CREATE TABLE IF NOT EXISTS tenant ' scripts/setup.sh; then
    FAIL "setup.sh must not ALTER or CREATE the zatca_master registry"
else
    PASS "setup.sh does not ALTER or CREATE the zatca_master registry"
fi
grep -q 'ensure_deployment_state_schema' scripts/setup.sh \
    && grep -q 'tenant_image (' scripts/lib.sh \
    && grep -q 'tenant_identity (' scripts/lib.sh \
    && PASS "setup.sh creates the deployment-owned state tables" \
    || FAIL "setup.sh must create the deployment-owned state tables"
grep -q 'init-tenant-db.sh" "\$tenant" --schema-only' scripts/deploy-all.sh \
    && grep -q 'init-tenant-db.sh" "\$TENANT_NAME" \\' scripts/update-tenant.sh \
    && ! grep -q -- '--schema-only' scripts/rollback-tenant.sh \
    && grep -q -- '--confirm-schema-compatible' scripts/rollback-tenant.sh \
    && PASS "every backend deploy path runs goose before the image is deployed; rollback-tenant runs no goose" \
    || FAIL "deploy-all and update-tenant must run goose before deploying a backend image; rollback-tenant must not run goose and must require --confirm-schema-compatible"
grep -qF "UPDATE company SET tenant_key = '\${tenant_key_sql}' WHERE id = 1;" scripts/init-tenant-db.sh \
    && PASS "tenant_key is written with UPDATE ... WHERE id" \
    || FAIL "tenant_key write must be an UPDATE with a WHERE clause"
grep -q 'require_registry_tenant_key' scripts/create-tenant.sh \
    && PASS "create-tenant refuses to create a tenant until zatca_master has tenant_key" \
    || FAIL "create-tenant must call require_registry_tenant_key before provisioning"
if grep -q 'MIGRATE_CMD=atlas' config.env.example; then
    FAIL "config example must not point to an unavailable Atlas command"
else
    PASS "config example does not point at Atlas"
fi

echo
echo "=== 13. tenant prefixes isolate shared dev/prod targets ==="
OUT="$(TENANT_NAME_PREFIX=dev bash -c 'source scripts/lib.sh; tenant_full_name acme; echo; tenant_full_name dev-acme; echo; tenant_in_scope dev-acme && echo scoped; tenant_in_scope prod-acme || echo isolated; TENANT_NAME_PREFIX=---; [ -z "$(tenant_name_prefix)" ] && echo empty-prefix; TENANT_NAME_PREFIX=prod; TENANT_NAME_PREFIX_OVERRIDE=dev; printf override:; tenant_full_name acme; echo')"
echo "$OUT" | grep -q '^dev-acme$' \
    && [ "$(echo "$OUT" | grep -c '^dev-acme$')" -eq 2 ] \
    && echo "$OUT" | grep -q '^scoped$' \
    && echo "$OUT" | grep -q '^isolated$' \
    && echo "$OUT" | grep -q '^empty-prefix$' \
    && echo "$OUT" | grep -q '^override:dev-acme$' \
    && PASS "tenant prefix helper prefixes once and filters other environments" \
    || { echo "$OUT"; FAIL "tenant prefix helper must prefix once and isolate scopes"; }
for f in scripts/create-tenant.sh scripts/init-tenant-db.sh scripts/update-tenant.sh scripts/remove-tenant.sh scripts/cleanup-broken-tenant.sh scripts/setup-dev-tenant.sh scripts/auto-pull.sh scripts/backup-tenant.sh scripts/set-tenant-image.sh; do
    grep -q 'tenant_full_name' "$f" \
        && PASS "$f applies tenant_full_name" \
        || FAIL "$f must apply TENANT_NAME_PREFIX to explicit tenant names"
done
for f in scripts/deploy-all.sh scripts/rollback-tenant.sh scripts/list-tenants.sh scripts/status.sh scripts/tail-logs.sh scripts/backup-tenant.sh scripts/set-tenant-image.sh; do
    grep -q 'tenant_in_scope\|tenant_name_prefix' "$f" \
        && PASS "$f scopes bulk/list operations" \
        || FAIL "$f must scope bulk/list operations by TENANT_NAME_PREFIX"
done
grep -q 'TENANT_NAME_PREFIX=' dashboard/internal/scripts/scripts.go \
    && grep -q 'filterAppNames' dashboard/internal/web/web.go \
    && grep -q 'TENANT_NAME_PREFIX: \${TENANT_NAME_PREFIX:-}' dashboard/docker-compose.dev.yml \
    && grep -q 'TENANT_NAME_PREFIX' dashboard/README.md \
    && PASS "dashboard passes, forwards, filters, and documents tenant prefix" \
    || FAIL "dashboard must pass/forward/filter/document TENANT_NAME_PREFIX"

echo
echo "=== 14. canonical tenant DB naming and ZATCA prefix resolution ==="
OUT="$(bash -c '
set -euo pipefail
source scripts/lib.sh
TENANT_NAME_PREFIX=""
[ "$(tenant_db_name acme)" = "tenant_acme" ]
[ "$(tenant_db_name my-shop)" = "tenant_my_shop" ]
TENANT_NAME_PREFIX="dev-"
[ "$(tenant_db_name acme)" = "tenant_dev_acme" ]
[ "$(tenant_db_name dev-acme)" = "tenant_dev_acme" ]
[ "$(tenant_db_name my-shop)" = "tenant_dev_my_shop" ]
TENANT_NAME_PREFIX="prod-"
[ "$(tenant_db_name acme)" = "tenant_prod_acme" ]
[ "$(tenant_db_prefix dev)" = "tenant_dev_" ]
[ "$(tenant_db_prefix dev-)" = "tenant_dev_" ]
[ "$(tenant_db_prefix prod-)" = "tenant_prod_" ]
[ "$(tenant_db_prefix qa-2-)" = "tenant_qa_2_" ]
[ "$(resolve_zatca_tenant_db_prefix "" "dev-")" = "tenant_dev_" ]
[ "$(resolve_zatca_tenant_db_prefix "tenant_dev_" "dev-")" = "tenant_dev_" ]
[ "$(resolve_zatca_tenant_db_prefix "tenant_prod_" "")" = "tenant_prod_" ]
[ -z "$(resolve_zatca_tenant_db_prefix "" "")" ]
if resolve_zatca_tenant_db_prefix "tenant_prod_" "dev-" >/dev/null 2>&1; then
    echo "CONFLICT_ACCEPTED"
    exit 1
fi
if resolve_zatca_tenant_db_prefix "tenant-bad" "" >/dev/null 2>&1; then
    echo "BAD_DB_PREFIX_ACCEPTED"
    exit 1
fi
if resolve_zatca_tenant_db_prefix "" "---" >/dev/null 2>&1; then
    echo "BAD_NAME_PREFIX_ACCEPTED"
    exit 1
fi
echo "CANONICAL_OK"
')"
echo "$OUT" | grep -q '^CANONICAL_OK$' \
    && PASS "canonical tenant_db_name and resolve_zatca_tenant_db_prefix enforce exact formula and fail closed" \
    || { echo "$OUT"; FAIL "canonical tenant DB / prefix helpers failed"; }
for f in scripts/create-tenant.sh scripts/init-tenant-db.sh scripts/remove-tenant.sh scripts/cleanup-broken-tenant.sh scripts/backup-tenant.sh scripts/restore-tenant.sh; do
    grep -q 'tenant_db_name' "$f" \
        && PASS "$f uses canonical tenant_db_name helper" \
        || FAIL "$f must derive DB names via tenant_db_name"
done

echo
echo "=== 15. restart-stack starts dashboards before ZATCA and keeps dashboards up if ZATCA fails ==="
ISOLATED_REPO="$STUB_DIR/restart-order-repo"
DASH_STATE_FILE="$STUB_DIR/dash.state"
TRACE_FILE="$STUB_DIR/restart-order.trace"
mkdir -p "$ISOLATED_REPO/scripts" "$ISOLATED_REPO/dashboard"
cp scripts/restart-stack.sh scripts/lib.sh "$ISOLATED_REPO/scripts/"
cat > "$ISOLATED_REPO/config.env" <<'CFG'
ZATCA_DAEMON_ENABLED=1
ZATCA_DAEMON_CONTAINER=zatca-daemon
DOKKU_PORT=18082
CFG
cat > "$ISOLATED_REPO/dashboard/docker-compose.dev.yml" <<'YML'
services:
  dashboard:
    image: stub
YML
cat > "$ISOLATED_REPO/dashboard/dev-up.sh" <<'DEVUP'
#!/usr/bin/env bash
echo running > "${DASH_STATE_FILE:?}"
echo "dashboard:dev:start" >> "${TRACE_FILE:?}"
DEVUP
chmod +x "$ISOLATED_REPO/dashboard/dev-up.sh"
cat > "$ISOLATED_REPO/scripts/setup-zatca-daemon.sh" <<'ZATCAFAIL'
#!/usr/bin/env bash
echo "zatca:start:fail" >> "${TRACE_FILE:?}"
exit 1
ZATCAFAIL
chmod +x "$ISOLATED_REPO/scripts/setup-zatca-daemon.sh"
echo running > "$STATE_FILE"
echo running > "$DASH_STATE_FILE"
cat > "$STUB_DIR/docker" <<'STUB'
#!/usr/bin/env bash
state_file="${STATE_FILE:?}"
dash_state_file="${DASH_STATE_FILE:?}"
trace_file="${TRACE_FILE:?}"
state="$(cat "$state_file" 2>/dev/null || echo absent)"
dash_state="$(cat "$dash_state_file" 2>/dev/null || echo stopped)"
case "$1" in
    compose)
        if [[ "$*" == *" down "* ]]; then
            echo stopped > "$dash_state_file"
            echo "dashboard:dev:stop" >> "$trace_file"
        fi
        exit 0 ;;
    ps)
        if [[ "$*" == *"--format {{.Names}}"* || "$*" == *"--format '{{.Names}}'"* ]]; then
            if [[ "$*" == *"-a"* ]]; then
                [ "$state" != absent ] && echo dokku
                [ "$dash_state" = running ] && echo dokku-dashboard-dev
            else
                [ "$state" = running ] && echo dokku
                [ "$dash_state" = running ] && echo dokku-dashboard-dev
            fi
        fi
        exit 0 ;;
    stop)
        echo "dokku:stop" >> "$trace_file"
        echo stopped > "$state_file"
        exit 0 ;;
    inspect)
        if [[ "$*" == *"80/tcp"* ]]; then
            echo 18082
        fi
        exit 0 ;;
    start)
        echo "dokku:start" >> "$trace_file"
        echo running > "$state_file"
        exit 0 ;;
    exec)
        if [ "$2" = dokku ] && [ "$3" = dokku ] && [ "$4" = version ]; then
            echo "dokku version stub"
        fi
        exit 0 ;;
    logs)
        echo "stub zatca failure log"
        exit 0 ;;
esac
exit 0
STUB
chmod +x "$STUB_DIR/docker"
: > "$TRACE_FILE"
set +e
OUT="$(STATE_FILE="$STATE_FILE" DASH_STATE_FILE="$DASH_STATE_FILE" TRACE_FILE="$TRACE_FILE" PATH="$STUB_DIR:$PATH" bash "$ISOLATED_REPO/scripts/restart-stack.sh" --env dev 2>&1)"
RC=$?
set -e
TRACE_ONE_LINE="$(paste -sd ',' "$TRACE_FILE")"
[ "$RC" -ne 0 ] \
    && [ "$(cat "$DASH_STATE_FILE")" = "running" ] \
    && echo "$OUT" | grep -q 'Dokku and dashboard containers remain running' \
    && [ "$TRACE_ONE_LINE" = "dashboard:dev:stop,dokku:stop,dokku:start,dashboard:dev:start,zatca:start:fail" ] \
    && PASS "restart-stack starts dashboard before ZATCA and fails fast while keeping dashboard running" \
    || { echo "RC=$RC TRACE=$TRACE_ONE_LINE"; echo "$OUT"; FAIL "restart-stack ordering or ZATCA fail-fast contract failed"; }

echo
echo "ALL TESTS PASSED"
