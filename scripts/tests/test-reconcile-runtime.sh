#!/usr/bin/env bash
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TEST_DIR="$REPO_DIR/scripts/tests/.reconcile-runtime.$$"
BIN_DIR="$TEST_DIR/bin"
STATE_DIR="$TEST_DIR/state"
mkdir -p "$BIN_DIR" "$STATE_DIR"
trap 'rm -rf "$TEST_DIR"' EXIT

PASS() { echo "PASS: $*"; }
FAIL() { echo "FAIL: $*"; exit 1; }
assert_eq() {
    [ "$1" = "$2" ] || FAIL "$3 (expected '$2', got '$1')"
}

echo "=== 1. changed scripts parse ==="
for f in scripts/lib.sh scripts/auto-pull.sh scripts/setup-dev-tenant.sh scripts/webhook-server.sh scripts/setup.sh scripts/status.sh; do
    bash -n "$REPO_DIR/$f" && PASS "syntax $f" || FAIL "syntax $f"
done

echo
echo "=== 2. canonical digest state and transitions ==="
(
    cd "$REPO_DIR"
    export AUTO_PULL_STATE_DIR="$STATE_DIR" DEV_TAG=dev
    # shellcheck source=../lib.sh
    source scripts/lib.sh
    path="$(auto_pull_digest_path backend dev)"
    assert_eq "$path" "$STATE_DIR/backend-dev.digest" "canonical backend/dev state path"
    auto_pull_digest_write backend dev sha256:first repo/api "$STATE_DIR"
    assert_eq "$(auto_pull_digest_read backend dev "$STATE_DIR")" "sha256:first" "first digest is readable"
    auto_pull_digest_write backend dev sha256:second repo/api "$STATE_DIR"
    assert_eq "$(auto_pull_digest_read backend dev "$STATE_DIR")" "sha256:second" "digest transition is readable"
    grep -q '^last_seen_digest=sha256:second$' "$path" || FAIL "last-seen digest missing"
    grep -q '^last_deployed_digest=sha256:second$' "$path" || FAIL "last-deployed digest missing"
    [ ! -e "${path}.$$" ] || FAIL "atomic state temporary file was left behind"
    printf 'sha256:legacy\n' > "$STATE_DIR/frontend.digest"
    assert_eq "$(auto_pull_digest_read frontend dev "$STATE_DIR")" "sha256:legacy" "legacy state remains compatible"
)
PASS "canonical state path, transition, atomic write, and legacy read"

echo
echo "=== 3. cron install and status diagnostics ==="
cat > "$BIN_DIR/crontab" <<'STUB'
#!/usr/bin/env bash
state="${CRONTAB_STATE:?}"
if [ "${CRONTAB_ERROR:-0}" = "1" ]; then
    echo "crontab permission denied" >&2
    exit 2
fi
if [ "$1" = "-l" ]; then
    [ -f "$state" ] || { echo "no crontab for test-user" >&2; exit 1; }
    cat "$state"
    exit 0
fi
if [ "$1" = "-" ]; then
    cat > "$state"
    exit 0
fi
exit 2
STUB
chmod +x "$BIN_DIR/crontab"
printf '# unrelated entry\n*/5 * * * * /opt/other.sh\n*/2 * * * * /old/auto-pull.sh\n' > "$TEST_DIR/crontab"
(
    cd "$REPO_DIR"
    export PATH="$BIN_DIR:$PATH" CRONTAB_STATE="$TEST_DIR/crontab"
    source scripts/lib.sh
    ensure_auto_pull_schedule "$REPO_DIR/scripts/auto-pull.sh" "$TEST_DIR/config.env"
    grep -q '^# unrelated entry$' "$CRONTAB_STATE" || FAIL "unrelated cron entry was removed"
    ! grep -q '/old/auto-pull.sh' "$CRONTAB_STATE" || FAIL "old auto-pull entry was not replaced"
    grep -q "$REPO_DIR/scripts/auto-pull.sh" "$CRONTAB_STATE" || FAIL "canonical auto-pull entry missing"
    assert_eq "$(auto_pull_cron_status "$REPO_DIR/scripts/auto-pull.sh" | cut -f1)" "active" "active cron status"
    rm -f "$CRONTAB_STATE"
    assert_eq "$(auto_pull_cron_status "$REPO_DIR/scripts/auto-pull.sh" | cut -f1)" "absent" "missing cron status"
    export CRONTAB_ERROR=1
    assert_eq "$(auto_pull_cron_status "$REPO_DIR/scripts/auto-pull.sh" | cut -f1)" "error" "cron read error status"
)
PASS "cron setup preserves unrelated entries and reports active/absent/error"

echo
echo "=== 4. Docker Hub failures are non-success ==="
cat > "$BIN_DIR/curl" <<'STUB'
#!/usr/bin/env bash
exit 7
STUB
chmod +x "$BIN_DIR/curl"
(
    cd "$REPO_DIR"
    if PATH="$BIN_DIR:$PATH" bash -c 'source scripts/lib.sh; get_remote_digest repo/api dev'; then
        FAIL "digest lookup failure returned success"
    fi
)
PASS "digest lookup failure is surfaced"
cat > "$BIN_DIR/curl" <<'STUB'
#!/usr/bin/env bash
case "$*" in
    *auth.docker.io*) printf '{"token":"test-token"}' ;;
    *) printf 'HTTP/1.1 200 OK\r\nDocker-Content-Digest: sha256:test\r\n\r\n' ;;
esac
STUB
chmod +x "$BIN_DIR/curl"
DIGEST="$(PATH="$BIN_DIR:$PATH" bash -c 'source scripts/lib.sh; get_remote_digest repo/api dev')"
assert_eq "$DIGEST" "sha256:test" "mutable tag resolves to digest"
PASS "mutable dev tag resolves to a manifest digest"

echo
echo "=== 5. webhook and poller share state writer ==="
grep -q 'auto_pull_digest_read' scripts/auto-pull.sh \
    && grep -q 'auto_pull_digest_write' scripts/auto-pull.sh \
    && grep -q 'auto_pull_digest_write' scripts/webhook-server.sh \
    && ! grep -q 'digest_dir}/${app_type}.digest' scripts/webhook-server.sh \
    && PASS "webhook and poller use canonical state helpers" \
    || FAIL "webhook/poller state paths diverged"
grep -q 'return 1' scripts/auto-pull.sh \
    && grep -q '502 Bad Gateway' scripts/webhook-server.sh \
    && PASS "polling/webhook failures remain retryable" \
    || FAIL "failure responses are not explicit"

echo
echo "=== 6. auto-pull.sh forwards --config to backup and deploy-all ==="
AP_DIR="$TEST_DIR/auto-pull-sandbox"
AP_SCRIPTS="$AP_DIR/scripts"
AP_BIN="$AP_DIR/bin"
AP_STATE="$AP_DIR/state"
AP_TENANT_STATE="$AP_DIR/tenant-state"
mkdir -p "$AP_SCRIPTS" "$AP_BIN" "$AP_STATE" "$AP_TENANT_STATE"
cp "$REPO_DIR/scripts/lib.sh" "$AP_SCRIPTS/lib.sh"
cp "$REPO_DIR/scripts/auto-pull.sh" "$AP_SCRIPTS/auto-pull.sh"
chmod +x "$AP_SCRIPTS/auto-pull.sh"

cat > "$AP_DIR/config.env" <<'CFG'
DOCKERHUB_USERNAME=decoyuser
DEV_TENANT=decoy
DEV_TAG=decoy-tag
TENANT_NAME_PREFIX=decoy
CFG

AP_CUSTOM_CFG="$AP_DIR/custom.env"
cat > "$AP_CUSTOM_CFG" <<CFG
DOCKERHUB_USERNAME=customuser
DEV_TENANT=sandbox
DEV_TAG=qa
TENANT_NAME_PREFIX=stage
AUTO_PULL_STATE_DIR=$AP_STATE
TENANT_STATE_DIR=$AP_TENANT_STATE
CFG

cat > "$AP_BIN/docker" <<'STUB'
#!/usr/bin/env bash
case "$1" in
    ps)
        echo dokku
        ;;
    exec)
        case "$*" in
            *" hostname"*) echo dokku-host ;;
            *" grep -q"*) exit 0 ;;
            *"dokku apps:exists stage-sandbox-backend"*) exit 0 ;;
            *) exit 1 ;;
        esac
        ;;
esac
STUB
chmod +x "$AP_BIN/docker"

cat > "$AP_BIN/curl" <<'STUB'
#!/usr/bin/env bash
case "$*" in
    *auth.docker.io*) printf '{"token":"test-token"}' ;;
    *) printf 'HTTP/1.1 200 OK\r\nDocker-Content-Digest: sha256:customdigest\r\n\r\n' ;;
esac
STUB
chmod +x "$AP_BIN/curl"

cat > "$AP_SCRIPTS/backup-tenant.sh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${AP_BACKUP_ARGS:?}"
STUB
chmod +x "$AP_SCRIPTS/backup-tenant.sh"

cat > "$AP_SCRIPTS/deploy-all.sh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${AP_DEPLOY_ARGS:?}"
STUB
chmod +x "$AP_SCRIPTS/deploy-all.sh"

AP_BACKUP_ARGS="$AP_DIR/backup.args"
AP_DEPLOY_ARGS="$AP_DIR/deploy.args"
PATH="$AP_BIN:$PATH" \
    DEPLOY_LOG_STDERR=0 \
    AP_BACKUP_ARGS="$AP_BACKUP_ARGS" \
    AP_DEPLOY_ARGS="$AP_DEPLOY_ARGS" \
    bash "$AP_SCRIPTS/auto-pull.sh" --type backend --config "$AP_CUSTOM_CFG" >/dev/null

assert_eq "$(cat "$AP_BACKUP_ARGS")" \
    "stage-sandbox --origin auto --owner auto-redeploy --require-verified --no-prune --config $AP_CUSTOM_CFG" \
    "auto-pull.sh did not forward custom --config to backup-tenant.sh"
assert_eq "$(cat "$AP_DEPLOY_ARGS")" \
    "customuser/ifritah-api:qa --type backend --tenant stage-sandbox --skip-canary --config $AP_CUSTOM_CFG" \
    "auto-pull.sh did not forward custom --config to deploy-all.sh"
assert_eq "$(bash -c 'source "$1"; auto_pull_digest_read_for_tenant backend qa stage-sandbox "$2"' bash "$AP_SCRIPTS/lib.sh" "$AP_STATE")" \
    "sha256:customdigest" \
    "auto-pull.sh did not persist digest under custom config state dir"
if PATH="$AP_BIN:$PATH" bash "$AP_SCRIPTS/auto-pull.sh" --config "$AP_DIR/missing.env" >/dev/null 2>&1; then
    FAIL "auto-pull.sh accepted a missing explicit --config file"
fi
if PATH="$AP_BIN:$PATH" bash "$AP_SCRIPTS/auto-pull.sh" --config >/dev/null 2>&1; then
    FAIL "auto-pull.sh accepted --config without a path"
fi
PASS "auto-pull.sh loads custom --config and forwards it to backup-tenant.sh and deploy-all.sh"

echo
echo "=== 7. setup-dev-tenant.sh parses --config before sourcing and forwards it ==="
SD_DIR="$TEST_DIR/setup-dev-sandbox"
SD_SCRIPTS="$SD_DIR/scripts"
SD_BIN="$SD_DIR/bin"
mkdir -p "$SD_SCRIPTS" "$SD_BIN"
cp "$REPO_DIR/scripts/lib.sh" "$SD_SCRIPTS/lib.sh"
cp "$REPO_DIR/scripts/setup-dev-tenant.sh" "$SD_SCRIPTS/setup-dev-tenant.sh"
chmod +x "$SD_SCRIPTS/setup-dev-tenant.sh"

cat > "$SD_DIR/config.env" <<'CFG'
DOCKERHUB_USERNAME=decoyuser
DEV_TENANT=decoy
DEV_TAG=decoy-tag
BASE_DOMAIN=decoy.example.com
PUBLIC_PROTOCOL=http
TENANT_NAME_PREFIX=decoy
CFG

SD_CUSTOM_CFG="$SD_DIR/custom.env"
cat > "$SD_CUSTOM_CFG" <<'CFG'
DOCKERHUB_USERNAME=customuser
DEV_TENANT=alpha
DEV_TAG=release-9
BASE_DOMAIN=custom.example.com
PUBLIC_PROTOCOL=https
TENANT_NAME_PREFIX=dev
CFG

cat > "$SD_BIN/docker" <<'STUB'
#!/usr/bin/env bash
case "$1" in
    ps)
        echo dokku
        ;;
    exec)
        case "$*" in
            *" hostname"*) echo dokku-host ;;
            *" grep -q"*) exit 0 ;;
            *"dokku apps:exists"*) exit 1 ;;
            *) exit 0 ;;
        esac
        ;;
esac
STUB
chmod +x "$SD_BIN/docker"

for child in create-tenant.sh set-tenant-image.sh deploy-all.sh; do
    cat > "$SD_SCRIPTS/$child" <<STUB
#!/usr/bin/env bash
printf '%s %s\n' "$child" "\$*" >> "\${SD_CALLS_LOG:?}"
STUB
    chmod +x "$SD_SCRIPTS/$child"
done

SD_CALLS_LOG="$SD_DIR/calls.log"
SD_OUT="$(
    PATH="$SD_BIN:$PATH" \
    SD_CALLS_LOG="$SD_CALLS_LOG" \
    bash "$SD_SCRIPTS/setup-dev-tenant.sh" --frontend --config "$SD_CUSTOM_CFG"
)"
grep -Fqx "create-tenant.sh dev-alpha --git-only --config $SD_CUSTOM_CFG" "$SD_CALLS_LOG" \
    || FAIL "setup-dev-tenant.sh did not forward --config to create-tenant.sh: $(cat "$SD_CALLS_LOG")"
grep -Fqx "set-tenant-image.sh dev-alpha --backend customuser/ifritah-api:release-9 --config $SD_CUSTOM_CFG" "$SD_CALLS_LOG" \
    || FAIL "setup-dev-tenant.sh did not forward --config to set-tenant-image.sh (backend)"
grep -Fqx "set-tenant-image.sh dev-alpha --frontend customuser/ifritah-web:release-9 --config $SD_CUSTOM_CFG" "$SD_CALLS_LOG" \
    || FAIL "setup-dev-tenant.sh did not forward --config to set-tenant-image.sh (frontend)"
grep -Fqx "deploy-all.sh customuser/ifritah-api:release-9 --type backend --tenant dev-alpha --skip-canary --config $SD_CUSTOM_CFG" "$SD_CALLS_LOG" \
    || FAIL "setup-dev-tenant.sh did not forward --config to deploy-all.sh (backend)"
grep -Fqx "deploy-all.sh customuser/ifritah-web:release-9 --type frontend --tenant dev-alpha --skip-canary --config $SD_CUSTOM_CFG" "$SD_CALLS_LOG" \
    || FAIL "setup-dev-tenant.sh did not forward --config to deploy-all.sh (frontend)"
printf '%s\n' "$SD_OUT" | grep -Fq "https://dev-alpha.custom.example.com" \
    || FAIL "setup-dev-tenant.sh did not use BASE_DOMAIN/PUBLIC_PROTOCOL from custom config"

: > "$SD_CALLS_LOG"
PATH="$SD_BIN:$PATH" \
    SD_CALLS_LOG="$SD_CALLS_LOG" \
    bash "$SD_SCRIPTS/setup-dev-tenant.sh" --env-file="$SD_CUSTOM_CFG" --name beta --tag v2 >/dev/null
grep -Fqx "deploy-all.sh customuser/ifritah-api:v2 --type backend --tenant dev-beta --skip-canary --config $SD_CUSTOM_CFG" "$SD_CALLS_LOG" \
    || FAIL "setup-dev-tenant.sh CLI --name/--tag did not override custom config values"

if PATH="$SD_BIN:$PATH" bash "$SD_SCRIPTS/setup-dev-tenant.sh" --config "$SD_DIR/missing.env" >/dev/null 2>&1; then
    FAIL "setup-dev-tenant.sh accepted a missing explicit --config file"
fi
if PATH="$SD_BIN:$PATH" bash "$SD_SCRIPTS/setup-dev-tenant.sh" --config >/dev/null 2>&1; then
    FAIL "setup-dev-tenant.sh accepted --config without a path"
fi
PASS "setup-dev-tenant.sh parses --config before sourcing and forwards it to all child scripts"

echo
echo "=== 8. webhook-server.sh loads and forwards --config when present ==="
WH_DIR="$TEST_DIR/webhook-sandbox"
WH_SCRIPTS="$WH_DIR/scripts"
WH_BIN="$WH_DIR/bin"
WH_STATE="$WH_DIR/state"
mkdir -p "$WH_SCRIPTS" "$WH_BIN" "$WH_STATE"
cp "$REPO_DIR/scripts/lib.sh" "$WH_SCRIPTS/lib.sh"
cp "$REPO_DIR/scripts/webhook-server.sh" "$WH_SCRIPTS/webhook-server.sh"
chmod +x "$WH_SCRIPTS/webhook-server.sh"

WH_CUSTOM_CFG="$WH_DIR/custom.env"
cat > "$WH_CUSTOM_CFG" <<CFG
WEBHOOK_SECRET=from-custom-cfg
TENANT_NAME_PREFIX=stage
AUTO_PULL_STATE_DIR=$WH_STATE
CFG

cat > "$WH_BIN/curl" <<'STUB'
#!/usr/bin/env bash
case "$*" in
    *auth.docker.io*) printf '{"token":"test-token"}' ;;
    *) printf 'HTTP/1.1 200 OK\r\nDocker-Content-Digest: sha256:whcustom\r\n\r\n' ;;
esac
STUB
chmod +x "$WH_BIN/curl"

cat > "$WH_BIN/deploy-stub.sh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${WH_DEPLOY_ARGS:?}"
STUB
chmod +x "$WH_BIN/deploy-stub.sh"

wh_body='{"type":"backend","image":"repo/api:dev","tenant":"acme"}'
wh_resp="$(
    printf 'POST /deploy HTTP/1.1\r\nAuthorization: Bearer from-custom-cfg\r\nContent-Length: %s\r\n\r\n%s' \
        "${#wh_body}" "$wh_body" |
        WEBHOOK_SERVER_TEST_MODE=1 \
        WEBHOOK_LOG_FILE="$WH_DIR/webhook.log" \
        WEBHOOK_DEPLOY_SCRIPT="$WH_BIN/deploy-stub.sh" \
        WH_DEPLOY_ARGS="$WH_DIR/deploy-custom.args" \
        PATH="$WH_BIN:$PATH" \
        bash -c 'source "$1" --config "$2"; handle_request' bash "$WH_SCRIPTS/webhook-server.sh" "$WH_CUSTOM_CFG"
)"
printf '%s' "$wh_resp" | grep -Fq "200 OK" || FAIL "webhook with custom --config did not return 200 OK"
assert_eq "$(cat "$WH_DIR/deploy-custom.args")" \
    "repo/api:dev --type backend --tenant stage-acme --config $WH_CUSTOM_CFG" \
    "webhook-server.sh did not forward --config to deploy script"

wh_resp_no_cfg="$(
    printf 'POST /deploy HTTP/1.1\r\nAuthorization: Bearer env-secret\r\nContent-Length: %s\r\n\r\n%s' \
        "${#wh_body}" "$wh_body" |
        WEBHOOK_SECRET=env-secret \
        WEBHOOK_SERVER_TEST_MODE=1 \
        WEBHOOK_LOG_FILE="$WH_DIR/webhook.log" \
        WEBHOOK_DEPLOY_SCRIPT="$WH_BIN/deploy-stub.sh" \
        AUTO_PULL_STATE_DIR="$WH_DIR/state-nocfg" \
        WH_DEPLOY_ARGS="$WH_DIR/deploy-nocfg.args" \
        PATH="$WH_BIN:$PATH" \
        bash -c 'source "$1"; handle_request' bash "$WH_SCRIPTS/webhook-server.sh"
)"
printf '%s' "$wh_resp_no_cfg" | grep -Fq "200 OK" || FAIL "webhook without config file did not return 200 OK"
assert_eq "$(cat "$WH_DIR/deploy-nocfg.args")" \
    "repo/api:dev --type backend --tenant acme" \
    "webhook-server.sh unexpectedly passed --config when no config file existed"

if WEBHOOK_SERVER_TEST_MODE=1 bash "$WH_SCRIPTS/webhook-server.sh" --config "$WH_DIR/missing.env" >/dev/null 2>&1; then
    FAIL "webhook-server.sh accepted a missing explicit --config file"
fi
if WEBHOOK_SERVER_TEST_MODE=1 bash "$WH_SCRIPTS/webhook-server.sh" --config >/dev/null 2>&1; then
    FAIL "webhook-server.sh accepted --config without a path"
fi
PASS "webhook-server.sh loads custom --config, forwards it only when present, and rejects missing --config"

echo
echo "All reconciliation runtime tests passed."
