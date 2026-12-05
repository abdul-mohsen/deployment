#!/usr/bin/env bash
set -euo pipefail

REPO_DIR="${REPO_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
cd "$REPO_DIR"

pass() { echo "PASS: $*"; }
fail() { echo "FAIL: $*" >&2; exit 1; }

SCRIPT="scripts/logs-zatca-daemon.sh"
[ -f "$SCRIPT" ] || fail "missing $SCRIPT"
bash -n "$SCRIPT" || fail "syntax error in $SCRIPT"
pass "syntax check passes"

SCRATCH="$REPO_DIR/.test-logs-zatca-daemon.$$"
rm -rf "$SCRATCH"
mkdir -p "$SCRATCH/bin"
trap 'rm -rf "$SCRATCH"' EXIT

DOCKER_LOG="$SCRATCH/docker.log"
CURL_LOG="$SCRATCH/curl.log"
CURL_STDIN_LOG="$SCRATCH/curl-stdin.log"
: > "$DOCKER_LOG"
: > "$CURL_LOG"
: > "$CURL_STDIN_LOG"

cat > "$SCRATCH/config.env" <<'EOF'
ZATCA_DAEMON_CONTAINER=zatca-daemon-qa
ZATCA_MONITOR_PASSWORD='mon-secret-$1/pass&x'
NATS_PASSWORD=nats-secret-value-42
ZATCA_DB_PASSWORD=db-secret-value-99
ZATCA_ADMIN_DB_PASSWORD=admin-db-secret-77
ZATCA_ENCRYPT_KEY=0123456789abcdef0123456789abcdef
ZATCA_SMTP_PASSWORD=smtp-secret-value-55
OPENOBSERVE_TENANT_OTLP_TOKEN=otlp-token-secret-88
OTEL_EXPORTER_OTLP_HEADERS='Authorization=Basic b3RscC1oZWFkZXItc2VjcmV0'
ZATCA_NATS_MONITOR_HOST=127.0.0.1
ZATCA_NATS_MONITOR_PORT=8222
EOF

cat > "$SCRATCH/bin/docker" <<EOF
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "\$*" >> "$DOCKER_LOG"
case "\${1:-}" in
    inspect)
        if [ "\${FAKE_MISSING_CONTAINER:-0}" = "1" ]; then
            exit 1
        fi
        if [[ "\$*" == *"--format"* ]]; then
            echo "state=running health=healthy restarts=0 started_at=2026-12-05T10:00:00Z image=zatca-daemon:test"
        fi
        exit 0
        ;;
    logs)
        cat <<'LOGS'
2026-12-05T10:00:01Z INFO zatca startup ok container=zatca-daemon-qa
2026-12-05T10:00:02Z WARN leak check mon=mon-secret-\$1/pass&x nats=nats-secret-value-42 db=db-secret-value-99
2026-12-05T10:00:03Z WARN extra admin=admin-db-secret-77 enc=0123456789abcdef0123456789abcdef smtp=smtp-secret-value-55
2026-12-05T10:00:04Z WARN otel tok=otlp-token-secret-88 hdr=Authorization=Basic b3RscC1oZWFkZXItc2VjcmV0
2026-12-05T10:00:05Z ERROR invoice submission failed error_code=zatca_503
LOGS
        exit 0
        ;;
    *)
        echo "unexpected docker command: \$*" >&2
        exit 2
        ;;
esac
EOF
chmod +x "$SCRATCH/bin/docker"

cat > "$SCRATCH/bin/curl" <<EOF
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "\$*" >> "$CURL_LOG"
cat > "$CURL_STDIN_LOG"
printf '{"status":"ok","monitor_debug":"mon-secret-\$1/pass&x"}\n__HTTP_CODE__=200\n'
EOF
chmod +x "$SCRATCH/bin/curl"

export PATH="$SCRATCH/bin:$PATH"

echo "=== 1. Default run + secret redaction ==="
out="$(DEPLOY_LOG_STDERR=0 bash "$SCRIPT" --config "$SCRATCH/config.env")"
grep -Fq 'zatca startup ok container=zatca-daemon-qa' <<<"$out" \
    || fail "expected log output missing"
grep -Fq 'logs --tail 200 zatca-daemon-qa' "$DOCKER_LOG" \
    || fail "docker logs did not receive default --tail 200 and configured container"
for secret in \
    'mon-secret-$1/pass&x' \
    'nats-secret-value-42' \
    'db-secret-value-99' \
    'admin-db-secret-77' \
    '0123456789abcdef0123456789abcdef' \
    'smtp-secret-value-55' \
    'otlp-token-secret-88' \
    'b3RscC1oZWFkZXItc2VjcmV0'; do
    if grep -Fq "$secret" <<<"$out"; then
        fail "secret leaked in log output: $secret"
    fi
done
grep -Fq '[REDACTED]' <<<"$out" || fail "redaction placeholder missing"
pass "all configured secrets are redacted"

echo "=== 2. --tail, --since, --timestamps, --grep (fixed-string post-redaction), --with-health ==="
: > "$DOCKER_LOG"
: > "$CURL_LOG"
: > "$CURL_STDIN_LOG"
out="$(DEPLOY_LOG_STDERR=0 bash "$SCRIPT" --config "$SCRATCH/config.env" \
    --tail 50 --since 1d --timestamps --with-health --grep 'invoice submission')"
grep -Fq 'logs --tail 50 --since 24h -t zatca-daemon-qa' "$DOCKER_LOG" \
    || fail "docker logs args mismatch: $(cat "$DOCKER_LOG")"
grep -Fq '=== ZATCA daemon status (zatca-daemon-qa) ===' <<<"$out" \
    || fail "health status header missing"
grep -Fq 'healthz: http=200' <<<"$out" \
    || fail "healthz summary missing"
if grep -Fq 'mon-secret-$1/pass&x' <<<"$out" || grep -Fq 'mon-secret-$1/pass&x' "$CURL_LOG"; then
    fail "monitor password leaked in --with-health output or curl argv"
fi
grep -Fq 'invoice submission failed' <<<"$out" \
    || fail "matching grep line missing"
if grep -Fq 'zatca startup ok' <<<"$out"; then
    fail "non-matching line leaked past --grep filter"
fi
pass "flags, day conversion, health summary, and post-redaction grep work"

echo "=== 3. --grep cannot act as secret oracle or inject flags ==="
out="$(DEPLOY_LOG_STDERR=0 bash "$SCRIPT" --config "$SCRATCH/config.env" --grep 'nats-secret-value-42')"
if [ -n "$out" ]; then
    fail "--grep matched a redacted secret value: $out"
fi
out="$(DEPLOY_LOG_STDERR=0 bash "$SCRIPT" --config "$SCRATCH/config.env" --grep '--version')"
[ -z "$out" ] || fail "flag-like --grep pattern behaved unexpectedly"
pass "post-redaction fixed-string grep prevents secret oracle and flag injection"

echo "=== 4. RFC3339 --since and --follow ==="
: > "$DOCKER_LOG"
DEPLOY_LOG_STDERR=0 bash "$SCRIPT" --config "$SCRATCH/config.env" \
    --since '2026-12-05T10:00:00Z' --follow >/dev/null
grep -Fq 'logs --tail 200 --since 2026-12-05T10:00:00Z -f zatca-daemon-qa' "$DOCKER_LOG" \
    || fail "RFC3339 --since / --follow not forwarded properly"
pass "RFC3339 --since and --follow forwarded"

echo "=== 5. Fail-closed validations ==="
for bad_args in \
    "--config $SCRATCH/does-not-exist.env" \
    "--env-file $SCRATCH/does-not-exist.env" \
    "--config $SCRATCH/config.env --tail 0" \
    "--config $SCRATCH/config.env --tail 5001" \
    "--config $SCRATCH/config.env --tail 99999999999999999999" \
    "--config $SCRATCH/config.env --tail abc" \
    "--config $SCRATCH/config.env --since --follow" \
    "--config $SCRATCH/config.env --since 0h" \
    "--config $SCRATCH/config.env --since '1h;rm -rf /'" \
    "--config $SCRATCH/config.env --unknown-flag"; do
    # shellcheck disable=SC2086
    if DEPLOY_LOG_STDERR=0 bash "$SCRIPT" $bad_args >/dev/null 2>&1; then
        fail "expected failure for args: $bad_args"
    fi
done
if FAKE_MISSING_CONTAINER=1 DEPLOY_LOG_STDERR=0 bash "$SCRIPT" --config "$SCRATCH/config.env" >/dev/null 2>&1; then
    fail "expected failure when container is missing"
fi
pass "fail-closed validations reject bad configs, flags, and missing containers"

echo
echo "ALL ZATCA DAEMON LOGS TESTS PASSED"
