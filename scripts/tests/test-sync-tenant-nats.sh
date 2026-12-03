#!/usr/bin/env bash
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$REPO_DIR"

pass() { echo "PASS: $*"; }
fail() { echo "FAIL: $*" >&2; exit 1; }

contains() {
    local file="$1" needle="$2" msg="$3"
    if ! grep -Fq -- "$needle" "$file"; then
        echo "--- output ($file) ---" >&2
        cat "$file" >&2
        fail "$msg (missing: $needle)"
    fi
}

not_contains() {
    local file="$1" needle="$2" msg="$3"
    if grep -Fq -- "$needle" "$file"; then
        echo "--- output ($file) ---" >&2
        cat "$file" >&2
        fail "$msg (unexpected: $needle)"
    fi
}

TEST_ROOT="$(mktemp -d)"
trap 'rm -rf "$TEST_ROOT"' EXIT

MOCK_BIN="$TEST_ROOT/bin"
STATE_DIR="$TEST_ROOT/state"
CALL_LOG="$TEST_ROOT/calls.log"
VERIFY_LOG="$TEST_ROOT/verify.log"
OUTPUT="$TEST_ROOT/output.log"
mkdir -p "$MOCK_BIN" "$STATE_DIR"

# Secret with shell/glob/regex metacharacters to verify literal redaction
SECRET_PASS='s3cr*t[1]&/$\NatsPass!'
STALE_PASS='old_stale_pass_999'
DAEMON_STALE_PASS='daemon_stale_pass_888'

# Create an isolated work copy of scripts/ so we can stub verify-zatca-environment.sh
# cleanly without modifying the repository files.
SANDBOX="$TEST_ROOT/repo"
mkdir -p "$SANDBOX/scripts"
cp "$REPO_DIR/scripts/lib.sh" "$SANDBOX/scripts/lib.sh"
cp "$REPO_DIR/scripts/sync-tenant-nats.sh" "$SANDBOX/scripts/sync-tenant-nats.sh"

cat > "$SANDBOX/scripts/verify-zatca-environment.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf 'VERIFY %s\n' "$*" >> "$VERIFY_LOG"
echo "MOCK_VERIFY_RAN args=$*"
exit "${MOCK_VERIFY_EXIT:-0}"
EOF
chmod +x "$SANDBOX/scripts/verify-zatca-environment.sh"

# Write a stateful mock docker binary that simulates Dokku apps, config:get/set,
# docker-options:list/add, ps:restart/rebuild, running backend containers, and
# zatca-daemon.
cat > "$MOCK_BIN/docker" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

state="${STATE_DIR:?}"
logf="${CALL_LOG:?}"

log_call() {
    printf '%s\n' "$*" >> "$logf"
}

if [ "${1:-}" = "ps" ]; then
    shift
    # Running container name list check: docker ps --format '{{.Names}}'
    if [ "${1:-}" = "--format" ] && [ "${2:-}" = "{{.Names}}" ]; then
        cat "$state/running_names" 2>/dev/null || true
        exit 0
    fi
    # Lookup by Dokku labels or container name
    app=""
    for arg in "$@"; do
        case "$arg" in
            label=com.dokku.app-name=*)
                app="${arg#label=com.dokku.app-name=}"
                ;;
            name=^*\\.web\\.*)
                app="${arg#name=^}"
                app="${app%\\.web\\.}"
                ;;
        esac
    done
    if [ -n "$app" ] && [ -f "$state/apps/$app/cid" ]; then
        cat "$state/apps/$app/cid"
    fi
    exit 0
fi

if [ "${1:-}" = "inspect" ]; then
    shift
    fmt=""
    target=""
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --format) fmt="${2:-}"; shift 2 ;;
            --format=*) fmt="${1#*=}"; shift ;;
            *) target="$1"; shift ;;
        esac
    done
    case "$fmt" in
        "{{.State.Running}}")
            if [ -f "$state/containers/$target/running" ]; then
                cat "$state/containers/$target/running"
                exit 0
            fi
            exit 1
            ;;
        "{{range .Config.Env}}{{println .}}{{end}}")
            if [ -f "$state/containers/$target/env" ]; then
                cat "$state/containers/$target/env"
                exit 0
            fi
            exit 1
            ;;
        "{{range .HostConfig.ExtraHosts}}{{println .}}{{end}}")
            if [ -f "$state/containers/$target/extra_hosts" ]; then
                cat "$state/containers/$target/extra_hosts"
                exit 0
            fi
            exit 0
            ;;
    esac
    exit 1
fi

if [ "${1:-}" = "exec" ]; then
    shift
    while [ "$#" -gt 0 ]; do
        case "$1" in
            -i|-u)
                if [ "$1" = "-u" ]; then shift 2; else shift; fi
                ;;
            *) break ;;
        esac
    done
    container="${1:-}"; shift || true

    # Container /etc/hosts read
    if [ "${1:-}" = "cat" ] && [ "${2:-}" = "/etc/hosts" ]; then
        if [ -f "$state/containers/$container/etc_hosts" ]; then
            cat "$state/containers/$container/etc_hosts"
            exit 0
        fi
        exit 1
    fi

    # Hostname / hosts checks inside dokku
    if [ "${1:-}" = "hostname" ]; then
        echo "dokku-host"
        exit 0
    fi
    if [ "${1:-}" = "grep" ]; then
        exit 0
    fi
    if [ "${1:-}" = "sh" ]; then
        log_call "DOKKU_HOSTS_WRITE $*"
        exit 0
    fi

    # Dokku CLI invocations inside dokku container
    if [ "${1:-}" = "dokku" ]; then
        shift
        cmd="${1:-}"; shift || true
        case "$cmd" in
            apps:list)
                echo "=====> My Apps"
                if [ -f "$state/apps_list" ]; then
                    cat "$state/apps_list"
                fi
                exit 0
                ;;
            apps:exists)
                app="${1:-}"
                [ -d "$state/apps/$app" ] && exit 0 || exit 1
                ;;
            config:get)
                app="${1:-}"; key="${2:-}"
                if [ -f "$state/apps/$app/cfg/$key" ]; then
                    cat "$state/apps/$app/cfg/$key"
                fi
                exit 0
                ;;
            config:set)
                no_restart=""
                if [ "${1:-}" = "--no-restart" ]; then
                    no_restart="--no-restart"
                    shift
                fi
                app="${1:-}"; shift || true
                log_call "config:set $no_restart $app"
                if [ -f "$state/apps/$app/fail_config_set" ]; then
                    echo "ERROR setting config for $app NATS_PASSWORD=${MOCK_LEAK_SECRET:-}" >&2
                    exit 1
                fi
                echo "=====> Setting config vars"
                for kv in "$@"; do
                    k="${kv%%=*}"
                    v="${kv#*=}"
                    mkdir -p "$state/apps/$app/cfg"
                    printf '%s\n' "$v" > "$state/apps/$app/cfg/$k"
                    # Real Dokku echoes values on stdout, including NATS_PASSWORD!
                    printf '       %s: %s\n' "$k" "$v"
                done
                exit 0
                ;;
            docker-options:list)
                app="${1:-}"; shift || true
                phase="deploy"
                if [ "${1:-}" = "--phase" ]; then
                    phase="${2:-deploy}"
                fi
                cat "$state/apps/$app/opts_$phase" 2>/dev/null || true
                exit 0
                ;;
            docker-options:add)
                app="${1:-}"; phase="${2:-}"; opt="${3:-}"
                log_call "docker-options:add $app $phase $opt"
                printf '%s\n' "$opt" >> "$state/apps/$app/opts_$phase"
                exit 0
                ;;
            ps:restart)
                app="${1:-}"
                log_call "ps:restart $app"
                if [ -f "$state/apps/$app/fail_restart" ]; then
                    echo "ps:restart failed for $app password=${MOCK_LEAK_SECRET:-}" >&2
                    exit 1
                fi
                exit 0
                ;;
            ps:rebuild)
                app="${1:-}"
                log_call "ps:rebuild $app"
                if [ -f "$state/apps/$app/fail_rebuild" ]; then
                    echo "ps:rebuild failed for $app" >&2
                    exit 1
                fi
                exit 0
                ;;
        esac
    fi
fi

log_call "UNEXPECTED_DOCKER $*"
exit 1
EOF
chmod +x "$MOCK_BIN/docker"

reset_state() {
    rm -rf "$STATE_DIR" "$CALL_LOG" "$VERIFY_LOG" "$OUTPUT"
    mkdir -p "$STATE_DIR/apps" "$STATE_DIR/containers"
    : > "$CALL_LOG"
    : > "$VERIFY_LOG"
    printf 'dokku\nzatca-daemon\n' > "$STATE_DIR/running_names"
    set_daemon_state "true" "ssda_nats" "$SECRET_PASS"
}

set_daemon_state() {
    local running="$1" user="$2" pass="$3"
    mkdir -p "$STATE_DIR/containers/zatca-daemon"
    printf '%s\n' "$running" > "$STATE_DIR/containers/zatca-daemon/running"
    cat > "$STATE_DIR/containers/zatca-daemon/env" <<ENVEOF
NATS_USER=${user}
NATS_PASSWORD=${pass}
ENVEOF
}

add_app() {
    local app="$1" url="$2" user="$3" pass="$4" dbname="$5" deploy_gw="$6" run_gw="$7"
    local running="$8" live_url="${9:-}" live_user="${10:-}" live_pass="${11:-}" live_hosts="${12:-}"
    mkdir -p "$STATE_DIR/apps/$app/cfg"
    printf '%s\n' "$app" >> "$STATE_DIR/apps_list"
    [ -n "$url" ] && printf '%s\n' "$url" > "$STATE_DIR/apps/$app/cfg/NATS_URL"
    [ -n "$user" ] && printf '%s\n' "$user" > "$STATE_DIR/apps/$app/cfg/NATS_USER"
    [ -n "$pass" ] && printf '%s\n' "$pass" > "$STATE_DIR/apps/$app/cfg/NATS_PASSWORD"
    [ -n "$dbname" ] && printf '%s\n' "$dbname" > "$STATE_DIR/apps/$app/cfg/DBNAME"
    : > "$STATE_DIR/apps/$app/opts_deploy"
    : > "$STATE_DIR/apps/$app/opts_run"
    [ "$deploy_gw" = "yes" ] && printf '%s\n' '--add-host=host.docker.internal:host-gateway' > "$STATE_DIR/apps/$app/opts_deploy"
    [ "$run_gw" = "yes" ] && printf '%s\n' '--add-host=host.docker.internal:host-gateway' > "$STATE_DIR/apps/$app/opts_run"

    if [ "$running" = "running" ]; then
        local cid="cid-${app}"
        printf '%s\n' "$cid" > "$STATE_DIR/apps/$app/cid"
        mkdir -p "$STATE_DIR/containers/$cid"
        cat > "$STATE_DIR/containers/$cid/env" <<ENVEOF
NATS_URL=${live_url}
NATS_USER=${live_user}
NATS_PASSWORD=${live_pass}
DBNAME=${dbname}
ENVEOF
        printf '%s\n' "$live_hosts" > "$STATE_DIR/containers/$cid/etc_hosts"
        if grep -Fq 'host.docker.internal' <<< "$live_hosts"; then
            printf 'host.docker.internal:host-gateway\n' > "$STATE_DIR/containers/$cid/extra_hosts"
        else
            : > "$STATE_DIR/containers/$cid/extra_hosts"
        fi
    fi
}

write_valid_config() {
    local path="$1" prefix="${2:-}" db_prefix="${3:-}"
    cat > "$path" <<CFGEOF
ZATCA_DAEMON_ENABLED=1
ZATCA_NATS_PORT=4222
NATS_URL=nats://host.docker.internal:4222
NATS_USER=ssda_nats
NATS_PASSWORD='${SECRET_PASS}'
NATS_PRIVATE_NETWORK_FIREWALL_CONFIRMED=true
NATS_SHARED_CREDENTIALS_ACKNOWLEDGED=true
NATS_SHARED_CREDENTIALS_APPROVAL_ID=APR-2026-001
NATS_SHARED_CREDENTIALS_EXPIRES=2099-12-31
TENANT_NAME_PREFIX=${prefix}
TENANT_DB_PREFIX=${db_prefix}
CFGEOF
}

run_sync() {
    RUN_STATUS=0
    PATH="$MOCK_BIN:$PATH" \
    STATE_DIR="$STATE_DIR" \
    CALL_LOG="$CALL_LOG" \
    VERIFY_LOG="$VERIFY_LOG" \
    MOCK_LEAK_SECRET="$SECRET_PASS" \
    MOCK_VERIFY_EXIT="${MOCK_VERIFY_EXIT:-0}" \
    DEPLOY_LOG_STDERR=0 \
    bash "$SANDBOX/scripts/sync-tenant-nats.sh" "$@" >"$OUTPUT" 2>&1 || RUN_STATUS=$?
}

assert_no_secrets() {
    not_contains "$OUTPUT" "$SECRET_PASS" "current NATS_PASSWORD leaked to output"
    not_contains "$OUTPUT" "$STALE_PASS" "stale NATS_PASSWORD leaked to output"
    not_contains "$OUTPUT" "$DAEMON_STALE_PASS" "daemon stale NATS_PASSWORD leaked to output"
}

echo "=== 1. Syntax & help ==="
bash -n "$REPO_DIR/scripts/sync-tenant-nats.sh" && pass "syntax sync-tenant-nats.sh"
run_sync --help
[ "$RUN_STATUS" -eq 0 ] || fail "--help exited $RUN_STATUS"
contains "$OUTPUT" "Usage: scripts/sync-tenant-nats.sh" "--help missing usage"
pass "--help works without config.env"

echo
echo "=== 2. Fail-closed CLI, config, CRLF, security gates & stopped Dokku ==="
reset_state
run_sync --config "$TEST_ROOT/does-not-exist.env"
[ "$RUN_STATUS" -eq 2 ] || fail "missing config should exit 2 (got $RUN_STATUS)"
[ ! -s "$CALL_LOG" ] || fail "missing config must not invoke docker/dokku"

# Conflicting flags
write_valid_config "$TEST_ROOT/valid.env"
run_sync --config "$TEST_ROOT/valid.env" --no-restart --force-restart
[ "$RUN_STATUS" -eq 2 ] || fail "--no-restart + --force-restart should exit 2"
run_sync --config "$TEST_ROOT/valid.env" --no-restart --include-stopped
[ "$RUN_STATUS" -eq 2 ] || fail "--no-restart + --include-stopped should exit 2"

# CRLF config fails closed
printf 'ZATCA_DAEMON_ENABLED=1\r\nNATS_USER=ssda_nats\r\n' > "$TEST_ROOT/crlf.env"
run_sync --config "$TEST_ROOT/crlf.env"
[ "$RUN_STATUS" -eq 2 ] || fail "CRLF config should exit 2 (got $RUN_STATUS)"
contains "$OUTPUT" "CRLF" "CRLF failure did not explain CRLF"

# Expired NATS security gate fails closed before touching Dokku
sed 's/2099-12-31/2020-01-01/' "$TEST_ROOT/valid.env" > "$TEST_ROOT/expired.env"
run_sync --config "$TEST_ROOT/expired.env"
[ "$RUN_STATUS" -eq 2 ] || fail "expired security gate should exit 2 (got $RUN_STATUS)"
[ ! -s "$CALL_LOG" ] || fail "expired security gate must not mutate Dokku"

# Dokku not running exits 1 without auto-running setup-dokku.sh
: > "$STATE_DIR/running_names"
run_sync --config "$TEST_ROOT/valid.env" --dry-run
[ "$RUN_STATUS" -eq 1 ] || fail "stopped dokku should exit 1 (got $RUN_STATUS)"
contains "$OUTPUT" "Dokku container 'dokku' is not running" "stopped dokku error missing"
pass "fail-closed validation guards missing config, CRLF, flag conflicts, gates, and stopped Dokku"

echo
echo "=== 3. --dry-run inspects fleet without mutating anything ==="
reset_state
write_valid_config "$TEST_ROOT/valid.env"
add_app "alpha-backend" "nats://host.docker.internal:4222" "ssda_nats" "$SECRET_PASS" "tenant_alpha" yes yes running \
    "nats://host.docker.internal:4222" "ssda_nats" "$SECRET_PASS" "127.0.0.1 localhost"$'\n'"172.17.0.1 host.docker.internal"
add_app "beta-backend" "nats://host.docker.internal:4222" "old_user" "$STALE_PASS" "tenant_beta" yes yes running \
    "nats://host.docker.internal:4222" "old_user" "$STALE_PASS" "172.17.0.1 host.docker.internal"
add_app "gamma-backend" "nats://host.docker.internal:4222" "ssda_nats" "$STALE_PASS" "tenant_gamma" yes no running \
    "nats://host.docker.internal:4222" "ssda_nats" "$STALE_PASS" "127.0.0.1 localhost"
add_app "zeta-backend" "nats://host.docker.internal:4222" "old_user" "$STALE_PASS" "tenant_zeta" yes yes stopped
add_app "beta-frontend" "" "" "" "" yes yes running "" "" "" ""

run_sync --config "$TEST_ROOT/valid.env" --dry-run
[ "$RUN_STATUS" -eq 0 ] || { cat "$OUTPUT" >&2; fail "--dry-run failed ($RUN_STATUS)"; }
[ ! -s "$CALL_LOG" ] || { cat "$CALL_LOG" >&2; fail "--dry-run executed mutating commands"; }
[ ! -s "$VERIFY_LOG" ] || fail "--dry-run must not run post-fix verify"
contains "$OUTPUT" "OK | alpha-backend | already synced (running)" "dry-run missed synced alpha"
contains "$OUTPUT" "PLAN | beta-backend | state=running |" "dry-run missed beta plan"
contains "$OUTPUT" "ps:restart" "dry-run beta should plan ps:restart"
contains "$OUTPUT" "PLAN | gamma-backend | state=running |" "dry-run missed gamma plan"
contains "$OUTPUT" "ps:rebuild" "dry-run gamma should plan ps:rebuild"
contains "$OUTPUT" "PLAN | zeta-backend | state=stopped |" "dry-run missed stopped zeta plan"
contains "$OUTPUT" "leave stopped" "dry-run stopped zeta should plan leave stopped"
contains "$OUTPUT" "targets=4 planned_updates=3 already_synced=1" "dry-run summary counts wrong"
not_contains "$OUTPUT" "beta-frontend" "frontend app must never be touched"
assert_no_secrets
pass "--dry-run plans accurately with zero mutations and zero secret leaks"

echo
echo "=== 4. Full fleet sync: idempotent skip, ps:restart, ps:rebuild, stale live env, stopped config-only, live verify ==="
reset_state
write_valid_config "$TEST_ROOT/valid.env"
# alpha: completely synced -> skipped
add_app "alpha-backend" "nats://host.docker.internal:4222" "ssda_nats" "$SECRET_PASS" "tenant_alpha" yes yes running \
    "nats://host.docker.internal:4222" "ssda_nats" "$SECRET_PASS" "172.17.0.1 host.docker.internal"
# beta: Dokku + live drifted, host-gateway present -> config:set + ps:restart
add_app "beta-backend" "nats://host.docker.internal:4222" "old_user" "$STALE_PASS" "tenant_beta" yes yes running \
    "nats://host.docker.internal:4222" "old_user" "$STALE_PASS" "172.17.0.1 host.docker.internal"
# gamma: missing run host-gateway + drifted pass -> docker-options:add + config:set + ps:rebuild
add_app "gamma-backend" "nats://host.docker.internal:4222" "ssda_nats" "$STALE_PASS" "tenant_gamma" yes no running \
    "nats://host.docker.internal:4222" "ssda_nats" "$STALE_PASS" "127.0.0.1 localhost"
# delta: Dokku already aligned, ONLY live container has stale pass -> ps:restart only (no config:set)
add_app "delta-backend" "nats://host.docker.internal:4222" "ssda_nats" "$SECRET_PASS" "tenant_delta" yes yes running \
    "nats://host.docker.internal:4222" "ssda_nats" "$STALE_PASS" "172.17.0.1 host.docker.internal"
# epsilon: Dokku + live env aligned, ONLY live /etc/hosts missing host.docker.internal -> ps:rebuild only
add_app "epsilon-backend" "nats://host.docker.internal:4222" "ssda_nats" "$SECRET_PASS" "tenant_epsilon" yes yes running \
    "nats://host.docker.internal:4222" "ssda_nats" "$SECRET_PASS" "127.0.0.1 localhost"
# zeta: stopped + drifted -> config:set only, no restart
add_app "zeta-backend" "nats://host.docker.internal:4222" "old_user" "$STALE_PASS" "tenant_zeta" yes yes stopped

run_sync --config "$TEST_ROOT/valid.env"
[ "$RUN_STATUS" -eq 0 ] || { cat "$OUTPUT" >&2; fail "fleet sync failed ($RUN_STATUS)"; }

not_contains "$CALL_LOG" "alpha-backend" "already-synced alpha-backend should not be mutated or restarted"
contains "$CALL_LOG" "config:set --no-restart beta-backend" "beta config:set missing"
contains "$CALL_LOG" "ps:restart beta-backend" "beta ps:restart missing"
not_contains "$CALL_LOG" "ps:rebuild beta-backend" "beta should restart, not rebuild"
contains "$CALL_LOG" "docker-options:add gamma-backend run --add-host=host.docker.internal:host-gateway" "gamma host-gateway add missing"
contains "$CALL_LOG" "config:set --no-restart gamma-backend" "gamma config:set missing"
contains "$CALL_LOG" "ps:rebuild gamma-backend" "gamma ps:rebuild missing"
not_contains "$CALL_LOG" "config:set --no-restart delta-backend" "delta Dokku config was already aligned"
contains "$CALL_LOG" "ps:restart delta-backend" "delta stale live container should restart"
not_contains "$CALL_LOG" "config:set --no-restart epsilon-backend" "epsilon Dokku config was already aligned"
contains "$CALL_LOG" "ps:rebuild epsilon-backend" "epsilon missing live /etc/hosts should rebuild"
contains "$CALL_LOG" "config:set --no-restart zeta-backend" "stopped zeta config:set missing"
not_contains "$CALL_LOG" "ps:restart zeta-backend" "stopped zeta must stay stopped by default"
not_contains "$CALL_LOG" "ps:rebuild zeta-backend" "stopped zeta must not rebuild by default"
contains "$VERIFY_LOG" "VERIFY --nats-only --config $TEST_ROOT/valid.env" "post-fix verifier was not invoked"
contains "$OUTPUT" "targets=6 updated=4 already_synced=1 stopped_config_only=1" "fleet sync summary counts wrong"
assert_no_secrets
pass "fleet sync handles all 6 container/config states cleanly with post-fix verification and zero secret leaks"

echo
echo "=== 5. --include-stopped, --no-restart, --force-restart, --no-verify ==="
reset_state
write_valid_config "$TEST_ROOT/valid.env"
add_app "zeta-backend" "nats://host.docker.internal:4222" "old_user" "$STALE_PASS" "tenant_zeta" yes yes stopped
run_sync --config "$TEST_ROOT/valid.env" --include-stopped --no-verify
[ "$RUN_STATUS" -eq 0 ] || { cat "$OUTPUT" >&2; fail "--include-stopped failed"; }
contains "$CALL_LOG" "config:set --no-restart zeta-backend" "stopped zeta config:set missing"
contains "$CALL_LOG" "ps:restart zeta-backend" "--include-stopped did not restart drifted stopped app"
[ ! -s "$VERIFY_LOG" ] || fail "--no-verify must skip post-fix verifier"

reset_state
write_valid_config "$TEST_ROOT/valid.env"
add_app "beta-backend" "nats://host.docker.internal:4222" "old_user" "$STALE_PASS" "tenant_beta" yes yes running \
    "nats://host.docker.internal:4222" "old_user" "$STALE_PASS" "172.17.0.1 host.docker.internal"
run_sync --config "$TEST_ROOT/valid.env" --no-restart
[ "$RUN_STATUS" -eq 0 ] || { cat "$OUTPUT" >&2; fail "--no-restart failed"; }
contains "$CALL_LOG" "config:set --no-restart beta-backend" "--no-restart did not set Dokku config"
not_contains "$CALL_LOG" "ps:restart beta-backend" "--no-restart must not restart container"
[ ! -s "$VERIFY_LOG" ] || fail "--no-restart must skip live verifier"

reset_state
write_valid_config "$TEST_ROOT/valid.env"
add_app "alpha-backend" "nats://host.docker.internal:4222" "ssda_nats" "$SECRET_PASS" "tenant_alpha" yes yes running \
    "nats://host.docker.internal:4222" "ssda_nats" "$SECRET_PASS" "172.17.0.1 host.docker.internal"
run_sync --config "$TEST_ROOT/valid.env" --force-restart --no-verify
[ "$RUN_STATUS" -eq 0 ] || { cat "$OUTPUT" >&2; fail "--force-restart failed"; }
not_contains "$CALL_LOG" "config:set" "--force-restart should not unnecessarily rewrite identical config"
contains "$CALL_LOG" "ps:restart alpha-backend" "--force-restart did not restart already-synced container"
assert_no_secrets
pass "--include-stopped, --no-restart, --force-restart, and --no-verify behave as documented"

echo
echo "=== 6. --tenant targeting, deduplication, TENANT_NAME_PREFIX, and TENANT_DB_PREFIX scoping ==="
reset_state
write_valid_config "$TEST_ROOT/valid.env"
add_app "beta-backend" "nats://host.docker.internal:4222" "old_user" "$STALE_PASS" "tenant_beta" yes yes running \
    "nats://host.docker.internal:4222" "old_user" "$STALE_PASS" "172.17.0.1 host.docker.internal"
add_app "gamma-backend" "nats://host.docker.internal:4222" "old_user" "$STALE_PASS" "tenant_gamma" yes yes running \
    "nats://host.docker.internal:4222" "old_user" "$STALE_PASS" "172.17.0.1 host.docker.internal"
run_sync --config "$TEST_ROOT/valid.env" --tenant beta --tenant=beta-backend
[ "$RUN_STATUS" -eq 0 ] || { cat "$OUTPUT" >&2; fail "--tenant beta failed"; }
contains "$CALL_LOG" "ps:restart beta-backend" "--tenant beta did not restart beta"
not_contains "$CALL_LOG" "gamma-backend" "--tenant beta touched unrelated gamma-backend"
contains "$VERIFY_LOG" "VERIFY --nats-only --config $TEST_ROOT/valid.env --tenant beta" "--tenant was not forwarded to post-fix verifier"

run_sync --config "$TEST_ROOT/valid.env" --tenant missing-tenant
[ "$RUN_STATUS" -eq 1 ] || fail "missing --tenant should exit 1 (got $RUN_STATUS)"
contains "$OUTPUT" "Dokku backend app 'missing-tenant-backend' was not found" "missing tenant error unclear"

# Prefix scoping: TENANT_NAME_PREFIX=dev-
reset_state
write_valid_config "$TEST_ROOT/dev.env" "dev-" ""
add_app "dev-acme-backend" "nats://host.docker.internal:4222" "old_user" "$STALE_PASS" "tenant_dev_acme" yes yes running \
    "nats://host.docker.internal:4222" "old_user" "$STALE_PASS" "172.17.0.1 host.docker.internal"
add_app "prod-other-backend" "nats://host.docker.internal:4222" "old_user" "$STALE_PASS" "tenant_prod_other" yes yes running \
    "nats://host.docker.internal:4222" "old_user" "$STALE_PASS" "172.17.0.1 host.docker.internal"
run_sync --config "$TEST_ROOT/dev.env" --no-verify
[ "$RUN_STATUS" -eq 0 ] || { cat "$OUTPUT" >&2; fail "prefixed fleet sync failed"; }
contains "$CALL_LOG" "ps:restart dev-acme-backend" "in-scope dev-acme was not synced"
not_contains "$CALL_LOG" "prod-other-backend" "out-of-scope prod-other was touched"

# Explicit DB prefix scoping when app names are unprefixed
reset_state
write_valid_config "$TEST_ROOT/dbpref.env" "" "tenant_dev_"
add_app "acme-backend" "nats://host.docker.internal:4222" "old_user" "$STALE_PASS" "tenant_prod_other" yes yes running \
    "nats://host.docker.internal:4222" "old_user" "$STALE_PASS" "172.17.0.1 host.docker.internal"
run_sync --config "$TEST_ROOT/dbpref.env" --no-verify
[ "$RUN_STATUS" -eq 0 ] || { cat "$OUTPUT" >&2; fail "DB prefix skip failed"; }
not_contains "$CALL_LOG" "acme-backend" "out-of-scope DBNAME app was touched"
contains "$OUTPUT" "skipped_out_of_scope=1" "skipped_out_of_scope count missing"
pass "--tenant targeting, prefix scoping, and missing-tenant fail-closed checks work"

echo
echo "=== 7. Daemon drift warning, partial failure resilience, secret redaction on error, verifier failure propagation ==="
reset_state
write_valid_config "$TEST_ROOT/valid.env"
set_daemon_state "true" "ssda_nats" "$DAEMON_STALE_PASS"
add_app "broken-backend" "nats://host.docker.internal:4222" "old_user" "$STALE_PASS" "tenant_broken" yes yes running \
    "nats://host.docker.internal:4222" "old_user" "$STALE_PASS" "172.17.0.1 host.docker.internal"
add_app "good-backend" "nats://host.docker.internal:4222" "old_user" "$STALE_PASS" "tenant_good" yes yes running \
    "nats://host.docker.internal:4222" "old_user" "$STALE_PASS" "172.17.0.1 host.docker.internal"
touch "$STATE_DIR/apps/broken-backend/fail_restart"

run_sync --config "$TEST_ROOT/valid.env" --no-verify
[ "$RUN_STATUS" -eq 1 ] || fail "partial failure should exit 1 (got $RUN_STATUS)"
contains "$OUTPUT" "Running 'zatca-daemon' container has drifted NATS_PASSWORD" "daemon drift warning missing"
contains "$OUTPUT" "setup-zatca-daemon.sh --config $TEST_ROOT/valid.env --recreate" "daemon recreate hint missing"
contains "$OUTPUT" "[REDACTED]" "secret in failed command stderr was not redacted"
contains "$CALL_LOG" "ps:restart good-backend" "script stopped early instead of continuing to good-backend"
contains "$OUTPUT" "updated=1" "good-backend should still succeed"
contains "$OUTPUT" "failed=1" "failed count should be 1"
assert_no_secrets

# Post-fix verifier non-zero exit propagates
reset_state
write_valid_config "$TEST_ROOT/valid.env"
add_app "beta-backend" "nats://host.docker.internal:4222" "old_user" "$STALE_PASS" "tenant_beta" yes yes running \
    "nats://host.docker.internal:4222" "old_user" "$STALE_PASS" "172.17.0.1 host.docker.internal"
MOCK_VERIFY_EXIT=1 run_sync --config "$TEST_ROOT/valid.env"
[ "$RUN_STATUS" -eq 1 ] || fail "post-fix verifier failure should propagate exit 1 (got $RUN_STATUS)"
pass "daemon drift warning, partial failure resilience, error secret redaction, and verifier exit propagation work"

echo
echo "ALL SYNC-TENANT-NATS TESTS PASSED"
