#!/usr/bin/env bash
# =============================================================================
# scripts/tests/test-lib.sh — unit tests for lib.sh helpers.
# =============================================================================
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$REPO_DIR"

pass() { echo "PASS: $*"; }
fail() { echo "FAIL: $*"; exit 1; }

echo "=== syntax ==="
bash -n scripts/lib.sh && pass "syntax lib.sh"

echo ""
echo "=== dokku_host_port ==="
# Test the helper with a stub `docker` so we don't need docker installed.
tmpdir=$(mktemp -d)
trap 'rm -rf "$tmpdir"' EXIT

# Case 1: docker returns "0.0.0.0:8085" -> helper should print 8085.
cat > "$tmpdir/docker" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = "port" ] && [ "$2" = "dokku" ] && [ "$3" = "80/tcp" ]; then
    echo "0.0.0.0:8085"
    echo "[::]:8085"
    exit 0
fi
exit 1
EOF
chmod +x "$tmpdir/docker"

PATH="$tmpdir:$PATH"
# shellcheck disable=SC1091
source scripts/lib.sh
got="$(dokku_host_port)"
[ "$got" = "8085" ] && pass "returns 8085 when docker reports 0.0.0.0:8085" || fail "expected 8085 got '$got'"

# Case 2: docker unavailable -> fall back to $DOKKU_PORT
cat > "$tmpdir/docker" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
DOKKU_PORT=7777 got="$(dokku_host_port)"
[ "$got" = "7777" ] && pass "falls back to \$DOKKU_PORT when docker fails" || fail "expected 7777 got '$got'"

# Case 3: no docker, no DOKKU_PORT -> fall back to 8080 hardcoded
unset DOKKU_PORT
got="$(dokku_host_port)"
[ "$got" = "8080" ] && pass "falls back to 8080 when nothing else is set" || fail "expected 8080 got '$got'"

echo ""
echo "=== goose_run passes only the names cmd/migrate reads ==="
docker() { printf '%s\n' "$@" > "$tmpdir/goose-args"; }
goose_run example/api:v1 up host.docker.internal 3306 tenant_acme usr_acme pw123
goose_args="$(cat "$tmpdir/goose-args")"
for want in "HOST=host.docker.internal:3306" "DBNAME=tenant_acme" "DBUSER=usr_acme" "PASSWORD=pw123" "/app/migrate" "up"; do
    if printf '%s\n' "$goose_args" | grep -qxF -- "$want"; then
        pass "goose gets $want"
    else
        fail "goose must pass $want"
    fi
done
if printf '%s\n' "$goose_args" | grep -q '^DATABASE_URL=\|^DB_'; then
    fail "goose must not pass DATABASE_URL or DB_* settings"
else
    pass "goose passes no DATABASE_URL or DB_* settings"
fi

echo ""
echo "=== goose_run exact command contract and allow-list ==="
cat > "$tmpdir/expected-goose-up" <<'EOF'
run
--rm
--add-host=host.docker.internal:host-gateway
-e
HOST=host.docker.internal:3306
-e
DBNAME=tenant_acme
-e
DBUSER=usr_acme
-e
PASSWORD=pw123
--entrypoint
/app/migrate
example/api:v1
up
EOF
goose_run example/api:v1 up host.docker.internal 3306 tenant_acme usr_acme pw123
cmp -s "$tmpdir/expected-goose-up" "$tmpdir/goose-args" \
    && pass "goose up uses the exact /app/migrate argv contract" \
    || fail "goose up argv or environment contract changed"

cat > "$tmpdir/expected-goose-status" <<'EOF'
run
--rm
--add-host=host.docker.internal:host-gateway
-e
HOST=host.docker.internal:3306
-e
DBNAME=tenant_acme
-e
DBUSER=usr_acme
-e
PASSWORD=pw123
--entrypoint
/app/migrate
example/api:v1
status
EOF
goose_run example/api:v1 status host.docker.internal 3306 tenant_acme usr_acme pw123
cmp -s "$tmpdir/expected-goose-status" "$tmpdir/goose-args" \
    && pass "goose status uses the exact read-only /app/migrate argv contract" \
    || fail "goose status argv or environment contract changed"

: > "$tmpdir/goose-args"
if goose_run example/api:v1 migrate host.docker.internal 3306 tenant_acme usr_acme pw123 2>/dev/null; then
    fail "unsupported goose command was accepted"
fi
[ ! -s "$tmpdir/goose-args" ] \
    && pass "unsupported goose commands are rejected before Docker" \
    || fail "unsupported goose command reached Docker"
unset -f docker

echo ""
echo "=== require_registry_tenant_key refuses an unmigrated zatca_master ==="
MYSQL_MASTER_DB=zatca_master
run_mysql() {
    case "$*" in
        *"information_schema.columns"*) echo "${STUB_COLUMNS:-1}" ;;
        *"information_schema.triggers"*) echo "${STUB_TRIGGERS:-1}" ;;
    esac
}
if STUB_COLUMNS=1 STUB_TRIGGERS=1 require_registry_tenant_key 2>/dev/null; then
    pass "migrated registry (tenant_key + tenant_key_default) is accepted"
else
    fail "migrated registry must be accepted"
fi
if STUB_COLUMNS=0 STUB_TRIGGERS=1 require_registry_tenant_key 2>/dev/null; then
    fail "registry without tenant_key must be refused"
else
    pass "registry without tenant_key is refused"
fi
if STUB_COLUMNS=1 STUB_TRIGGERS=0 require_registry_tenant_key 2>/dev/null; then
    fail "registry without tenant_key_default must be refused"
else
    pass "registry without tenant_key_default is refused"
fi
refusal="$(STUB_COLUMNS=0 require_registry_tenant_key 2>&1 || true)"
if printf '%s' "$refusal" | grep -q "Apply ZATCA's zatca_master migrations first"; then
    pass "refusal tells the operator to apply ZATCA's zatca_master migrations first"
else
    fail "refusal must name ZATCA's zatca_master migrations"
fi
unset -f run_mysql

echo ""
echo "=== ensure_dokku_running preserves custom CONFIG_FILE variables ==="
iso_repo="$tmpdir/dokku-config-iso"
mkdir -p "$iso_repo/scripts" "$iso_repo/bin"
cp scripts/lib.sh "$iso_repo/scripts/lib.sh"
cat > "$iso_repo/config.env" <<'CFG'
MYSQL_HOST=repo-mysql
NATS_URL=nats://repo-nats:4222
BASE_DOMAIN=repo.example.com
TENANT_NAME_PREFIX=prod-
DOKKU_CONTAINER=dokku-repo
DOKKU_PORT=19999
DOKKU_HOSTNAME=repo.example.com
CFG
cat > "$iso_repo/install.env" <<'INST'
MYSQL_HOST=install-mysql
NATS_URL=nats://install-nats:4222
BASE_DOMAIN=install.example.com
TENANT_NAME_PREFIX=inst-
DOKKU_CONTAINER=dokku-install
DOKKU_PORT=19998
DOKKU_HOSTNAME=install.example.com
INST
cat > "$iso_repo/config.dev.env" <<'DEVCFG'
MYSQL_HOST=dev-mysql
NATS_URL=nats://dev-nats:4222
BASE_DOMAIN=dev.example.com
TENANT_NAME_PREFIX=dev-
DOKKU_CONTAINER=dokku-dev
DOKKU_PORT=18888
DOKKU_HOSTNAME=dev.example.com
DEVCFG
cat > "$iso_repo/scripts/setup-dokku.sh" <<'SETUPSTUB'
#!/usr/bin/env bash
echo "SETUP_DOKKU port=${DOKKU_PORT:-} host=${DOKKU_HOSTNAME:-}" >> "${SETUP_TRACE_FILE:?}"
SETUPSTUB
chmod +x "$iso_repo/scripts/setup-dokku.sh"
cat > "$iso_repo/bin/docker" <<'STUB'
#!/usr/bin/env bash
if [ "${1:-}" = "ps" ]; then
    [ -n "${STUB_RUNNING_CONTAINER:-}" ] && echo "$STUB_RUNNING_CONTAINER"
    exit 0
fi
exit 0
STUB
chmod +x "$iso_repo/bin/docker"

iso_out="$(PATH="$iso_repo/bin:$PATH" STUB_RUNNING_CONTAINER=dokku-dev bash -c '
    set -euo pipefail
    source "$1/scripts/lib.sh"
    CONFIG_FILE="$1/config.dev.env"
    source "$CONFIG_FILE"
    ensure_dokku_running
    printf "MYSQL_HOST=%s\nNATS_URL=%s\nBASE_DOMAIN=%s\nTENANT_NAME_PREFIX=%s\nDOKKU_CONTAINER=%s\nDOKKU_PORT=%s\n" \
        "$MYSQL_HOST" "$NATS_URL" "$BASE_DOMAIN" "$TENANT_NAME_PREFIX" "$DOKKU_CONTAINER" "$DOKKU_PORT"
' _ "$iso_repo" 2>&1)"
printf '%s\n' "$iso_out" | grep -qx 'MYSQL_HOST=dev-mysql' \
    && printf '%s\n' "$iso_out" | grep -qx 'NATS_URL=nats://dev-nats:4222' \
    && printf '%s\n' "$iso_out" | grep -qx 'BASE_DOMAIN=dev.example.com' \
    && printf '%s\n' "$iso_out" | grep -qx 'TENANT_NAME_PREFIX=dev-' \
    && printf '%s\n' "$iso_out" | grep -qx 'DOKKU_CONTAINER=dokku-dev' \
    && printf '%s\n' "$iso_out" | grep -qx 'DOKKU_PORT=18888' \
    && pass "ensure_dokku_running preserves sourced custom CONFIG_FILE vars" \
    || { echo "$iso_out"; fail "ensure_dokku_running clobbered sourced custom CONFIG_FILE vars"; }

iso_out="$(PATH="$iso_repo/bin:$PATH" STUB_RUNNING_CONTAINER=dokku-dev bash -c '
    set -euo pipefail
    source "$1/scripts/lib.sh"
    CONFIG_FILE="$1/config.dev.env"
    MYSQL_HOST=caller-mysql
    unset DOKKU_CONTAINER NATS_URL BASE_DOMAIN TENANT_NAME_PREFIX
    ensure_dokku_running
    printf "MYSQL_HOST=%s\nDOKKU_CONTAINER=%s\nBASE_DOMAIN=%s\n" \
        "$MYSQL_HOST" "${DOKKU_CONTAINER:-}" "${BASE_DOMAIN:-UNSET}"
' _ "$iso_repo" 2>&1)"
printf '%s\n' "$iso_out" | grep -qx 'MYSQL_HOST=caller-mysql' \
    && printf '%s\n' "$iso_out" | grep -qx 'DOKKU_CONTAINER=dokku-dev' \
    && printf '%s\n' "$iso_out" | grep -qx 'BASE_DOMAIN=UNSET' \
    && pass "ensure_dokku_running reads DOKKU_CONTAINER from CONFIG_FILE in subshell without mutating other vars" \
    || { echo "$iso_out"; fail "ensure_dokku_running failed to read DOKKU_CONTAINER cleanly from CONFIG_FILE"; }

setup_trace="$iso_repo/setup-dokku.trace"
: > "$setup_trace"
iso_out="$(PATH="$iso_repo/bin:$PATH" SETUP_TRACE_FILE="$setup_trace" STUB_RUNNING_CONTAINER="" bash -c '
    set -euo pipefail
    source "$1/scripts/lib.sh"
    CONFIG_FILE="$1/config.dev.env"
    MYSQL_HOST=caller-mysql
    BASE_DOMAIN=caller.example.com
    ensure_dokku_running
    printf "MYSQL_HOST=%s\nBASE_DOMAIN=%s\n" "$MYSQL_HOST" "$BASE_DOMAIN"
' _ "$iso_repo" 2>&1)"
grep -qx 'SETUP_DOKKU port=18888 host=dev.example.com' "$setup_trace" \
    && printf '%s\n' "$iso_out" | grep -qx 'MYSQL_HOST=caller-mysql' \
    && printf '%s\n' "$iso_out" | grep -qx 'BASE_DOMAIN=caller.example.com' \
    && pass "ensure_dokku_running runs setup-dokku.sh with CONFIG_FILE env in subshell without clobbering caller vars" \
    || { echo "$iso_out"; cat "$setup_trace"; fail "ensure_dokku_running setup-dokku.sh subshell isolation failed"; }

iso_out="$(PATH="$iso_repo/bin:$PATH" STUB_RUNNING_CONTAINER=dokku-install bash -c '
    set -euo pipefail
    source "$1/scripts/lib.sh"
    unset CONFIG_FILE DOKKU_CONTAINER DOKKU_PORT
    ensure_dokku_running
    printf "DOKKU_CONTAINER=%s\nDOKKU_PORT=%s\n" "${DOKKU_CONTAINER:-}" "${DOKKU_PORT:-}"
' _ "$iso_repo" 2>&1)"
printf '%s\n' "$iso_out" | grep -qx 'DOKKU_CONTAINER=dokku-install' \
    && printf '%s\n' "$iso_out" | grep -qx 'DOKKU_PORT=19998' \
    && pass "ensure_dokku_running preserves default config.env/install.env loading when CONFIG_FILE is unset" \
    || { echo "$iso_out"; fail "ensure_dokku_running broke default repo config.env/install.env fallback"; }

echo ""
echo "=== all lib.sh tests passed ==="
