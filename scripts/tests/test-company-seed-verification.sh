#!/usr/bin/env bash
# Deterministic contract tests for the tenant company seed and target checks.
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$REPO_DIR"

pass() { echo "PASS: $*"; }
fail() { echo "FAIL: $*" >&2; exit 1; }

TEST_DIR="$REPO_DIR/.test-company-seed-verification.$$"
BIN="$TEST_DIR/bin"
mkdir -p "$BIN" "$TEST_DIR/logs"
trap 'rm -rf "$TEST_DIR"' EXIT

cat > "$BIN/mysql" <<'STUB'
#!/usr/bin/env bash
args="$*"
input="$(cat || true)"
via="host"
[ "${STUB_VIA_DOCKER:-0}" = "1" ] && via="docker"
printf 'VIA=%s ARGS=%s\n' "$via" "$args" >> "${STUB_MYSQL_LOG:?}"

if [[ "$args $input" == *"SELECT IFNULL(tenant_key, '') FROM tenant"* ]]; then
    printf '%s\n' "${STUB_REGISTRY_KEY:-anime-tenant-key}"
    exit 0
fi

if [[ "$args $input" == *"information_schema.tables"* ]]; then
    case "${STUB_SCHEMA_CHECK_MODE:-ok}" in
        ok) exit 0 ;;
        fail)
            echo "ERROR 1045 (28000): Access denied for user 'usr_anime'@'localhost' (using password: YES)" >&2
            exit 1
            ;;
        missing)
            printf 'company\nstore\n'
            exit 0
            ;;
        *) echo "unknown schema check fixture" >&2; exit 2 ;;
    esac
fi

if [[ "$args $input" == *"SELECT tenant_key FROM company ORDER BY id LIMIT 1"* ]]; then
    count_file="${STUB_ROW_READ_COUNT:?}"
    count=0
    [ ! -f "$count_file" ] || count="$(<"$count_file")"
    count=$((count + 1))
    printf '%s' "$count" > "$count_file"
    case "${STUB_COMPANY_ROW_MODE:-valid}" in
        missing) ;;
        readback-fail)
            if [ "$count" -gt 1 ]; then
                echo "simulated company read-back failure" >&2
                exit 1
            fi
            ;;
        wrong-after-seed)
            if [ "$count" -gt 1 ] && [ -f "${STUB_SEED_WRITTEN:?}" ]; then
                printf '%s\n' "different-tenant-key"
            fi
            ;;
        existing-mismatch) printf '%s\n' "different-tenant-key" ;;
        valid)
            if [ "$count" -gt 1 ] && [ -f "${STUB_SEED_WRITTEN:?}" ]; then
                printf '%s\n' "${STUB_REGISTRY_KEY:-anime-tenant-key}"
            fi
            ;;
        *) echo "unknown company row fixture" >&2; exit 2 ;;
    esac
    exit 0
fi

if [[ "$input" == *"INSERT INTO company"* ]]; then
    printf 'COMPANY_SEED\n' >> "${STUB_MYSQL_LOG:?}"
    if [ "${STUB_SEED_FAIL:-0}" = "1" ]; then
        echo "simulated company seed write failure" >&2
        exit 1
    fi
    : > "${STUB_SEED_WRITTEN:?}"
    exit 0
fi

if [[ "$args $input" == *"SELECT id FROM \`user\` WHERE username="* ]]; then
    if [ "${STUB_USER_LOOKUP_FAIL:-0}" = "1" ]; then
        echo "ERROR 1045 (28000): simulated seed user lookup failure" >&2
        exit 1
    fi
    printf '%s\n' "${STUB_USER_ID:-42}"
    exit 0
fi

if [[ "$input" == *"INSERT INTO user_permission"* ]]; then
    printf 'USER_ROLE_UPDATE\n' >> "${STUB_MYSQL_LOG:?}"
    if [ "${STUB_USER_ROLE_UPDATE_FAIL:-0}" = "1" ]; then
        echo "ERROR 1045 (28000): simulated seed user role update failure" >&2
        exit 1
    fi
    exit 0
fi

exit 0
STUB

cat > "$BIN/docker" <<'STUB'
#!/usr/bin/env bash
args=("$@")
for index in "${!args[@]}"; do
    if [ "${args[$index]}" = "mysql:8.0" ]; then
        argv_has_mysql_pwd_value="no"
        argv_has_tenant_secret="no"
        env_matches_tenant_pwd="no"
        expected_tenant_pwd="${STUB_BACKEND_DB_PASSWORD-tenant-password-marker}"
        if [ -n "$expected_tenant_pwd" ] && [ "${MYSQL_PWD:-}" = "$expected_tenant_pwd" ]; then
            env_matches_tenant_pwd="yes"
        fi
        sanitized=()
        for arg in "${args[@]}"; do
            if [ -n "$expected_tenant_pwd" ] && [[ "$arg" == *"$expected_tenant_pwd"* ]]; then
                argv_has_tenant_secret="yes"
            fi
            case "$arg" in
                MYSQL_PWD=*)
                    argv_has_mysql_pwd_value="yes"
                    sanitized+=("MYSQL_PWD=<redacted>")
                    ;;
                *) sanitized+=("$arg") ;;
            esac
        done
        printf 'DOCKER_MYSQL ENV_TENANT_PWD=%s ARGV_PWD_VALUE=%s ARGV_TENANT_SECRET=%s %s\n' \
            "$env_matches_tenant_pwd" "$argv_has_mysql_pwd_value" "$argv_has_tenant_secret" "${sanitized[*]}" \
            >> "${STUB_DOCKER_LOG:?}"
        mysql_args=("${args[@]:$((index + 2))}")
        STUB_VIA_DOCKER=1 exec "$(command -v mysql)" "${mysql_args[@]}"
    fi
done

case "$*" in
    "ps --format "*)
        printf '%s\n' dokku
        ;;
    *"exec dokku hostname")
        exit 0
        ;;
    *"exec -i dokku dokku config:get"*)
        cat >/dev/null || true
        key="${@: -1}"
        case "$key" in
            HOST) printf '%s\n' "${STUB_BACKEND_HOST:-host.docker.internal:3306}" ;;
            DBNAME) printf '%s\n' "${STUB_BACKEND_DBNAME:-tenant_anime}" ;;
            DB_HOST) printf '%s\n' "${STUB_BACKEND_DB_HOST:-host.docker.internal}" ;;
            DB_PORT) printf '%s\n' "${STUB_BACKEND_DB_PORT:-3306}" ;;
            DB_NAME) printf '%s\n' "${STUB_BACKEND_DB_NAME:-tenant_anime}" ;;
            DBUSER|DB_USER) printf '%s\n' "usr_anime" ;;
            PASSWORD|DB_PASSWORD) printf '%s\n' "${STUB_BACKEND_DB_PASSWORD-tenant-password-marker}" ;;
            *) exit 0 ;;
        esac
        ;;
    *"--entrypoint /app/migrate"*)
        printf 'GOOSE\n' >> "${STUB_DOCKER_LOG:?}"
        ;;
    *"curlimages/curl:"*)
        printf 'REGISTER\n' >> "${STUB_DOCKER_LOG:?}"
        printf '{"ok":true}\n%s\n' "${STUB_REGISTER_HTTP_STATUS:-201}"
        ;;
    *)
        printf 'DOCKER %s\n' "$*" >> "${STUB_DOCKER_LOG:?}"
        ;;
esac
exit 0
STUB

chmod +x "$BIN/"*

CONFIG="$TEST_DIR/config.env"
cat > "$CONFIG" <<EOF
BASE_DOMAIN=example.test
DOKKU_PORT=8080
MYSQL_ROOT_PASSWORD=admin-password-marker
MYSQL_HOST=host.docker.internal
MYSQL_PORT=3306
MYSQL_MASTER_DB=zatca_master
DB_HOST=127.0.0.1
DB_PORT=3306
LOG_DIR=$TEST_DIR/logs
EOF

reset_logs() {
    : > "$TEST_DIR/mysql.log"
    : > "$TEST_DIR/docker.log"
    rm -f "$TEST_DIR/company-row-reads"
    rm -f "$TEST_DIR/company-seed-written"
}

run_init() {
    local mode="${1:---seed-only}"
    shift || true
    reset_logs
    local cfg="${STUB_CONFIG_FILE:-$CONFIG}"
    local -a env_args=(
        LOG_DIR="$TEST_DIR/logs"
        STUB_MYSQL_LOG="$TEST_DIR/mysql.log"
        STUB_DOCKER_LOG="$TEST_DIR/docker.log"
        STUB_ROW_READ_COUNT="$TEST_DIR/company-row-reads"
        STUB_SEED_WRITTEN="$TEST_DIR/company-seed-written"
        MYSQL_CLIENT_MODE="${STUB_MYSQL_CLIENT_MODE:-host}"
        STUB_SEED_FAIL="${STUB_SEED_FAIL:-0}"
        STUB_SCHEMA_CHECK_MODE="${STUB_SCHEMA_CHECK_MODE:-ok}"
        STUB_USER_LOOKUP_FAIL="${STUB_USER_LOOKUP_FAIL:-0}"
        STUB_USER_ROLE_UPDATE_FAIL="${STUB_USER_ROLE_UPDATE_FAIL:-0}"
        STUB_USER_ID="${STUB_USER_ID:-42}"
        STUB_REGISTER_HTTP_STATUS="${STUB_REGISTER_HTTP_STATUS:-201}"
        STUB_COMPANY_ROW_MODE="${STUB_COMPANY_ROW_MODE:-valid}"
        STUB_BACKEND_HOST="${STUB_BACKEND_HOST:-host.docker.internal:3306}"
        STUB_BACKEND_DBNAME="${STUB_BACKEND_DBNAME:-tenant_anime}"
        STUB_BACKEND_DB_HOST="${STUB_BACKEND_DB_HOST:-host.docker.internal}"
        STUB_BACKEND_DB_PORT="${STUB_BACKEND_DB_PORT:-3306}"
        STUB_BACKEND_DB_NAME="${STUB_BACKEND_DB_NAME:-tenant_anime}"
        PATH="$BIN:$PATH"
    )
    if [ "${STUB_BACKEND_DB_PASSWORD+set}" = "set" ]; then
        env_args+=(STUB_BACKEND_DB_PASSWORD="$STUB_BACKEND_DB_PASSWORD")
    fi
    env "${env_args[@]}" \
        bash scripts/init-tenant-db.sh anime "$mode" --config "$cfg" "$@" \
        >"$TEST_DIR/output" 2>&1
}

assert_no_secret_output() {
    if grep -Fq 'admin-password-marker' "$TEST_DIR/output" ||
        grep -Fq 'tenant-password-marker' "$TEST_DIR/output" ||
        grep -Fq 'adminpass123' "$TEST_DIR/output"; then
        fail "database or seed credential leaked in initializer output"
    fi
}

assert_tenant_mysql_used_docker() {
    local expected_host="${1:-host.docker.internal}"
    if grep -Eq '^VIA=host .*-u usr_anime([[:space:]]|$)' "$TEST_DIR/mysql.log"; then
        cat "$TEST_DIR/mysql.log"
        fail "run_tenant_mysql unexpectedly used host mysql CLI for tenant user"
    fi
    if grep -Eq '^DOCKER_MYSQL .*(ARGV_PWD_VALUE=yes|ARGV_TENANT_SECRET=yes|ENV_TENANT_PWD=no).* -u usr_anime([[:space:]]|$)' "$TEST_DIR/docker.log"; then
        cat "$TEST_DIR/docker.log"
        fail "run_tenant_mysql exposed password in docker argv or failed to pass MYSQL_PWD via environment"
    fi
    grep -Fq "DOCKER_MYSQL ENV_TENANT_PWD=yes ARGV_PWD_VALUE=no ARGV_TENANT_SECRET=no run --rm -i --add-host=host.docker.internal:host-gateway -e MYSQL_PWD mysql:8.0 mysql --protocol=TCP -h ${expected_host} -P 3306 -u usr_anime --connect-timeout=5 tenant_anime" "$TEST_DIR/docker.log" || {
        cat "$TEST_DIR/docker.log"
        fail "run_tenant_mysql did not use Docker mysql:8.0 with -e MYSQL_PWD (env-only), --add-host=host.docker.internal:host-gateway, and -h ${expected_host}"
    }
}

assert_no_destructive_recovery() {
    if grep -Eiq 'DROP[[:space:]]+DATABASE|RESTORE[[:space:]]+DATABASE' "$TEST_DIR/mysql.log"; then
        fail "initializer attempted destructive database recovery"
    fi
}

echo "=== matching database aliases seed and read back the backend row ==="
if ! STUB_COMPANY_ROW_MODE=valid run_init --seed-only; then
    cat "$TEST_DIR/output"
    fail "matching seed and target should succeed"
fi
grep -q 'Company seed verified' "$TEST_DIR/output" ||
    fail "successful seed did not report row verification"
grep -q 'Tenant DB initialization complete' "$TEST_DIR/output" ||
    fail "successful row verification did not complete initialization"
grep -Fq -- '--connect-timeout=5' "$TEST_DIR/mysql.log" ||
    fail "initializer MySQL clients did not set a five-second connection timeout"
grep -q 'COMPANY_SEED' "$TEST_DIR/mysql.log" ||
    fail "company seed SQL was not run"
assert_tenant_mysql_used_docker host.docker.internal
assert_no_secret_output
pass "seeded company row and tenant identity are verified (tenant SQL via Docker even with MYSQL_CLIENT_MODE=host)"

echo
echo "=== tenant MySQL uses Docker when MYSQL_CLIENT_MODE=auto and host mysql is on PATH ==="
if ! STUB_MYSQL_CLIENT_MODE=auto STUB_COMPANY_ROW_MODE=valid run_init --seed-only; then
    cat "$TEST_DIR/output"
    fail "MYSQL_CLIENT_MODE=auto seed should succeed"
fi
grep -q 'Company seed verified' "$TEST_DIR/output" ||
    fail "MYSQL_CLIENT_MODE=auto did not report row verification"
grep -q 'Tenant DB initialization complete' "$TEST_DIR/output" ||
    fail "MYSQL_CLIENT_MODE=auto did not complete initialization"
assert_tenant_mysql_used_docker host.docker.internal
assert_no_secret_output
pass "tenant MySQL uses Docker mysql:8.0 when MYSQL_CLIENT_MODE=auto and host mysql is on PATH"

echo
echo "=== remote non-loopback tenant DB host is preserved in Docker MySQL calls ==="
REMOTE_CONFIG="$TEST_DIR/config-remote.env"
cat > "$REMOTE_CONFIG" <<EOF
BASE_DOMAIN=example.test
DOKKU_PORT=8080
MYSQL_ROOT_PASSWORD=admin-password-marker
MYSQL_HOST=db.remote.example
MYSQL_PORT=3306
MYSQL_MASTER_DB=zatca_master
DB_HOST=db.remote.example
DB_PORT=3306
LOG_DIR=$TEST_DIR/logs
EOF
if ! STUB_CONFIG_FILE="$REMOTE_CONFIG" \
    STUB_BACKEND_HOST=db.remote.example:3306 \
    STUB_BACKEND_DB_HOST=db.remote.example \
    STUB_MYSQL_CLIENT_MODE=host \
    STUB_COMPANY_ROW_MODE=valid \
    run_init --seed-only; then
    cat "$TEST_DIR/output"
    fail "remote non-loopback DB host should succeed"
fi
assert_tenant_mysql_used_docker db.remote.example
assert_no_secret_output
pass "remote non-loopback DB host is preserved by mysql_host_for_container"

echo
echo "=== missing tenant DB password fails closed before invoking Docker MySQL ==="
if STUB_BACKEND_DB_PASSWORD="" STUB_COMPANY_ROW_MODE=valid run_init --seed-only; then
    fail "missing tenant DB password was accepted"
fi
grep -qi 'Tenant DB password is missing' "$TEST_DIR/output" || {
    cat "$TEST_DIR/output"
    fail "missing tenant DB password was not reported"
}
! grep -q 'Tenant DB initialization complete' "$TEST_DIR/output" ||
    fail "initializer reported completion without tenant DB password"
! grep -q 'DOCKER_MYSQL' "$TEST_DIR/docker.log" ||
    fail "missing tenant DB password still invoked Docker MySQL"
assert_no_secret_output
pass "missing tenant DB password fails closed"

echo
echo "=== dry-run does not report initialization as verified ==="
if ! run_init --seed-only --dry-run; then
    cat "$TEST_DIR/output"
    fail "seed-only dry-run failed"
fi
grep -q 'Dry run complete: tenant database changes and seed verification were not performed' "$TEST_DIR/output" ||
    fail "dry-run did not distinguish an unverified plan"
! grep -q 'Tenant DB initialization complete' "$TEST_DIR/output" ||
    fail "dry-run reported tenant initialization complete without verification"
[ ! -s "$TEST_DIR/mysql.log" ] ||
    fail "dry-run performed a database operation"
pass "dry-run is clearly not a successful initialization"

echo
echo "=== Docker MySQL helper also bounds initializer connections ==="
if ! STUB_MYSQL_CLIENT_MODE=docker STUB_COMPANY_ROW_MODE=valid run_init --seed-only; then
    cat "$TEST_DIR/output"
    fail "Docker MySQL helper could not verify the company seed"
fi
grep -Fq -- '--connect-timeout=5' "$TEST_DIR/mysql.log" ||
    fail "Docker MySQL helper did not set a five-second connection timeout"
grep -q 'Company seed verified' "$TEST_DIR/output" ||
    fail "Docker MySQL helper did not read back the company seed"
assert_tenant_mysql_used_docker host.docker.internal
assert_no_secret_output
pass "Docker MySQL helper uses a bounded connection and verifies the row"

echo
echo "=== schema-only initialization verifies before returning ==="
if ! STUB_COMPANY_ROW_MODE=valid run_init --schema-only --backend-image example/api:dev; then
    cat "$TEST_DIR/output"
    fail "schema-only initialization with a verified company row failed"
fi
grep -q 'GOOSE' "$TEST_DIR/docker.log" ||
    fail "schema-only initialization did not run backend migrations"
grep -q 'Tenant schema verified' "$TEST_DIR/output" ||
    fail "schema-only initialization did not verify required base tables"
grep -q 'Company seed verified' "$TEST_DIR/output" ||
    fail "schema-only initialization did not verify the company row"
grep -q 'Tenant DB initialization complete' "$TEST_DIR/output" ||
    fail "schema-only initialization did not finish after successful verification"
assert_tenant_mysql_used_docker host.docker.internal
assert_no_secret_output
pass "schema-only path verifies the row after migrations"

echo
echo "=== validate_tenant_schema fails closed when run_tenant_mysql exits non-zero ==="
if STUB_SCHEMA_CHECK_MODE=fail STUB_COMPANY_ROW_MODE=valid \
    run_init --schema-only --backend-image example/api:dev; then
    cat "$TEST_DIR/output"
    fail "validate_tenant_schema accepted a non-zero run_tenant_mysql exit"
fi
grep -q 'Failed to verify required base tables in tenant_anime' "$TEST_DIR/output" || {
    cat "$TEST_DIR/output"
    fail "validate_tenant_schema did not report query failure"
}
! grep -q 'Tenant schema verified' "$TEST_DIR/output" ||
    fail "validate_tenant_schema falsely logged Tenant schema verified on query error"
! grep -q 'Tenant DB initialization complete' "$TEST_DIR/output" ||
    fail "initializer reported completion after schema validation query error"
! grep -q 'COMPANY_SEED' "$TEST_DIR/mysql.log" ||
    fail "initializer proceeded to company seed after schema validation query error"
assert_tenant_mysql_used_docker host.docker.internal
assert_no_secret_output
assert_no_destructive_recovery
pass "validate_tenant_schema fails closed on run_tenant_mysql error"

echo
echo "=== validate_tenant_schema fails closed when required base tables are missing ==="
if STUB_SCHEMA_CHECK_MODE=missing STUB_COMPANY_ROW_MODE=valid \
    run_init --schema-only --backend-image example/api:dev; then
    cat "$TEST_DIR/output"
    fail "validate_tenant_schema accepted missing required base tables"
fi
grep -q 'missing required tables: company,store' "$TEST_DIR/output" || {
    cat "$TEST_DIR/output"
    fail "validate_tenant_schema did not list missing required tables"
}
! grep -q 'Tenant schema verified' "$TEST_DIR/output" ||
    fail "validate_tenant_schema falsely logged Tenant schema verified when tables are missing"
! grep -q 'Tenant DB initialization complete' "$TEST_DIR/output" ||
    fail "initializer reported completion with missing required base tables"
! grep -q 'COMPANY_SEED' "$TEST_DIR/mysql.log" ||
    fail "initializer proceeded to company seed with missing required base tables"
assert_no_secret_output
assert_no_destructive_recovery
pass "validate_tenant_schema fails closed when required base tables are missing"

echo
echo "=== set_user_role / seed_users fails closed when user lookup fails ==="
if STUB_COMPANY_ROW_MODE=valid STUB_USER_LOOKUP_FAIL=1 \
    run_init --seed-only --env ADMIN_USER=admin --env ADMIN_PASSWORD=adminpass123; then
    cat "$TEST_DIR/output"
    fail "seed_users accepted a failed user lookup in set_user_role"
fi
grep -q "Failed to look up seed user 'admin' in tenant_anime" "$TEST_DIR/output" || {
    cat "$TEST_DIR/output"
    fail "set_user_role did not report user lookup failure"
}
! grep -q 'USER_ROLE_UPDATE' "$TEST_DIR/mysql.log" ||
    fail "set_user_role attempted role update after lookup failure"
! grep -q 'Tenant DB initialization complete' "$TEST_DIR/output" ||
    fail "initializer reported completion after seed user lookup failure"
assert_tenant_mysql_used_docker host.docker.internal
assert_no_secret_output
assert_no_destructive_recovery
pass "set_user_role fails closed on user lookup failure"

echo
echo "=== set_user_role / seed_users fails closed when role/permission update fails ==="
if STUB_COMPANY_ROW_MODE=valid STUB_USER_ROLE_UPDATE_FAIL=1 \
    run_init --seed-only --env ADMIN_USER=admin --env ADMIN_PASSWORD=adminpass123; then
    cat "$TEST_DIR/output"
    fail "seed_users accepted a failed role/permission update in set_user_role"
fi
grep -q 'USER_ROLE_UPDATE' "$TEST_DIR/mysql.log" ||
    fail "regression test did not reach the set_user_role UPDATE statement"
grep -q "Failed to update role and permissions for seed user 'admin' in tenant_anime" "$TEST_DIR/output" || {
    cat "$TEST_DIR/output"
    fail "set_user_role did not report role/permission update failure"
}
! grep -q 'Tenant DB initialization complete' "$TEST_DIR/output" ||
    fail "initializer reported completion after set_user_role update failure"
assert_tenant_mysql_used_docker host.docker.internal
assert_no_secret_output
assert_no_destructive_recovery
pass "set_user_role / seed_users fails closed on role update failure"

echo
echo "=== set_user_role / seed_users succeeds via Docker MySQL ==="
if ! STUB_COMPANY_ROW_MODE=valid \
    run_init --seed-only --env ADMIN_USER=admin --env ADMIN_PASSWORD=adminpass123; then
    cat "$TEST_DIR/output"
    fail "seed_users happy path should succeed"
fi
grep -q 'REGISTER' "$TEST_DIR/docker.log" ||
    fail "seed_users did not register admin user"
grep -q 'USER_ROLE_UPDATE' "$TEST_DIR/mysql.log" ||
    fail "seed_users did not update admin role and permissions"
grep -q 'Tenant DB initialization complete' "$TEST_DIR/output" ||
    fail "seed_users did not report completion on success"
assert_tenant_mysql_used_docker host.docker.internal
assert_no_secret_output
pass "set_user_role / seed_users succeeds via Docker MySQL"

echo
echo "=== failed company seed stops initialization ==="
if STUB_SEED_FAIL=1 run_init --seed-only; then
    fail "company seed SQL failure was accepted"
fi
grep -qi 'company/store seed failed' "$TEST_DIR/output" ||
    { cat "$TEST_DIR/output"; fail "seed write failure was not actionable"; }
! grep -q 'Tenant DB initialization complete' "$TEST_DIR/output" ||
    fail "initializer reported completion after seed failure"
assert_no_secret_output
assert_no_destructive_recovery
pass "seed write failure is fail-closed"

echo
echo "=== successful seed command with missing row fails read-back ==="
if STUB_COMPANY_ROW_MODE=missing run_init --seed-only; then
    fail "missing company row was accepted"
fi
grep -qi 'company row or tenant_key is missing' "$TEST_DIR/output" ||
    fail "missing company row was not reported"
! grep -q 'Tenant DB initialization complete' "$TEST_DIR/output" ||
    fail "initializer reported completion without a company row"
assert_no_secret_output
assert_no_destructive_recovery
pass "missing row after seed is fail-closed"

echo
echo "=== company read-back query failure stops initialization ==="
if STUB_COMPANY_ROW_MODE=readback-fail run_init --seed-only; then
    fail "company read-back query failure was accepted"
fi
grep -qi 'could not read back the company seed' "$TEST_DIR/output" ||
    fail "company read-back query failure was not reported"
! grep -q 'Tenant DB initialization complete' "$TEST_DIR/output" ||
    fail "initializer reported completion after read-back query failure"
assert_no_secret_output
assert_no_destructive_recovery
pass "company read-back query failure is fail-closed"

echo
echo "=== schema-only missing row blocks completion after migration ==="
if STUB_COMPANY_ROW_MODE=missing run_init --schema-only --backend-image example/api:dev; then
    fail "schema-only initialization accepted a missing company row"
fi
grep -qi 'company row or tenant_key is missing' "$TEST_DIR/output" ||
    fail "schema-only missing row was not reported"
! grep -q 'Tenant DB initialization complete' "$TEST_DIR/output" ||
    fail "schema-only initializer reported completion without a company row"
grep -q 'GOOSE' "$TEST_DIR/docker.log" ||
    fail "schema-only missing-row regression did not reach the migration step"
assert_no_secret_output
assert_no_destructive_recovery
pass "schema-only missing row stops before backend deployment"

echo
echo "=== read-back tenant key mismatch fails initialization ==="
if STUB_COMPANY_ROW_MODE=wrong-after-seed run_init --seed-only; then
    fail "read-back tenant-key mismatch was accepted"
fi
grep -qi 'tenant_key.*does not match' "$TEST_DIR/output" ||
    fail "tenant-key mismatch was not reported"
! grep -q 'Tenant DB initialization complete' "$TEST_DIR/output" ||
    fail "initializer reported completion with the wrong tenant key"
assert_no_secret_output
assert_no_destructive_recovery
pass "mismatched tenant identity is fail-closed"

echo
echo "=== pre-existing tenant-key mismatch is not overwritten ==="
if STUB_COMPANY_ROW_MODE=existing-mismatch run_init --seed-only; then
    fail "pre-existing tenant-key mismatch was accepted"
fi
grep -qi 'existing company tenant_key.*different tenant' "$TEST_DIR/output" ||
    fail "pre-existing tenant mismatch was not reported"
! grep -q 'COMPANY_SEED' "$TEST_DIR/mysql.log" ||
    fail "pre-existing mismatched company row was modified"
assert_no_destructive_recovery
pass "existing tenant identity is preserved"

echo
echo "=== database-name mismatch fails before database writes ==="
if STUB_BACKEND_DBNAME=tenant_other run_init --schema-only --backend-image example/api:dev; then
    fail "backend database-name mismatch was accepted"
fi
grep -qi 'tenant db target mismatch' "$TEST_DIR/output" ||
    fail "database-name mismatch was not reported"
[ ! -s "$TEST_DIR/mysql.log" ] ||
    fail "target mismatch attempted SQL before failing"
! grep -q 'GOOSE' "$TEST_DIR/docker.log" ||
    fail "target mismatch ran Goose before failing"
assert_no_secret_output
assert_no_destructive_recovery
pass "database-name mismatch fails before mutation"

echo
echo "=== backend host mismatch fails before database writes ==="
if STUB_BACKEND_HOST=other-db.example.test:3306 \
    run_init --schema-only --backend-image example/api:dev; then
    fail "backend host mismatch was accepted"
fi
grep -qi 'tenant db target mismatch' "$TEST_DIR/output" ||
    fail "backend host mismatch was not reported"
[ ! -s "$TEST_DIR/mysql.log" ] ||
    fail "host mismatch attempted SQL before failing"
! grep -q 'GOOSE' "$TEST_DIR/docker.log" ||
    fail "host mismatch ran Goose before failing"
assert_no_secret_output
assert_no_destructive_recovery
pass "backend host mismatch fails before mutation"

echo
echo "=== unverifiable backend host fails before database writes ==="
if STUB_BACKEND_HOST=invalid-host run_init --schema-only --backend-image example/api:dev; then
    fail "backend host without a port was accepted"
fi
grep -qi 'Backend HOST must be configured as host:port' "$TEST_DIR/output" ||
    fail "unverifiable backend host was not reported"
[ ! -s "$TEST_DIR/mysql.log" ] ||
    fail "unverifiable backend host attempted SQL before failing"
! grep -q 'GOOSE' "$TEST_DIR/docker.log" ||
    fail "unverifiable backend host ran Goose before failing"
pass "unverifiable backend target fails before mutation"

echo
echo "=== backend loopback is not confused with the host database ==="
if STUB_BACKEND_HOST=127.0.0.1:3306 run_init --schema-only --backend-image example/api:dev; then
    fail "backend container loopback was treated as the host MySQL endpoint"
fi
grep -qi 'initializer DB_HOST does not resolve to backend HOST' "$TEST_DIR/output" ||
    fail "loopback-versus-host-gateway mismatch was not reported"
[ ! -s "$TEST_DIR/mysql.log" ] ||
    fail "loopback mismatch attempted SQL before failing"
! grep -q 'GOOSE' "$TEST_DIR/docker.log" ||
    fail "loopback mismatch ran Goose before failing"
pass "container loopback cannot masquerade as the host database"

echo
echo "=== create-tenant gates backend image swap on initializer success ==="
init_line="$(grep -nF 'bash "$SCRIPT_DIR/init-tenant-db.sh" "$TENANT_NAME" \' scripts/create-tenant.sh | head -1 | cut -d: -f1)"
deploy_line="$(grep -nF 'dokku_git_from_image "$BACKEND_APP" "$BUILD_RESOLVED_REF"' scripts/create-tenant.sh | head -1 | cut -d: -f1)"
[ -n "$init_line" ] && [ -n "$deploy_line" ] && [ "$init_line" -lt "$deploy_line" ] ||
    fail "backend image swap is not ordered after the schema initializer"
grep -q '^set -euo pipefail$' scripts/create-tenant.sh ||
    fail "create-tenant does not propagate an initializer failure"
sed -n "${init_line},$((deploy_line - 1))p" scripts/create-tenant.sh |
    grep -Fq -- '--schema-only' ||
    fail "backend deployment initializer does not use schema-only verification"
pass "backend deployment is gated by initializer status"

echo
echo "ALL COMPANY SEED VERIFICATION TESTS PASSED"
