#!/usr/bin/env bash
# =============================================================================
# lib.sh — Shared helpers
# =============================================================================
# Uses host mysql/mysqldump if available, otherwise falls back to Docker.
# Dokku always runs as a Docker container.
#
# Source this file in scripts:
#   source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# =============================================================================

: "${DEPLOY_STATE_DB:=deployment_state}"

# Split a tab-delimited value without letting Bash's IFS whitespace rules
# discard empty fields.
split_tab_fields() {
    local input="${1-}" field
    TAB_FIELDS=()
    while [[ "$input" == *$'\t'* ]]; do
        field="${input%%$'\t'*}"
        TAB_FIELDS+=("$field")
        input="${input#*$'\t'}"
    done
    TAB_FIELDS+=("$input")
}

# Structured deployment logging is opt-in so tests and helper-only callers can
# source lib.sh without installing a process-wide ERR trap.
deployment_init_logging() {
    local current_script inherited_tenant
    if [ -n "${DEPLOY_SCRIPT_NAME_OVERRIDE:-}" ]; then
        current_script="$DEPLOY_SCRIPT_NAME_OVERRIDE"
    elif [ "${DEPLOY_LOGGING_INITIALIZED:-0}" != "1" ] && [ -n "${DEPLOY_SCRIPT_NAME:-}" ]; then
        current_script="$DEPLOY_SCRIPT_NAME"
    else
        current_script="${0##*/}"
    fi
    if [ "${DEPLOY_LOGGING_INITIALIZED:-0}" = "1" ] &&
        [ "${DEPLOY_ACTIVE_SCRIPT:-}" = "$current_script" ]; then
        return 0
    fi

    DEPLOY_SCRIPT_NAME="$current_script"
    DEPLOY_ACTIVE_SCRIPT="$current_script"
    DEPLOY_OPERATION_ID="${DEPLOY_OPERATION_ID:-op-$(date -u +%Y%m%dT%H%M%SZ)-$$}"
    inherited_tenant="${DEPLOY_TENANT:-}"
    DEPLOY_TENANT=""
    if [ -n "$inherited_tenant" ]; then
        deployment_set_tenant "$inherited_tenant"
    fi
    DEPLOY_LOGGING_INITIALIZED=1
    export DEPLOY_SCRIPT_NAME DEPLOY_ACTIVE_SCRIPT DEPLOY_OPERATION_ID DEPLOY_TENANT DEPLOY_LOGGING_INITIALIZED

    # ERR is inherited by functions and subshells so failures remain
    # correlated to the same operation. The trap deliberately excludes the
    # failed command text because commands can contain credentials.
    set -E
    trap deployment_error_trap ERR
    deployment_log INFO "operation started"
}

deployment_set_tenant() {
    local tenant="${1:-}"
    if declare -F sanitize_tenant_name >/dev/null 2>&1; then
        tenant="$(sanitize_tenant_name "$tenant")"
    else
        tenant="$(printf '%s' "$tenant" | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9-' '-')"
        tenant="${tenant#-}"
        tenant="${tenant%-}"
    fi
    DEPLOY_TENANT="$tenant"
    export DEPLOY_TENANT
}

deployment_log() {
    local severity="${1:-INFO}"
    shift || true
    local timestamp script operation tenant message line
    timestamp="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    script="${DEPLOY_SCRIPT_NAME:-${0##*/}}"
    operation="${DEPLOY_OPERATION_ID:-untracked}"
    tenant="${DEPLOY_TENANT:-none}"
    [ -n "$tenant" ] || tenant="none"
    message="$*"
    message="${message//$'\r'/ }"
    message="${message//$'\n'/ }"
    message="${message//$'\t'/ }"
    if [ "${#message}" -gt 4096 ]; then
        message="${message:0:4096}...[truncated]"
    fi
    line="timestamp=${timestamp} severity=${severity^^} script=$(printf '%q' "$script") operation_id=$(printf '%q' "$operation") tenant=$(printf '%q' "$tenant") message=$(printf '%q' "$message")"

    if [ "${DEPLOY_LOG_STDERR:-1}" != "0" ]; then
        printf '%s\n' "$line" >&2
    fi
    if [ -n "${DEPLOY_LOG_FILE:-}" ] &&
        [ "${DEPLOY_LOG_FILE_DISABLED:-0}" != "1" ]; then
        deployment_log_file_append "$line"
    fi
}

deployment_log_max_bytes() {
    local max="${DEPLOY_LOG_MAX_BYTES:-10485760}"
    if ! [[ "$max" =~ ^[0-9]+$ ]] || [ "$max" -lt 1024 ]; then
        max=10485760
    fi
    [ "$max" -gt 104857600 ] && max=104857600
    printf '%s' "$max"
}

deployment_log_file_failure() {
    [ "${DEPLOY_LOG_FILE_DISABLED:-0}" = "1" ] && return 0
    DEPLOY_LOG_FILE_DISABLED=1
    export DEPLOY_LOG_FILE_DISABLED
    DEPLOY_LOG_STDERR=1 deployment_log WARN \
        "deployment log file sink disabled after bounded write failure"
}

deployment_log_file_append() {
    local line="$1" file="${DEPLOY_LOG_FILE:-}" rotated size max
    [ -n "$file" ] || return 0
    max="$(deployment_log_max_bytes)"
    rotated="${file}.1"

    if [ -e "$file" ]; then
        [ -f "$file" ] || {
            deployment_log_file_failure
            return 0
        }
        size="$(wc -c < "$file" 2>/dev/null | tr -d '[:space:]')" || {
            deployment_log_file_failure
            return 0
        }
        if ! [[ "$size" =~ ^[0-9]+$ ]]; then
            deployment_log_file_failure
            return 0
        fi
        if [ "$size" -ge "$max" ]; then
            if [ -e "$rotated" ] && ! rm -f "$rotated"; then
                deployment_log_file_failure
                return 0
            fi
            if ! mv "$file" "$rotated"; then
                deployment_log_file_failure
                return 0
            fi
        fi
    fi

    if ! printf '%s\n' "$line" >> "$file"; then
        deployment_log_file_failure
    fi
}

deployment_run_boundary() {
    local operation="${1:-operation}"
    shift || true
    local errexit_was_set=0 exit_code
    case "$-" in
        *e*) errexit_was_set=1 ;;
    esac

    set +e
    "$@"
    exit_code=$?
    if [ "$errexit_was_set" -eq 1 ]; then
        set -e
    fi

    if [ "$exit_code" -eq 0 ]; then
        deployment_log INFO \
            "operation_boundary operation=${operation} status=success exit_code=0"
    else
        deployment_log ERROR \
            "operation_boundary operation=${operation} status=failed exit_code=${exit_code}"
    fi
    return "$exit_code"
}

deployment_error_trap() {
    local exit_code=$?
    local line_number="${BASH_LINENO[0]:-0}"
    deployment_log ERROR "operation failed exit_code=${exit_code} line=${line_number}" || true
    if declare -F deployment_failure_report >/dev/null 2>&1; then
        deployment_failure_report "$exit_code" "$line_number" || true
    fi
    return "$exit_code"
}

# Validate an application environment override before it reaches Dokku.
#
# Tenant scripts intentionally allow arbitrary application keys, but deployment
# settings, database-admin credentials, migration controls, Docker settings,
# and telemetry credentials must remain owned by this control plane. Keep this
# as a reserved-key policy instead of an application allow-list so new tenant
# application settings do not require a deployment-script change.
validate_tenant_env_override() {
    local assignment="${1:-}" key reason=""

    if [[ "$assignment" != *=* ]]; then
        printf '%s\n' "Rejected --env override: expected KEY=VALUE." >&2
        return 1
    fi

    key="${assignment%%=*}"
    if [[ ! "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
        printf 'Rejected --env key %q: key must match [A-Za-z_][A-Za-z0-9_]*.\n' \
            "$key" >&2
        return 1
    fi

    case "$key" in
        # Control-plane, tenant identity, routing, and deployment provenance.
        APP_*|AUTO_BACKUP_BEFORE_REDEPLOY|AUTO_REDEPLOY_DISABLED|\
        BACKEND_IMAGE|BASE_DOMAIN|BASEURL|BACKUP_DIR|DASHBOARD_*|\
        DEPLOY_*|DEPLOY_ENV|DEV_TAG|DEV_TENANT|DOCKERHUB_*|\
        IMAGE_PULL_POLICY|LOG_DIR|MSG_HOST|MSG_PORT|NATS_PASSWORD|NATS_PORT|NATS_PRIVATE_NETWORK_FIREWALL_CONFIRMED|\
        NATS_PRIVATE_NETWORK_ONLY|NATS_SHARED_CREDENTIALS_*|NATS_URL|NATS_USER|NGINX_*|\
        PORT|PUBLIC_PROTOCOL|PULL_TAG|SERVER_PORT|STORAGE_ROOT|\
        TENANT_APP_NETWORK|TENANT_DB_PREFIX|TENANT_ID|\
        TENANT_IMAGE_PULL_POLICY|TENANT_NAME_PREFIX|TENANT_NETWORK|\
        TENANT_PROVENANCE_*|TENANT_STATE_DIR|TENANT_VERIFY_*|\
        WEBHOOK_SECRET|ZATCA_TENANT_DB_PREFIX)
            reason="control-plane key" ;;

        # Deployment/admin database credentials and connection controls.
        DATABASE_URL|DB_HOST|DB_PORT|DB_NAME|DB_USER|DB_PASSWORD|\
        DBUSER|PASSWORD|DBNAME|HOST|DB_ADMIN_*|MYSQL_*|MYSQL_PWD)
            reason="database-admin or deployment-managed database key" ;;

        # Migrations, tenant identity, and daemon transport are owned by deployment.
        MIGRATE_CMD|MIGRATION_*)
            reason="migration-control key" ;;
        TENANT_KEY|TENANT_KEY_*|NATS_MODE|NATS_PASSWORD|NATS_PORT|NATS_PRIVATE_NETWORK_FIREWALL_CONFIRMED|\
        NATS_PRIVATE_NETWORK_ONLY|NATS_SHARED_CREDENTIALS_*|NATS_URL|NATS_USER|ZATCA_NATS_*|MSG_HOST|MSG_PORT)
            reason="tenant identity or daemon transport key" ;;

        # Prevent a tenant override from changing Docker/Dokku execution.
        DOCKER_*|DOKKU_*)
            reason="Docker or Dokku control key" ;;

        # Telemetry wiring and authentication are provisioned by the operator.
        METRICS_TOKEN|OPENOBSERVE_*|OTEL_*)
            reason="telemetry or telemetry-secret key" ;;
    esac

    if [ -n "$reason" ]; then
        printf 'Rejected --env key %q: %s is reserved.\n' "$key" "$reason" >&2
        return 1
    fi
}

validate_tenant_env_overrides() {
    local assignment
    for assignment in "$@"; do
        validate_tenant_env_override "$assignment" || return 1
    done
}

validate_database_identifier() {
    local name="${1:-}"
    if [[ "$name" =~ ^[A-Za-z0-9_]{1,64}$ ]]; then
        return 0
    fi
    printf 'Invalid database identifier %q; expected 1-64 letters, digits, or underscores.\n' \
        "$name" >&2
    return 1
}

validate_nats_url() {
    local url="${1:-}" authority host port
    case "$url" in
        nats://*|tls://*) ;;
        *)
            printf 'Invalid NATS URL %q; expected nats:// or tls:// with a host.\n' "$url" >&2
            return 1
            ;;
    esac
    [[ "$url" != *[[:space:]]* && "$url" != *,* ]] || {
        printf 'Invalid NATS URL %q; credentials, lists, and whitespace are not accepted.\n' "$url" >&2
        return 1
    }
    authority="${url#*://}"
    authority="${authority%%/*}"
    [[ -n "$authority" && "$authority" != *@* ]] || {
        printf 'Invalid NATS URL %q; a host without embedded credentials is required.\n' "$url" >&2
        return 1
    }
    host="$authority"
    port=""
    if [[ "$authority" == *:* ]]; then
        host="${authority%:*}"
        port="${authority##*:}"
        [[ "$port" =~ ^[0-9]+$ ]] && [ "$port" -ge 1 ] && [ "$port" -le 65535 ] || {
            printf 'Invalid NATS URL %q; port must be 1-65535.\n' "$url" >&2
            return 1
        }
    fi
    [[ -n "$host" ]] || {
        printf 'Invalid NATS URL %q; host is required.\n' "$url" >&2
        return 1
    }
}

nats_url_port() {
    local url="${1:-}" authority
    authority="${url#*://}"
    authority="${authority%%/*}"
    if [[ "$authority" == *:* ]]; then
        printf '%s\n' "${authority##*:}"
    else
        printf '%s\n' "4222"
    fi
}

prepare_backend_nats_url() {
    local default_port="${NATS_PORT:-4222}"
    case "${ZATCA_DAEMON_ENABLED:-0}" in
        1|true|yes) default_port="${ZATCA_NATS_PORT:-4222}" ;;
    esac
    local url="${NATS_URL:-nats://host.docker.internal:${default_port}}"
    BACKEND_NATS_URL=""
    validate_nats_url "$url" || return 1

    case "${ZATCA_DAEMON_ENABLED:-0}" in
        1|true|yes)
            local published_port="${ZATCA_NATS_PORT:-4222}"
            local url_port url_port_number published_port_number
            if ! [[ "$published_port" =~ ^[0-9]+$ ]]; then
                printf '%s\n' "ZATCA_NATS_PORT must be an integer from 1 to 65535." >&2
                return 1
            fi
            published_port_number=$((10#$published_port))
            if [ "$published_port_number" -lt 1 ] || [ "$published_port_number" -gt 65535 ]; then
                printf '%s\n' "ZATCA_NATS_PORT must be an integer from 1 to 65535." >&2
                return 1
            fi
            url_port="$(nats_url_port "$url")"
            url_port_number=$((10#$url_port))
            if [ "$url_port_number" -ne "$published_port_number" ]; then
                printf 'NATS_URL port %s must match ZATCA_NATS_PORT %s when the daemon is enabled.\n' \
                    "$url_port_number" "$published_port_number" >&2
                return 1
            fi
            ;;
    esac

    BACKEND_NATS_URL="$url"
}

validate_zatca_daemon_security_gates() {
    case "${NATS_PRIVATE_NETWORK_FIREWALL_CONFIRMED:-false}" in
        1|true|yes) ;;
        *)
            printf '%s\n' \
                "Set NATS_PRIVATE_NETWORK_FIREWALL_CONFIRMED=true only after verifying the host firewall restricts the NATS port to authorized private clients." >&2
            return 1
            ;;
    esac
    case "${NATS_SHARED_CREDENTIALS_ACKNOWLEDGED:-false}" in
        1|true|yes) ;;
        *)
            printf '%s\n' \
                "NATS_SHARED_CREDENTIALS_ACKNOWLEDGED=true is required because backend tenants share one NATS credential boundary." >&2
            return 1
            ;;
    esac
    if [ -z "${NATS_SHARED_CREDENTIALS_APPROVAL_ID:-}" ]; then
        printf '%s\n' "NATS_SHARED_CREDENTIALS_APPROVAL_ID is required." >&2
        return 1
    fi

    local expires="${NATS_SHARED_CREDENTIALS_EXPIRES:-}"
    local normalized today
    if ! [[ "$expires" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]]; then
        printf '%s\n' "NATS_SHARED_CREDENTIALS_EXPIRES must use YYYY-MM-DD." >&2
        return 1
    fi
    if ! normalized="$(date -u -d "$expires" +%F 2>/dev/null)" || [ "$normalized" != "$expires" ]; then
        printf '%s\n' "NATS_SHARED_CREDENTIALS_EXPIRES must be a valid calendar date." >&2
        return 1
    fi
    today="$(date -u +%F)" || return 1
    if [[ "$expires" < "$today" || "$expires" == "$today" ]]; then
        printf '%s\n' "NATS shared-credential approval is expired; set a future expiry date." >&2
        return 1
    fi
}

prepare_backend_nats_credentials() {
    local nats_user="${NATS_USER:-}"
    local nats_password="${NATS_PASSWORD:-}"
    BACKEND_NATS_CREDENTIALS=()

    if { [ -n "$nats_user" ] && [ -z "$nats_password" ]; } ||
        { [ -z "$nats_user" ] && [ -n "$nats_password" ]; }; then
        printf '%s\n' "NATS_USER and NATS_PASSWORD must be configured together." >&2
        return 1
    fi

    case "${ZATCA_DAEMON_ENABLED:-0}" in
        1|true|yes)
            if [ -z "$nats_user" ]; then
                printf '%s\n' \
                    "NATS_USER and NATS_PASSWORD are required when ZATCA_DAEMON_ENABLED is enabled." >&2
                return 1
            fi
            validate_zatca_daemon_security_gates || return 1
            ;;
    esac

    BACKEND_NATS_CREDENTIALS=(
        "NATS_USER=${nats_user}"
        "NATS_PASSWORD=${nats_password}"
    )
}

ensure_dokku_host_gateway() {
    local app="${1:-}"
    local option="--add-host=host.docker.internal:host-gateway"
    local phase options
    DOKKU_HOST_GATEWAY_ADDED=false
    if [ -z "$app" ]; then
        printf '%s\n' "A Dokku app name is required to ensure the host-gateway route." >&2
        return 1
    fi

    for phase in deploy run; do
        if ! options="$(dokku docker-options:list "$app" --phase "$phase" 2>/dev/null)"; then
            printf 'Unable to inspect Dokku %s docker options for %s.\n' "$phase" "$app" >&2
            return 1
        fi
        if grep -Fq -- "$option" <<< "$options"; then
            continue
        fi
        if ! dokku docker-options:add "$app" "$phase" "$option" >/dev/null 2>&1; then
            printf 'Unable to add the host-gateway route to Dokku %s options for %s.\n' \
                "$phase" "$app" >&2
            return 1
        fi
        DOKKU_HOST_GATEWAY_ADDED=true
        if ! options="$(dokku docker-options:list "$app" --phase "$phase" 2>/dev/null)"; then
            printf 'Unable to verify Dokku %s docker options for %s after adding the host-gateway route.\n' \
                "$phase" "$app" >&2
            return 1
        fi
        if ! grep -Fq -- "$option" <<< "$options"; then
            printf 'The host-gateway route was not retained in Dokku %s options for %s.\n' \
                "$phase" "$app" >&2
            return 1
        fi
    done
    return 0
}

# Detect whether this shell should use a local mysql client or a mysql helper
# container. MYSQL_CLIENT_MODE=docker is used by the dashboard runner so MySQL
# grants scoped to Docker bridge clients keep working even if the runner image
# happens to include a mysql binary.
case "${MYSQL_CLIENT_MODE:-auto}" in
    host|docker) _MYSQL_VIA="$MYSQL_CLIENT_MODE" ;;
    auto|"")
        if command -v mysql &>/dev/null; then
            _MYSQL_VIA="host"
        else
            _MYSQL_VIA="docker"
        fi
        ;;
    *)
        echo "[!] Unknown MYSQL_CLIENT_MODE='${MYSQL_CLIENT_MODE}'; using auto detection." >&2
        if command -v mysql &>/dev/null; then
            _MYSQL_VIA="host"
        else
            _MYSQL_VIA="docker"
        fi
        ;;
esac

# Resolve the MySQL host for the *current* execution context.
# `host.docker.internal` is a Docker-only DNS name and does NOT resolve on
# the host itself, so when we shell out to the host's mysql client we must
# translate it to a loopback address. Inside a container the original name
# is preserved (with `--add-host=host.docker.internal:host-gateway`).
_resolve_mysql_host() {
    local h="${1:-${MYSQL_HOST:-127.0.0.1}}"
    case "$h" in
        localhost|127.0.0.1|::1)
            if [ "$_MYSQL_VIA" = "docker" ]; then
                echo "host.docker.internal"
            else
                echo "127.0.0.1"
            fi
            ;;
        host.docker.internal)
            if [ "$_MYSQL_VIA" = "host" ]; then
                echo "127.0.0.1"
            else
                echo "host.docker.internal"
            fi
            ;;
        *) echo "$h" ;;
    esac
}

# Hostname to inject into app containers. A container's localhost is the app
# container itself, so local host aliases must become Docker's host gateway.
mysql_host_for_container() {
    local h="${1:-${MYSQL_HOST:-host.docker.internal}}"
    case "$h" in
        localhost|127.0.0.1|::1) echo "host.docker.internal" ;;
        *) echo "$h" ;;
    esac
}

# Discover the actual host port the Dokku container publishes 80/tcp on.
# Falls back to $DOKKU_PORT (or 8080) if docker inspection fails. Config
# drift (config.env says 8080 but dokku was started with -p 8085:80) was
# a real 404-source for the tenant-seed step.
dokku_host_port() {
    local port container
    container="${DOKKU_CONTAINER:-dokku}"
    port="$(docker port "$container" 80/tcp 2>/dev/null | awk -F':' 'NR==1 {print $NF; exit}')"
    if [ -n "$port" ]; then
        echo "$port"
    else
        echo "${DOKKU_PORT:-8080}"
    fi
}


sanitize_tenant_name() {
    printf '%s\n' "$1" | tr '[:upper:]' '[:lower:]' | sed 's/[^a-z0-9-]/-/g' | sed 's/^-*//;s/-*$//'
}

tenant_name_prefix() {
    local prefix
    prefix="$(sanitize_tenant_name "${TENANT_NAME_PREFIX_OVERRIDE:-${TENANT_NAME_PREFIX:-}}")"
    [ -z "$prefix" ] && return 0
    case "$prefix" in
        *-) printf '%s' "$prefix" ;;
        *)  printf '%s-' "$prefix" ;;
    esac
}

tenant_full_name() {
    local tenant prefix
    tenant="$(sanitize_tenant_name "$1")"
    prefix="$(tenant_name_prefix)"
    if [ -n "$prefix" ] && [[ "$tenant" != "$prefix"* ]]; then
        tenant="${prefix}${tenant}"
    fi
    if [ -z "$tenant" ] || [ ${#tenant} -gt 63 ]; then
        echo "Invalid tenant name after applying TENANT_NAME_PREFIX: $tenant" >&2
        return 1
    fi
    printf '%s' "$tenant"
}

tenant_in_scope() {
    local tenant prefix
    tenant="$(sanitize_tenant_name "$1")"
    prefix="$(tenant_name_prefix)"
    [ -z "$prefix" ] || [[ "$tenant" == "$prefix"* ]]
}

# Canonical MySQL database name for a tenant:
#   tenant_<full_name with '-' replaced by '_'>
# Examples:
#   TENANT_NAME_PREFIX=dev-  + acme -> tenant_dev_acme
#   TENANT_NAME_PREFIX=prod- + acme -> tenant_prod_acme
#   (unset)                  + acme -> tenant_acme
tenant_db_name() {
    local full db
    full="$(tenant_full_name "${1:-}")" || return 1
    db="tenant_${full//-/_}"
    validate_database_identifier "$db" || return 1
    printf '%s' "$db"
}

validate_tenant_db_prefix() {
    local prefix="${1:-}"
    [ -z "$prefix" ] && return 0
    if [[ "$prefix" =~ ^[A-Za-z0-9_]{1,63}$ ]]; then
        return 0
    fi
    printf 'Invalid TENANT_DB_PREFIX %q; expected 1-63 ASCII letters, digits, or underscores.\n' \
        "$prefix" >&2
    return 1
}

# Derive the canonical MySQL database prefix for a deployment TENANT_NAME_PREFIX
# (e.g. "dev" or "dev-" -> "tenant_dev_", "prod-" -> "tenant_prod_", "qa-2-" -> "tenant_qa_2_").
# Fails closed on malformed non-empty prefixes (such as "---" or "dev--1").
tenant_db_prefix() {
    local raw trimmed body prefix
    if [ "$#" -gt 0 ]; then
        raw="$1"
    else
        raw="${TENANT_NAME_PREFIX_OVERRIDE:-${TENANT_NAME_PREFIX:-}}"
    fi
    trimmed="$(printf '%s' "$raw" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//' | tr '[:upper:]' '[:lower:]')"
    [ -z "$trimmed" ] && return 0

    body="${trimmed%-}"
    if [ -z "$body" ] || ! [[ "$body" =~ ^[a-z0-9]+(-[a-z0-9]+)*$ ]]; then
        printf 'Invalid TENANT_NAME_PREFIX %q; expected lowercase letters, digits, and single hyphens (e.g. dev-, prod-).\n' \
            "$raw" >&2
        return 1
    fi

    prefix="tenant_${body//-/_}_"
    if [ "${#prefix}" -gt 63 ]; then
        printf 'Derived TENANT_DB_PREFIX %q exceeds 63 characters.\n' "$prefix" >&2
        return 1
    fi
    printf '%s' "$prefix"
}

# Resolve the ZATCA daemon's active tenant DB prefix from explicit
# TENANT_DB_PREFIX and/or TENANT_NAME_PREFIX. Fails closed on invalid syntax or
# when both are configured with conflicting prefixes.
resolve_zatca_tenant_db_prefix() {
    local explicit_raw name_raw explicit derived
    if [ "$#" -gt 0 ]; then
        explicit_raw="${1:-}"
        name_raw="${2:-}"
    else
        explicit_raw="${TENANT_DB_PREFIX:-}"
        name_raw="${TENANT_NAME_PREFIX:-}"
    fi
    explicit="$(printf '%s' "$explicit_raw" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
    validate_tenant_db_prefix "$explicit" || return 1
    derived="$(tenant_db_prefix "$name_raw")" || return 1

    if [ -n "$explicit" ] && [ -n "$derived" ] && [ "$explicit" != "$derived" ]; then
        printf 'Conflicting tenant prefix configuration: TENANT_DB_PREFIX=%q does not match TENANT_NAME_PREFIX=%q (derived %q).\n' \
            "$explicit" "$name_raw" "$derived" >&2
        return 1
    fi
    if [ -n "$explicit" ]; then
        printf '%s' "$explicit"
    else
        printf '%s' "$derived"
    fi
}

# tenant_auto_redeploy_enabled <tenant>
#   Returns success unless the dashboard state file or the compatibility
#   AUTO_REDEPLOY_DISABLED list explicitly disables automatic deployment.
tenant_auto_redeploy_enabled() {
    local tenant="$1" raw item norm state_file
    state_file="${TENANT_STATE_DIR:-/opt/tenant-state}/${tenant}.json"
    if [ -f "$state_file" ] &&
        grep -Eq '"auto_redeploy"[[:space:]]*:[[:space:]]*false([[:space:]]*[,}])?' "$state_file"; then
        return 1
    fi

    raw="${AUTO_REDEPLOY_DISABLED:-}"
    [ -z "$raw" ] && return 0
    for item in ${raw//,/ }; do
        norm="$(tenant_full_name "$item" 2>/dev/null || echo "$item")"
        if [ "$norm" = "$tenant" ] || [ "$item" = "$tenant" ]; then
            return 1
        fi
    done
    return 0
}

tenant_from_app_name() {
    local app="$1"
    case "$app" in
        *-backend)  printf '%s' "${app%-backend}" ;;
        *-frontend) printf '%s' "${app%-frontend}" ;;
        *)          printf '%s' "$app" ;;
    esac
}

# Resolve and validate the single scheme used by generated public URLs.
# Dashboard production runners set DASHBOARD_ENV=prod; direct installs can
# opt into the same behavior with ENABLE_SSL=true or PUBLIC_PROTOCOL=https.
public_protocol() {
    local protocol="${PUBLIC_PROTOCOL:-}" env="${DASHBOARD_ENV:-}" ssl="${ENABLE_SSL:-false}"
    env="${env,,}"
    ssl="${ssl,,}"
    if [ -z "$protocol" ]; then
        case "$env" in
            prod|production) protocol="https" ;;
            *) [ "$ssl" = "true" ] && protocol="https" || protocol="http" ;;
        esac
    fi
    protocol="$(printf '%s' "$protocol" | tr '[:upper:]' '[:lower:]')"
    case "$protocol" in
        http|https) ;;
        *)
            echo "Invalid PUBLIC_PROTOCOL='$protocol'; expected http or https." >&2
            return 1
            ;;
    esac
    case "$env" in
        prod|production)
            if [ "$protocol" != "https" ]; then
                echo "Production public URLs must use HTTPS." >&2
                return 1
            fi
            ;;
    esac
    printf '%s' "$protocol"
}

is_local_public_host() {
    local host="${1,,}"
    case "$host" in
        ::1|[::1]|::|[::]) return 0 ;;
    esac
    host="${host%%:*}"
    case "$host" in
        localhost|*.localhost|localtest.me|*.localtest.me|127.*|0.0.0.0)
            return 0
            ;;
        *) return 1 ;;
    esac
}

# Build one validated public URL from a hostname. The input deliberately
# excludes a scheme so callers cannot accidentally mix HTTP and HTTPS links.
public_url() {
    local host="$1"
    local protocol env
    protocol="$(public_protocol)" || return 1
    env="${DASHBOARD_ENV:-}"
    env="${env,,}"
    if [ -z "$host" ] || [[ "$host" == *"://"* || "$host" == */* || "$host" == *[[:space:]]* ]]; then
        echo "Invalid public host '$host'." >&2
        return 1
    fi
    if [[ "$env" = "prod" || "$env" = "production" ]] &&
        is_local_public_host "$host"; then
        echo "Production public URLs must not target localhost, localtest.me, or a loopback address." >&2
        return 1
    fi
    printf '%s://%s' "$protocol" "$host"
}

public_tenant_url() {
    local tenant base_domain env
    base_domain="${BASE_DOMAIN:?BASE_DOMAIN not set}"
    env="${DASHBOARD_ENV:-}"
    env="${env,,}"
    if [[ "$env" = "prod" || "$env" = "production" ]] &&
        is_local_public_host "$base_domain"; then
        echo "Production public URLs must not use a localhost, localtest.me, or loopback BASE_DOMAIN." >&2
        return 1
    fi
    tenant="$(tenant_full_name "$1")" || return 1
    public_url "${tenant}.${base_domain}"
}

# OpenObserve application telemetry is deliberately opt-in. Tenant apps join
# only the ingest network; the collector, gateway, Docker API, and storage stay
# on the separate core network defined by dashboard/docker-compose.openobserve.yml.
OPENOBSERVE_DEFAULT_NETWORK_NAME="ifritah-observability-openobserve-ingest"
OPENOBSERVE_CORE_NETWORK_NAME="ifritah-observability-openobserve-core"
OPENOBSERVE_OTLP_ENDPOINT="http://alloy-openobserve:4318/v1/traces"
readonly OPENOBSERVE_DEFAULT_NETWORK_NAME OPENOBSERVE_CORE_NETWORK_NAME OPENOBSERVE_OTLP_ENDPOINT

openobserve_warn() {
    if declare -F deployment_log >/dev/null 2>&1; then
        deployment_log WARN "$*"
    fi
    printf '[!] OpenObserve telemetry: %s\n' "$*" >&2
}

openobserve_info() {
    if declare -F deployment_log >/dev/null 2>&1; then
        deployment_log INFO "$*"
    fi
    printf '[i] OpenObserve telemetry: %s\n' "$*"
}

openobserve_telemetry_mode() {
    local value="${OPENOBSERVE_TENANT_TELEMETRY_ENABLED:-false}"
    value="${value,,}"
    case "$value" in
        true|1|yes|on)  printf 'enabled' ;;
        false|0|no|off|'') printf 'disabled' ;;
        *)
            openobserve_warn \
                "OPENOBSERVE_TENANT_TELEMETRY_ENABLED must be true or false; ignoring invalid value."
            printf 'invalid'
            ;;
    esac
}

openobserve_validate_network_name() {
    local network="${1:-}"
    if [[ ! "$network" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]{0,62}$ ]] ||
        [ "$network" != "$OPENOBSERVE_DEFAULT_NETWORK_NAME" ]; then
        openobserve_warn \
            "refusing unapproved Docker network '$network'; expected '$OPENOBSERVE_DEFAULT_NETWORK_NAME'."
        return 1
    fi
}

openobserve_network_name() {
    local network="${OPENOBSERVE_NETWORK_NAME:-$OPENOBSERVE_DEFAULT_NETWORK_NAME}"
    openobserve_validate_network_name "$network" || return 1
    printf '%s' "$network"
}

openobserve_ensure_network() {
    local network="${1:-}" internal
    openobserve_validate_network_name "$network" || return 1

    if ! command -v docker >/dev/null 2>&1; then
        openobserve_warn "docker is unavailable; leaving tenant deployment unchanged."
        return 1
    fi

    if docker network inspect "$network" >/dev/null 2>&1; then
        internal="$(docker network inspect "$network" --format '{{.Internal}}' 2>/dev/null || true)"
        if [ "$internal" != "true" ]; then
            openobserve_warn \
                "Docker network '$network' exists but is not internal; refusing telemetry wiring."
            return 1
        fi
        return 0
    fi

    openobserve_info "creating private internal Docker network '$network'."
    if ! docker network create \
        --driver bridge \
        --internal \
        --label com.docker.compose.network=openobserve-ingest \
        "$network" >/dev/null 2>&1; then
        openobserve_warn \
            "could not create internal Docker network '$network'; tenant deployment will continue without telemetry wiring."
        return 1
    fi

    internal="$(docker network inspect "$network" --format '{{.Internal}}' 2>/dev/null || true)"
    if [ "$internal" != "true" ]; then
        openobserve_warn \
            "new Docker network '$network' did not report internal=true; refusing telemetry wiring."
        return 1
    fi
    return 0
}

openobserve_collector_running() {
    [ -n "$(docker ps -q --filter name=alloy-openobserve 2>/dev/null || true)" ]
}

openobserve_bound_int() {
    local value="${1:-}" fallback="$2" minimum="$3" maximum="$4"
    if ! [[ "$value" =~ ^[0-9]+$ ]] ||
        [ "$value" -lt "$minimum" ] ||
        [ "$value" -gt "$maximum" ]; then
        printf '%s' "$fallback"
    else
        printf '%s' "$value"
    fi
}

openobserve_sampler_arg() {
    local value="${OPENOBSERVE_OTEL_TRACES_SAMPLER_ARG:-0.10}"
    if [[ "$value" =~ ^(0(\.[0-9]+)?|1(\.0+)?)$ ]]; then
        printf '%s' "$value"
    else
        printf '0.10'
    fi
}

openobserve_otlp_headers() {
    local token="${OPENOBSERVE_TENANT_OTLP_TOKEN:-}" encoded
    if [[ ! "$token" =~ ^[A-Za-z0-9._~+/=-]{16,256}$ ]]; then
        openobserve_warn \
            "OPENOBSERVE_TENANT_OTLP_TOKEN must be a bounded printable token; refusing unauthenticated OTLP wiring."
        return 1
    fi
    if ! command -v base64 >/dev/null 2>&1; then
        openobserve_warn "base64 is unavailable; refusing unauthenticated OTLP wiring."
        return 1
    fi
    encoded="$(printf 'ifritah-tenant:%s' "$token" | base64 | tr -d '\n')" || return 1
    [ -n "$encoded" ] || return 1
    printf 'Authorization=Basic %s' "$encoded"
}

openobserve_environment_name() {
    local value="${DEPLOY_ENV:-${DASHBOARD_ENV:-production}}"
    value="${value,,}"
    case "$value" in
        prod|production) printf 'production' ;;
        dev|development) printf 'development' ;;
        qa|test|staging|sandbox) printf '%s' "$value" ;;
        *) printf 'production' ;;
    esac
}

openobserve_running_app_containers() {
    local app="$1" ids
    ids="$(docker ps -q --filter "label=com.dokku.app-name=${app}" 2>/dev/null || true)"
    if [ -z "$ids" ]; then
        ids="$(docker ps -q --filter "name=${app}" 2>/dev/null || true)"
    fi
    printf '%s\n' "$ids"
}

openobserve_network_contains_container() {
    local network="$1" container_id="$2"
    docker network inspect "$network" \
        --format '{{range $id, $container := .Containers}}{{println $id}}{{end}}' \
        2>/dev/null | grep -Fxq "$container_id"
}

openobserve_connect_running_app() {
    local app="$1" network="$2" container_id
    while IFS= read -r container_id; do
        [ -n "$container_id" ] || continue
        if openobserve_network_contains_container "$network" "$container_id"; then
            continue
        fi
        if ! docker network connect "$network" "$container_id" >/dev/null 2>&1; then
            openobserve_warn \
                "could not connect running $app container to '$network'; future deploys remain protected by the persistent hook."
        fi
    done < <(openobserve_running_app_containers "$app")
}

# Load all Dokku config key/value pairs for an app in a single `dokku config:show`
# call into the caller-provided associative array without eval. Returns 0 when the
# batched output was recognized (including an app with zero config vars), or 1 when
# `config:show` failed or returned empty/unrecognized output so callers can fall
# back to per-key `dokku config:get`.
dokku_load_app_config() {
    local __dokku_cfg_app="$1"
    local -n __dokku_cfg_out="$2"
    local __dokku_cfg_raw __dokku_cfg_line __dokku_cfg_recognized=0
    local __dokku_cfg_key __dokku_cfg_val

    __dokku_cfg_out=()
    [ -n "$__dokku_cfg_app" ] || return 1

    if ! __dokku_cfg_raw="$(dokku config:show "$__dokku_cfg_app" 2>/dev/null)"; then
        return 1
    fi
    [ -n "$__dokku_cfg_raw" ] || return 1

    while IFS= read -r __dokku_cfg_line; do
        __dokku_cfg_line="${__dokku_cfg_line%$'\r'}"
        case "$__dokku_cfg_line" in
            "=====>"*" env vars"*)
                __dokku_cfg_recognized=1
                continue
                ;;
        esac
        if [[ "$__dokku_cfg_line" =~ ^([A-Za-z_][A-Za-z0-9_]*):[[:space:]]*(.*)$ ]]; then
            __dokku_cfg_key="${BASH_REMATCH[1]}"
            __dokku_cfg_val="${BASH_REMATCH[2]}"
            __dokku_cfg_out["$__dokku_cfg_key"]="$__dokku_cfg_val"
            __dokku_cfg_recognized=1
        fi
    done <<< "$__dokku_cfg_raw"

    [ "$__dokku_cfg_recognized" -eq 1 ]
}

openobserve_persist_app_network() {
    local app="$1" network="$2" cfg_ref="${3:-}" current existing found=0
    local -a networks=()

    if ! openobserve_capture_app_network "$app" "$network" "$cfg_ref"; then
        return 1
    fi
    current="$(openobserve_app_network_value "$app" --network-computed-attach-post-deploy)" || \
        return 1
    if [ -n "$current" ]; then
        read -r -a networks <<< "$current"
    fi
    for existing in "${networks[@]}"; do
        if [ "$existing" = "$network" ]; then
            found=1
            break
        fi
    done
    [ "$found" -eq 1 ] && return 0
    networks+=("$network")
    if ! openobserve_set_app_networks "$app" "${networks[@]}"; then
        openobserve_warn \
            "could not persist '$network' on $app with Dokku attach-post-deploy; telemetry may need reapplying after redeploy."
        return 1
    fi
    return 0
}

openobserve_restart_running_app() {
    local app="$1"
    if [ -z "$(openobserve_running_app_containers "$app")" ]; then
        return 0
    fi
    if ! dokku ps:restart "$app" >/dev/null 2>&1; then
        openobserve_warn "could not restart $app after changing telemetry configuration."
    fi
}

openobserve_app_configure() {
    local app="$1" component="$2" cfg_ref="${3:-}" environment
    local queue_size batch_default batch_size schedule_delay export_timeout sampler sampler_arg
    local resource_attributes otlp_headers pair key expected current changed=0
    local batch_loaded=0
    local -a args=()
    declare -A current_cfg=()

    environment="$(openobserve_environment_name)"
    queue_size="$(openobserve_bound_int \
        "${OPENOBSERVE_OTEL_BSP_MAX_QUEUE_SIZE:-2048}" 2048 256 16384)"
    batch_default=512
    [ "$queue_size" -lt "$batch_default" ] && batch_default="$queue_size"
    batch_size="$(openobserve_bound_int \
        "${OPENOBSERVE_OTEL_BSP_MAX_EXPORT_BATCH_SIZE:-$batch_default}" \
        "$batch_default" 64 "$queue_size")"
    schedule_delay="$(openobserve_bound_int \
        "${OPENOBSERVE_OTEL_BSP_SCHEDULE_DELAY:-5000}" 5000 100 60000)"
    export_timeout="$(openobserve_bound_int \
        "${OPENOBSERVE_OTEL_BSP_EXPORT_TIMEOUT:-30000}" 30000 1000 60000)"
    sampler="${OPENOBSERVE_OTEL_TRACES_SAMPLER:-parentbased_traceidratio}"
    case "$sampler" in
        parentbased_traceidratio|parentbased_always_on|always_off|traceidratio) ;;
        *) sampler="parentbased_traceidratio" ;;
    esac
    sampler_arg="$(openobserve_sampler_arg)"
    resource_attributes="service.namespace=ifritah,deployment.environment=${environment}"
    otlp_headers="$(openobserve_otlp_headers)" || return 1

    args=(
        "OTEL_EXPORTER_OTLP_TRACES_ENDPOINT=${OPENOBSERVE_OTLP_ENDPOINT}"
        "OTEL_EXPORTER_OTLP_TRACES_PROTOCOL=http/protobuf"
        "OTEL_EXPORTER_OTLP_HEADERS=${otlp_headers}"
        "OTEL_TRACES_EXPORTER=otlp"
        "OTEL_EXPORTER_OTLP_TRACES_INSECURE=true"
        "OTEL_SERVICE_NAME=ifritah-${component}"
        "OTEL_RESOURCE_ATTRIBUTES=${resource_attributes}"
        "OTEL_PROPAGATORS=tracecontext,baggage"
        "OTEL_TRACES_SAMPLER=${sampler}"
        "OTEL_TRACES_SAMPLER_ARG=${sampler_arg}"
        "OTEL_BSP_MAX_QUEUE_SIZE=${queue_size}"
        "OTEL_BSP_MAX_EXPORT_BATCH_SIZE=${batch_size}"
        "OTEL_BSP_SCHEDULE_DELAY=${schedule_delay}"
        "OTEL_BSP_EXPORT_TIMEOUT=${export_timeout}"
        "IFRITAH_OPENOBSERVE_WIRING=1"
    )
    if [ "$component" = "backend" ]; then
        args+=("METRICS_TOKEN=${OPENOBSERVE_TENANT_OTLP_TOKEN}")
    fi

    if [ "$cfg_ref" = "-" ]; then
        batch_loaded=0
    elif [ -n "$cfg_ref" ]; then
        local -n __oo_app_cfg_ref="$cfg_ref"
        batch_loaded=1
    elif dokku_load_app_config "$app" current_cfg; then
        batch_loaded=1
    fi

    for pair in "${args[@]}"; do
        key="${pair%%=*}"
        expected="${pair#*=}"
        if [ "$batch_loaded" -eq 1 ]; then
            if [ -n "$cfg_ref" ]; then
                current="${__oo_app_cfg_ref["$key"]:-}"
            else
                current="${current_cfg["$key"]:-}"
            fi
        else
            current="$(dokku config:get "$app" "$key" 2>/dev/null || true)"
        fi
        if [ "$current" != "$expected" ]; then
            changed=1
            break
        fi
    done

    if [ "$changed" -eq 1 ]; then
        if ! dokku config:set --no-restart "$app" "${args[@]}" >/dev/null 2>&1; then
            openobserve_warn "could not configure OTLP tracing environment on $app."
            return 1
        fi
        openobserve_info "updated OTLP tracing config on ${app}."
        openobserve_restart_running_app "$app"
    fi
    return 0
}

openobserve_app_network_value() {
    local app="$1" report_flag="$2" value
    value="$(dokku network:report "$app" "$report_flag" 2>/dev/null)" || {
        openobserve_warn \
            "could not read $report_flag for $app; refusing to overwrite Dokku network settings."
        return 1
    }
    value="${value//$'\r'/ }"
    value="${value//$'\n'/ }"
    value="${value#"${value%%[![:space:]]*}"}"
    value="${value%"${value##*[![:space:]]}"}"
    printf '%s' "$value"
}

openobserve_set_app_networks() {
    local app="$1"
    shift
    if [ "$#" -eq 0 ]; then
        if dokku network:set "$app" attach-post-deploy "" >/dev/null 2>&1; then
            return 0
        fi
    elif dokku network:set "$app" attach-post-deploy "$@" >/dev/null 2>&1; then
        return 0
    fi
    openobserve_warn "Dokku network:set failed for $app."
    return 1
}

openobserve_capture_app_network() {
    local app="$1" network="${2:-}" cfg_ref="${3:-}" captured wiring previous existing
    local batch_loaded=0
    local -a networks=() remaining=()
    declare -A current_cfg=()

    if [ "$cfg_ref" = "-" ]; then
        batch_loaded=0
    elif [ -n "$cfg_ref" ]; then
        local -n __oo_cap_cfg_ref="$cfg_ref"
        batch_loaded=1
    elif dokku_load_app_config "$app" current_cfg; then
        batch_loaded=1
    fi

    if [ "$batch_loaded" -eq 1 ]; then
        if [ -n "$cfg_ref" ]; then
            captured="${__oo_cap_cfg_ref[IFRITAH_OPENOBSERVE_NETWORK_CAPTURED]:-}"
        else
            captured="${current_cfg[IFRITAH_OPENOBSERVE_NETWORK_CAPTURED]:-}"
        fi
    else
        captured="$(dokku config:get "$app" IFRITAH_OPENOBSERVE_NETWORK_CAPTURED 2>/dev/null || true)"
    fi
    [ "$captured" = "1" ] && return 0

    previous="$(openobserve_app_network_value "$app" --network-attach-post-deploy)" || return 1
    if [ "$batch_loaded" -eq 1 ]; then
        if [ -n "$cfg_ref" ]; then
            wiring="${__oo_cap_cfg_ref[IFRITAH_OPENOBSERVE_WIRING]:-}"
        else
            wiring="${current_cfg[IFRITAH_OPENOBSERVE_WIRING]:-}"
        fi
    else
        wiring="$(dokku config:get "$app" IFRITAH_OPENOBSERVE_WIRING 2>/dev/null || true)"
    fi
    if [ "$wiring" = "1" ] && [ -n "$network" ] && [ -n "$previous" ]; then
        read -r -a networks <<< "$previous"
        for existing in "${networks[@]}"; do
            [ "$existing" = "$network" ] || remaining+=("$existing")
        done
        previous="${remaining[*]}"
    fi
    if ! dokku config:set --no-restart "$app" \
        IFRITAH_OPENOBSERVE_NETWORK_CAPTURED=1 \
        "IFRITAH_OPENOBSERVE_PREVIOUS_ATTACH_POST_DEPLOY=$previous" \
        >/dev/null 2>&1; then
        openobserve_warn "could not save the existing Dokku network settings for $app."
        return 1
    fi
    return 0
}

openobserve_remove_app_network() {
    local app="$1" network="$2" current existing found=0
    local -a networks=() remaining=()
    current="$(openobserve_app_network_value "$app" --network-attach-post-deploy)" || return 1
    if [ -n "$current" ]; then
        read -r -a networks <<< "$current"
    fi
    for existing in "${networks[@]}"; do
        if [ "$existing" = "$network" ]; then
            found=1
        else
            remaining+=("$existing")
        fi
    done
    [ "$found" -eq 1 ] || return 0
    openobserve_set_app_networks "$app" "${remaining[@]}"
}

openobserve_restore_app_network() {
    local app="$1" network="$2"
    # Reconcile the current Dokku value instead of restoring the old snapshot
    # wholesale. Operators may have added networks after telemetry enablement.
    openobserve_remove_app_network "$app" "$network"
}

openobserve_disconnect_running_app() {
    local app="$1" network="$2" container_id
    while IFS= read -r container_id; do
        [ -n "$container_id" ] || continue
        if openobserve_network_contains_container "$network" "$container_id"; then
            docker network disconnect "$network" "$container_id" >/dev/null 2>&1 || \
                openobserve_warn "could not disconnect $app from '$network'."
        fi
    done < <(openobserve_running_app_containers "$app")
}

openobserve_disable_app() {
    local app="$1" network="$2" marker captured
    declare -A current_cfg=()
    if dokku_load_app_config "$app" current_cfg; then
        marker="${current_cfg[IFRITAH_OPENOBSERVE_WIRING]:-}"
        captured="${current_cfg[IFRITAH_OPENOBSERVE_NETWORK_CAPTURED]:-}"
    else
        marker="$(dokku config:get "$app" IFRITAH_OPENOBSERVE_WIRING 2>/dev/null || true)"
        captured="$(dokku config:get "$app" IFRITAH_OPENOBSERVE_NETWORK_CAPTURED 2>/dev/null || true)"
    fi
    [ "$marker" = "1" ] || [ "$captured" = "1" ] || return 0

    openobserve_info "removing telemetry wiring from ${app}..."
    if ! openobserve_restore_app_network "$app" "$network"; then
        openobserve_warn \
            "could not remove the approved OpenObserve network from $app; retaining telemetry capture state."
        return 1
    fi
    if dokku config:unset --no-restart "$app" \
        OTEL_EXPORTER_OTLP_TRACES_ENDPOINT \
        OTEL_EXPORTER_OTLP_TRACES_PROTOCOL \
        OTEL_EXPORTER_OTLP_HEADERS \
        OTEL_TRACES_EXPORTER \
        OTEL_EXPORTER_OTLP_TRACES_INSECURE \
        OTEL_SERVICE_NAME \
        OTEL_RESOURCE_ATTRIBUTES \
        OTEL_PROPAGATORS \
        OTEL_TRACES_SAMPLER \
        OTEL_TRACES_SAMPLER_ARG \
        OTEL_BSP_MAX_QUEUE_SIZE \
        OTEL_BSP_MAX_EXPORT_BATCH_SIZE \
        OTEL_BSP_SCHEDULE_DELAY \
        OTEL_BSP_EXPORT_TIMEOUT \
        IFRITAH_OPENOBSERVE_NETWORK_CAPTURED \
        IFRITAH_OPENOBSERVE_PREVIOUS_ATTACH_POST_DEPLOY \
        IFRITAH_OPENOBSERVE_WIRING >/dev/null 2>&1; then
        :
    else
        openobserve_warn "could not remove OpenObserve environment from $app."
        return 1
    fi
    openobserve_disconnect_running_app "$app" "$network"
    openobserve_restart_running_app "$app"
}

openobserve_reconcile_tenant_apps() {
    local tenant="${1:-}"
    local backend_app="${2:-${tenant}-backend}"
    local frontend_app="${3:-${tenant}-frontend}"
    local mode network app component reconcile_failed=0
    declare -A _oo_app_cfg=()

    [ -n "$tenant" ] || return 0
    mode="$(openobserve_telemetry_mode)"
    case "$mode" in
        disabled)
            network="$OPENOBSERVE_DEFAULT_NETWORK_NAME"
            for app in "$backend_app" "$frontend_app"; do
                if dokku apps:exists "$app" >/dev/null 2>&1; then
                    if ! openobserve_disable_app "$app" "$network"; then
                        reconcile_failed=1
                    fi
                fi
            done
            return "$reconcile_failed"
            ;;
        invalid)
            return 0
            ;;
        enabled)
            network="$(openobserve_network_name)" || return 0
            if ! openobserve_ensure_network "$network"; then
                openobserve_warn \
                    "collector network is unavailable; preserving normal tenant deployment without telemetry wiring."
                return 0
            fi
            if ! openobserve_collector_running; then
                openobserve_warn \
                    "alloy-openobserve is not running; preserving normal tenant deployment and allowing asynchronous trace retries."
            fi
            for component in backend frontend; do
                app="${tenant}-${component}"
                [ "$component" = backend ] && app="$backend_app"
                [ "$component" = frontend ] && app="$frontend_app"
                if ! dokku apps:exists "$app" >/dev/null 2>&1; then
                    openobserve_warn "app $app does not exist yet; telemetry will be retried on the next lifecycle operation."
                    continue
                fi
                openobserve_info "reconciling ${component} telemetry for ${app}..."
                if dokku_load_app_config "$app" _oo_app_cfg; then
                    openobserve_persist_app_network "$app" "$network" _oo_app_cfg || true
                    openobserve_app_configure "$app" "$component" _oo_app_cfg || true
                else
                    openobserve_persist_app_network "$app" "$network" "-" || true
                    openobserve_app_configure "$app" "$component" "-" || true
                fi
                openobserve_connect_running_app "$app" "$network"
            done
            ;;
    esac
    return 0
}

# Read-only helper that computes and exports derived OpenTelemetry & metrics
# environment variables for zatca-daemon without mutating Docker state. Safe to
# call during --validate-only and verify-zatca-environment.sh Stage 3 checks.
openobserve_export_zatca_env_readonly() {
    local mode otlp_headers environment
    mode="$(openobserve_telemetry_mode)"
    [ "$mode" = "enabled" ] || return 0

    openobserve_network_name >/dev/null || return 0
    otlp_headers="$(openobserve_otlp_headers)" || return 0
    environment="$(openobserve_environment_name)"

    export ZATCA_OTEL_EXPORTER_OTLP_TRACES_ENDPOINT="${ZATCA_OTEL_EXPORTER_OTLP_TRACES_ENDPOINT:-${OPENOBSERVE_OTLP_ENDPOINT}}"
    export ZATCA_OTEL_EXPORTER_OTLP_TRACES_PROTOCOL="${ZATCA_OTEL_EXPORTER_OTLP_TRACES_PROTOCOL:-http/protobuf}"
    export ZATCA_OTEL_EXPORTER_OTLP_HEADERS="${ZATCA_OTEL_EXPORTER_OTLP_HEADERS:-${otlp_headers}}"
    export ZATCA_OTEL_SERVICE_NAME="${ZATCA_OTEL_SERVICE_NAME:-ifritah-zatca-daemon}"
    export ZATCA_OTEL_RESOURCE_ATTRIBUTES="${ZATCA_OTEL_RESOURCE_ATTRIBUTES:-service.namespace=ifritah,deployment.environment=${environment}}"
    export ZATCA_OTEL_PROPAGATORS="${ZATCA_OTEL_PROPAGATORS:-tracecontext,baggage}"
    export ZATCA_METRICS_TOKEN="${ZATCA_METRICS_TOKEN:-${OPENOBSERVE_TENANT_OTLP_TOKEN}}"
    return 0
}

# Prepare optional OpenTelemetry & metrics environment variables and ensure the
# private ingest network exists before starting zatca-daemon. Always fails open
# so ZATCA daemon lifecycle is never blocked by observability unavailability.
openobserve_prepare_zatca_env() {
    local mode network
    mode="$(openobserve_telemetry_mode)"
    [ "$mode" = "enabled" ] || return 0

    network="$(openobserve_network_name)" || return 0
    if ! openobserve_ensure_network "$network"; then
        openobserve_warn \
            "collector network is unavailable; starting zatca-daemon without telemetry wiring."
        return 0
    fi
    openobserve_export_zatca_env_readonly
    return 0
}

# Attach or detach a running zatca-daemon container on the approved private
# observability network(s) fail-open.
openobserve_reconcile_zatca_network() {
    local container="${1:-${ZATCA_DAEMON_CONTAINER:-zatca-daemon}}"
    local mode network container_id exporters_network="ifritah-observability-openobserve-exporters"
    command -v docker >/dev/null 2>&1 || return 0
    container_id="$(docker ps -q --filter "name=^/${container}$" 2>/dev/null | head -n 1 || true)"
    [ -n "$container_id" ] || return 0

    mode="$(openobserve_telemetry_mode)"
    case "$mode" in
        enabled)
            network="$(openobserve_network_name)" || return 0
            if openobserve_ensure_network "$network"; then
                if ! openobserve_network_contains_container "$network" "$container_id"; then
                    docker network connect "$network" "$container_id" >/dev/null 2>&1 || \
                        openobserve_warn "could not connect $container to '$network'."
                fi
            fi
            # Connect to the private exporters bridge when present so
            # nats-exporter-openobserve can reach zatca-daemon:8222 without
            # exposing NATS monitor outside loopback.
            if docker network inspect "$exporters_network" >/dev/null 2>&1; then
                if ! openobserve_network_contains_container "$exporters_network" "$container_id"; then
                    docker network connect "$exporters_network" "$container_id" >/dev/null 2>&1 || \
                        openobserve_warn "could not connect $container to '$exporters_network'."
                fi
            fi
            ;;
        disabled)
            for network in "$OPENOBSERVE_DEFAULT_NETWORK_NAME" "$exporters_network"; do
                if docker network inspect "$network" >/dev/null 2>&1 &&
                    openobserve_network_contains_container "$network" "$container_id"; then
                    docker network disconnect "$network" "$container_id" >/dev/null 2>&1 || \
                        openobserve_warn "could not disconnect $container from '$network'."
                fi
            done
            ;;
    esac
    return 0
}

reconcile_progress_log() {
    if declare -F deployment_log >/dev/null 2>&1 &&
        [ "${DEPLOY_LOGGING_INITIALIZED:-0}" = "1" ]; then
        deployment_log INFO "$*"
    fi
    printf '[+] %s\n' "$*"
}

# Reconcile Dokku's persisted public routing for one tenant.
#
# Dokku stores domains and config independently from BASE_DOMAIN. Callers that
# may deploy or rebuild an app should run this before doing so, so a later
# image or migration failure cannot leave the tenant on its old public URL.
# ROUTING_RESTARTED is set for callers that need to avoid a duplicate restart.
reconcile_tenant_routing() {
    local tenant="${1:-}"
    local restart_mode="${2:-on-change}"
    local tenant_domain public_url_value backend_app frontend_app
    local frontend_domains backend_domains app_domain api_url
    local frontend_domain_present=false
    local routing_changed=false
    declare -A frontend_cfg=()

    [ -n "$tenant" ] || {
        echo "Tenant name is required for routing reconciliation." >&2
        return 1
    }

    tenant="$(tenant_full_name "$tenant")" || return 1
    tenant_domain="${tenant}.${BASE_DOMAIN:?BASE_DOMAIN not set}"
    public_url_value="$(public_tenant_url "$tenant")" || return 1
    backend_app="${tenant}-backend"
    frontend_app="${tenant}-frontend"
    ROUTING_RESTARTED=false

    reconcile_progress_log "Reconciling domains and app config for ${tenant}..."
    frontend_domains="$(dokku domains:report "$frontend_app" --domains-app-vhosts 2>/dev/null || true)"
    backend_domains="$(dokku domains:report "$backend_app" --domains-app-vhosts 2>/dev/null || true)"
    if dokku_load_app_config "$frontend_app" frontend_cfg; then
        app_domain="${frontend_cfg[APP_DOMAIN]:-}"
        api_url="${frontend_cfg[API_URL]:-}"
    else
        app_domain="$(dokku config:get "$frontend_app" APP_DOMAIN 2>/dev/null || true)"
        api_url="$(dokku config:get "$frontend_app" API_URL 2>/dev/null || true)"
    fi

    local domain
    for domain in $frontend_domains; do
        if [ "$domain" = "$tenant_domain" ]; then
            frontend_domain_present=true
            break
        fi
    done
    if ! $frontend_domain_present || [ "$app_domain" != "$tenant_domain" ] ||
        [ "$api_url" != "${public_url_value}/api" ] ||
        [ -n "$(printf '%s' "$backend_domains" | tr -d '[:space:]')" ]; then
        routing_changed=true
    fi

    # Backend stays internal-only; frontend owns the public hostname.
    dokku domains:clear "$backend_app" >/dev/null || true
    dokku proxy:disable "$backend_app" >/dev/null 2>&1 || true
    dokku domains:clear "$frontend_app" >/dev/null
    dokku domains:add "$frontend_app" "$tenant_domain" >/dev/null
    dokku config:set --no-restart "$frontend_app" \
        APP_DOMAIN="$tenant_domain" \
        API_URL="${public_url_value}/api"

    if [ "$routing_changed" = true ] && [ "$restart_mode" != "no-restart" ]; then
        reconcile_progress_log "Restarting frontend ${frontend_app} to apply routing changes..."
        dokku ps:restart "$frontend_app"
        ROUTING_RESTARTED=true
    fi

    # OpenObserve application wiring is opt-in and fail-open. A collector or
    # private-network problem must never prevent routing repair or deployment.
    reconcile_progress_log "Reconciling OpenObserve telemetry for ${tenant}..."
    openobserve_reconcile_tenant_apps "$tenant" "$backend_app" "$frontend_app" || true
    reconcile_progress_log "Routing and telemetry reconciliation complete for ${tenant}."
}

# Resolve the control-plane MySQL account at call time. Helpers are sourced
# before individual scripts load config.env, so this must not be cached here.
# MYSQL_ROOT_* remains a compatibility fallback for existing installations;
# the account is an admin/deployer account and is not required to be MySQL root.
mysql_admin_user() {
    if [ -n "${MYSQL_ADMIN_USER:-}" ]; then
        printf '%s' "$MYSQL_ADMIN_USER"
    elif [ -n "${MYSQL_ROOT_USER:-}" ]; then
        printf '%s' "$MYSQL_ROOT_USER"
    elif [ -n "${MYSQL_ROOT_PASSWORD:-}" ] && [ -z "${MYSQL_ADMIN_PASSWORD:-}" ]; then
        # Old installs set only MYSQL_ROOT_PASSWORD and used root implicitly.
        printf '%s' "root"
    else
        printf '%s' "dokku_admin"
    fi
}

mysql_admin_password() {
    printf '%s' "${MYSQL_ADMIN_PASSWORD:-${MYSQL_ROOT_PASSWORD:-}}"
}

mysql_admin_configured() {
    local password
    password="$(mysql_admin_password)"
    [ -n "$password" ] && [ "$password" != "changeme" ]
}

# MySQL client (supports stdin/heredocs)
run_mysql() {
    local host user password
    host="$(_resolve_mysql_host)"
    user="$(mysql_admin_user)"
    password="$(mysql_admin_password)"
    if [ "${DASHBOARD_ENV:-}" = "dev" ]; then
        echo -e "${BLUE:-}[i]${NC:-} [dev-diag] run_mysql via=${_MYSQL_VIA} host=${host} port=${MYSQL_PORT:-3306} user=${user} args=[$*]" >&2
    fi
    if [ "$_MYSQL_VIA" = "host" ]; then
        MYSQL_PWD="$password" \
            mysql --protocol=TCP -h "$host" -P "${MYSQL_PORT:-3306}" -u "$user" "$@"
    else
        docker run --rm -i \
            --add-host=host.docker.internal:host-gateway \
            -e "MYSQL_PWD=${password}" \
            mysql:8.0 \
            mysql --protocol=TCP -h "$host" -P "${MYSQL_PORT:-3306}" -u "$user" "$@"
    fi
}

# mysqldump (stdout flows to host for piping)
run_mysqldump() {
    local host user password
    host="$(_resolve_mysql_host)"
    user="$(mysql_admin_user)"
    password="$(mysql_admin_password)"
    if [ "$_MYSQL_VIA" = "host" ]; then
        MYSQL_PWD="$password" \
            mysqldump --protocol=TCP -h "$host" -P "${MYSQL_PORT:-3306}" -u "$user" "$@"
    else
        docker run --rm \
            --add-host=host.docker.internal:host-gateway \
            -e "MYSQL_PWD=${password}" \
            mysql:8.0 \
            mysqldump --protocol=TCP -h "$host" -P "${MYSQL_PORT:-3306}" -u "$user" "$@"
    fi
}

# Ensure the Dokku container exists and is running. If it's missing or
# stopped, try to (re)create / start it via setup-dokku.sh, sourcing
# install.env / config.env first when no CONFIG_FILE is active so DOKKU_PORT
# and DOKKU_HOSTNAME come from the operator's configuration without clobbering
# a caller's explicit CONFIG_FILE environment. On failure, dump the last 200
# lines of `docker logs <dokku-container>` so the caller doesn't have to dig
# for the reason.
#
# Idempotent and cheap: a running container short-circuits in O(1).
ensure_dokku_running() {
    [ -n "${_DOKKU_ENSURED:-}" ] && return 0

    local script_dir
    script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    local repo_dir
    repo_dir="$(dirname "$script_dir")"

    local _dc=""
    local _has_config_file=false
    if [ -n "${CONFIG_FILE:-}" ] && [ -f "$CONFIG_FILE" ]; then
        _has_config_file=true
        # Do not re-source repo config.env / install.env into the caller's shell
        # when CONFIG_FILE is active, so custom --config variables stay intact.
        if [ -n "${DOKKU_CONTAINER:-}" ]; then
            _dc="$DOKKU_CONTAINER"
        else
            _dc="$(
                trap - ERR
                set +eu
                # shellcheck disable=SC1090
                source "$CONFIG_FILE" >/dev/null 2>&1 || true
                printf '%s' "${DOKKU_CONTAINER:-}" | tr -d '\r'
            )"
            if [ -n "$_dc" ]; then
                DOKKU_CONTAINER="$_dc"
            fi
        fi
    else
        # Source config.env first then install.env so the operator's install.env
        # wins over the auto-generated config.env (matches setup-dokku.sh).
        local _caller_dc="${DOKKU_CONTAINER:-}"
        local f
        for f in "$repo_dir/config.env" "$repo_dir/install.env"; do
            if [ -f "$f" ]; then
                # shellcheck disable=SC1090
                set -a; . "$f"; set +a
            fi
        done
        if [ -n "$_caller_dc" ]; then
            DOKKU_CONTAINER="$_caller_dc"
        fi
        _dc="${DOKKU_CONTAINER:-}"
    fi

    # DOKKU_CONTAINER can be set in config.env (e.g. "dokku-test-local") or
    # defaults to "dokku" for production installs.
    _dc="${_dc:-dokku}"

    if docker ps --format '{{.Names}}' 2>/dev/null | grep -qx "${_dc}"; then
        export _DOKKU_ENSURED=1
        return 0
    fi

    if docker ps -a --format '{{.Names}}' 2>/dev/null | grep -qx "${_dc}"; then
        echo "[+] dokku container exists but is not running — starting it..." >&2
        if docker start "${_dc}" >/dev/null 2>&1; then
            export _DOKKU_ENSURED=1
            return 0
        fi
        echo "[✗] Failed to start existing dokku container. Last 200 log lines:" >&2
        docker logs --tail 200 "${_dc}" 2>&1 | sed 's/^/    /' >&2
        return 1
    fi

    echo "[+] dokku container not found — bootstrapping via setup-dokku.sh" >&2
    local _setup_rc=0
    if $_has_config_file; then
        (
            trap - ERR
            _caller_port="${DOKKU_PORT:-}"
            _caller_host="${DOKKU_HOSTNAME:-}"
            # shellcheck disable=SC1090
            set -a; . "$CONFIG_FILE"; set +a
            if [ -n "$_caller_port" ]; then
                DOKKU_PORT="$_caller_port"
            fi
            if [ -n "$_caller_host" ]; then
                DOKKU_HOSTNAME="$_caller_host"
            fi
            if [ -n "${DOKKU_PORT:-}" ]; then
                export DOKKU_PORT
            fi
            if [ -n "${DOKKU_HOSTNAME:-}" ]; then
                export DOKKU_HOSTNAME
            fi
            exec bash "$script_dir/setup-dokku.sh"
        ) >&2 || _setup_rc=$?
    else
        bash "$script_dir/setup-dokku.sh" >&2 || _setup_rc=$?
    fi
    if [ "$_setup_rc" -ne 0 ]; then
        echo "[✗] setup-dokku.sh failed. Last 200 log lines from dokku container (if any):" >&2
        docker logs --tail 200 "${_dc}" 2>&1 | sed 's/^/    /' >&2 || true
        return 1
    fi
    export _DOKKU_ENSURED=1
    return 0
}

# Run a shell command inside the Dokku container
dokku_shell() {
    ensure_dokku_running || return 1
    _dokku_fix_hostname
    docker exec -i "${DOKKU_CONTAINER:-dokku}" bash -c "$*"
}

# Wrapper for the `dokku` CLI. Dokku always runs as a Docker container in this
# setup; defining this as a shell function means every script that sources
# lib.sh gets a working `dokku` even when /usr/local/bin/dokku is missing
# (e.g. setup.sh died before it wrote the wrapper, or PATH is sanitized by
# sudo). The function takes precedence over any binary on PATH within this
# shell, so behavior stays consistent across hosts.
dokku() {
    ensure_dokku_running || return 1
    _dokku_fix_hostname
    docker exec -i "${DOKKU_CONTAINER:-dokku}" dokku "$@"
}

# Resolve the port a Dokku app listens on inside its web container. The
# `<app>.web` DNS name reaches the container directly, so it does not use the
# edge nginx port configured by `ports:set`.
dokku_app_port() {
    local app="$1" container="${DOKKU_CONTAINER:-dokku}" key port
    for key in SERVER_PORT PORT; do
        if ! port="$(docker exec -i "$container" dokku config:get "$app" "$key" 2>/dev/null |
            awk 'NF {print $1; exit}')"; then
            port=""
        fi
        case "$port" in
            ''|*[!0-9]*) continue ;;
        esac
        if [ "$port" -ge 1 ] 2>/dev/null && [ "$port" -le 65535 ] 2>/dev/null; then
            printf '%s' "$port"
            return 0
        fi
    done

    if ! port="$(docker exec -i "$container" dokku ports:report "$app" 2>/dev/null |
        sed -nE 's/.*Ports map:[[:space:]]*[[:alnum:]_.-]+:[0-9]+:([0-9]+).*/\1/p' |
        head -n1)"; then
        port=""
    fi
    case "$port" in
        ''|*[!0-9]*) ;;
        *)
            if [ "$port" -ge 1 ] 2>/dev/null && [ "$port" -le 65535 ] 2>/dev/null; then
                printf '%s' "$port"
                return 0
            fi
            ;;
    esac

    # Legacy apps without a configured container port use Dokku's edge port.
    printf '80'
}

# Deploy an app from a Docker image. Dokku's git:from-image returns non-zero
# when the image reference string did not change, even if the tag was re-pushed
# and already pulled locally. In that case, rebuild the existing image source so
# same-version rollouts are still deployable.
dokku_git_from_image() {
    local app="$1" image="$2" out rc
    if out="$(dokku git:from-image "$app" "$image" 2>&1)"; then
        printf '%s\n' "$out"
        return 0
    fi
    rc=$?
    printf '%s\n' "$out"
    if printf '%s\n' "$out" | grep -qi 'No changes detected'; then
        echo "[!] No source image ref change for $app; rebuilding existing Dokku image source." >&2
        dokku ps:rebuild "$app"
        return $?
    fi
    return "$rc"
}

# Record the public, non-secret build identity alongside the Dokku config.
# Dokku often replaces the configured image with a local dokku/<app>:latest
# image, so status must retain the requested image ref and resolved digest.
record_build_identity() {
    local app="$1" image="$2" version digest commit short_commit channel source workflow_id workflow_url built_at deployed_at
    version="$(docker image inspect -f '{{index .Config.Labels "org.opencontainers.image.version"}}' "$image" 2>/dev/null || true)"
    [ -z "$version" ] || [ "$version" = "<no value>" ] && version=""
    if [ -z "$version" ]; then
        version="${image##*:}"
    fi
    digest="$(docker image inspect -f '{{range .RepoDigests}}{{println .}}{{end}}' "$image" 2>/dev/null \
        | awk -F@ 'NF==2 {print $2; exit}')"
    if [ -z "$digest" ] && [[ "$image" == *@sha256:* ]]; then
        digest="${image##*@}"
    fi
    commit="$(docker image inspect -f '{{index .Config.Labels "org.opencontainers.image.revision"}}' "$image" 2>/dev/null || true)"
    [ "$commit" = "<no value>" ] && commit=""
    short_commit="$commit"
    [ ${#short_commit} -gt 7 ] && short_commit="${short_commit:0:7}"
    channel="$(docker image inspect -f '{{index .Config.Labels "org.opencontainers.image.channel"}}' "$image" 2>/dev/null || true)"
    [ "$channel" = "<no value>" ] && channel=""
    source="$(docker image inspect -f '{{index .Config.Labels "org.opencontainers.image.source"}}' "$image" 2>/dev/null || true)"
    [ "$source" = "<no value>" ] && source=""
    workflow_id="$(docker image inspect -f '{{index .Config.Labels "com.ifritah.build.workflow_run_id"}}' "$image" 2>/dev/null || true)"
    [ "$workflow_id" = "<no value>" ] && workflow_id=""
    workflow_url="$(docker image inspect -f '{{index .Config.Labels "com.ifritah.build.workflow_run_url"}}' "$image" 2>/dev/null || true)"
    [ "$workflow_url" = "<no value>" ] && workflow_url=""
    built_at="$(docker image inspect -f '{{index .Config.Labels "org.opencontainers.image.created"}}' "$image" 2>/dev/null || true)"
    [ "$built_at" = "<no value>" ] && built_at=""
    deployed_at="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
    dokku config:set --no-restart "$app" \
        APP_VERSION="$version" \
        APP_CHANNEL="$channel" \
        APP_COMMIT="$commit" \
        APP_CREATED="$built_at" \
        APP_IMAGE_CHANNEL="$channel" \
        APP_IMAGE_VERSION="$version" \
        APP_IMAGE_COMMIT="$commit" \
        APP_IMAGE_COMMIT_SHORT="$short_commit" \
        APP_IMAGE_CHANNEL="$channel" \
        APP_SOURCE="$source" \
        APP_IMAGE_REF="$image" \
        APP_IMAGE_DIGEST="$digest" \
        APP_WORKFLOW_RUN_ID="$workflow_id" \
        APP_WORKFLOW_RUN_URL="$workflow_url" \
        APP_WORKFLOW_RUN="$workflow_id" \
        APP_BUILT_AT="$built_at" \
        APP_DEPLOYED_AT="$deployed_at"
}

# Silence the harmless but noisy "sudo: unable to resolve host <containerid>"
# warning that Dokku's internal sudo calls produce when the dokku container
# was started without --hostname. Idempotent: only writes /etc/hosts once per
# shell, and only if the entry is actually missing inside the container.
_dokku_fix_hostname() {
    [ -n "${_DOKKU_HOSTS_FIXED:-}" ] && return 0
    local _dc="${DOKKU_CONTAINER:-dokku}"
    docker ps --format '{{.Names}}' 2>/dev/null | grep -qx "${_dc}" || return 0
    local h
    h=$(docker exec "${_dc}" hostname 2>/dev/null) || return 0
    [ -n "$h" ] || return 0
    if ! docker exec "${_dc}" grep -q "[[:space:]]${h}\$" /etc/hosts 2>/dev/null; then
        docker exec -u root "${_dc}" sh -c "echo '127.0.1.1 ${h}' >> /etc/hosts" 2>/dev/null || true
    fi
    export _DOKKU_HOSTS_FIXED=1
}

# =============================================================================
# Host port allocation (used in NGINX_MODE=behind-nginx)
# =============================================================================
# _collect_used_ports
#   Prints, one per line, every TCP port we want to avoid when allocating a
#   new host-side port for a tenant app:
#     1. Host-side ports already mapped by any existing Dokku app
#     2. Ports currently listening on this host (best-effort; the dashboard
#        sidecar's network namespace may differ from the real host, but Dokku
#        port-map dedup is the critical invariant)
_collect_used_ports() {
    local apps app
    apps="$(dokku --quiet apps:list 2>/dev/null || true)"
    for app in $apps; do
        # `dokku ports:report <app> --proxy-port-map` returns
        #   "http:18000:8000 https:18443:8000 ..."
        dokku ports:report "$app" --proxy-port-map 2>/dev/null \
            | tr ' ' '\n' \
            | awk -F: '/^[a-zA-Z]+:[0-9]+:[0-9]+$/ {print $2}'
    done
    if command -v ss &>/dev/null; then
        ss -ltn 2>/dev/null | awk 'NR>1 {n=split($4,a,":"); print a[n]}'
    elif command -v netstat &>/dev/null; then
        netstat -ltn 2>/dev/null | awk 'NR>2 {n=split($4,a,":"); print a[n]}'
    fi
}

# allocate_host_port <range_start> <range_end> [exclude_csv]
#   Echoes the lowest free port in [range_start, range_end] not in the used
#   set or in the comma-separated exclusion list. Returns 1 if none free.
allocate_host_port() {
    local start="$1" end="$2" exclude_csv="${3:-}"
    local used p x skip
    used="$(_collect_used_ports | sort -un)"
    for ((p=start; p<=end; p++)); do
        if echo "$used" | grep -qx "$p"; then continue; fi
        skip=0
        if [ -n "$exclude_csv" ]; then
            local IFS=','
            for x in $exclude_csv; do
                if [ "$x" = "$p" ]; then skip=1; break; fi
            done
        fi
        [ "$skip" -eq 1 ] && continue
        echo "$p"
        return 0
    done
    return 1
}

# Get remote Docker Hub image digest (public, anonymous)
get_remote_digest() {
    local image="$1"
    local tag="${2:-latest}"
    local repo="$image"
    [[ "$repo" != *"/"* ]] && repo="library/$repo"

    local token_response token headers digest
    token_response=$(curl -fsS "https://auth.docker.io/token?service=registry.docker.io&scope=repository:${repo}:pull") || {
        echo "Docker Hub token request failed for ${image}:${tag}" >&2
        return 1
    }
    token=$(printf '%s' "$token_response" | grep -o '"token":"[^"]*"' | cut -d'"' -f4)
    [ -n "$token" ] || {
        echo "Docker Hub token response did not contain a token for ${image}:${tag}" >&2
        return 1
    }

    headers=$(curl -fsS -D - -o /dev/null -H "Authorization: Bearer ${token}" \
        -H "Accept: application/vnd.docker.distribution.manifest.v2+json" \
        -H "Accept: application/vnd.oci.image.index.v1+json" \
        "https://registry-1.docker.io/v2/${repo}/manifests/${tag}") || {
        echo "Docker Hub manifest request failed for ${image}:${tag}" >&2
        return 1
    }
    digest=$(printf '%s\n' "$headers" | grep -i "docker-content-digest" | awk '{print $2}' | tr -d '\r' | head -n1)
    [ -n "$digest" ] || {
        echo "Docker Hub did not return a digest for ${image}:${tag}" >&2
        return 1
    }
    printf '%s\n' "$digest"
}

# Canonical state helpers shared by the poller and webhook. The state key
# includes the app type and tag, so a webhook for DEV_TAG updates the exact
# file read by auto-pull.sh instead of creating a second cache entry.
auto_pull_state_dir() {
    printf '%s' "${AUTO_PULL_STATE_DIR:-/var/lib/auto-pull}"
}

auto_pull_digest_component() {
    printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | sed 's/[^a-z0-9_.-]/-/g'
}

auto_pull_digest_key() {
    local app_type tag
    app_type="$(auto_pull_digest_component "$1")"
    tag="$(auto_pull_digest_component "${2:-latest}")"
    [ -n "$app_type" ] && [ -n "$tag" ] || return 1
    printf '%s-%s' "$app_type" "$tag"
}

auto_pull_digest_path() {
    local app_type="$1" tag="${2:-latest}" state_dir="${3:-$(auto_pull_state_dir)}"
    printf '%s/%s.digest' "$state_dir" "$(auto_pull_digest_key "$app_type" "$tag")"
}

auto_pull_digest_tenant_key() {
    local tenant
    tenant="$(auto_pull_digest_component "$1")"
    [ -n "$tenant" ] || return 1
    printf 'tenant_%s' "$tenant"
}

# Read the last deployed digest. Older installs wrote <type>.digest; use that
# file only for the configured DEV_TAG and migrate it on the next successful
# deployment, which avoids replaying an already deployed webhook.
auto_pull_digest_read() {
    local app_type="$1" tag="${2:-latest}" state_dir="${3:-$(auto_pull_state_dir)}"
    local path legacy value
    path="$(auto_pull_digest_path "$app_type" "$tag" "$state_dir")" || return 1
    if [ -f "$path" ]; then
        value="$(sed -n 's/^last_deployed_digest=//p' "$path" | head -n1)"
        [ -n "$value" ] && { printf '%s\n' "$value"; return 0; }
        sed -n '1p' "$path"
        return 0
    fi
    legacy="${state_dir}/$(auto_pull_digest_component "$app_type").digest"
    if [ "$tag" = "${DEV_TAG:-}" ] && [ "$legacy" != "$path" ] && [ -f "$legacy" ]; then
        sed -n '1p' "$legacy"
    fi
}

# Read tenant-specific state first, then fall back to the all-tenant state.
# This keeps a targeted webhook from making the poller skip tenants that have
# not received the image yet, while preserving compatibility with old state.
auto_pull_digest_read_for_tenant() {
    local app_type="$1" tag="${2:-latest}" tenant="$3" state_dir="${4:-$(auto_pull_state_dir)}"
    local path tenant_key value
    path="$(auto_pull_digest_path "$app_type" "$tag" "$state_dir")" || return 1
    tenant_key="$(auto_pull_digest_tenant_key "$tenant")" || return 1
    if [ -f "$path" ]; then
        value="$(awk -F= -v key="${tenant_key}_last_deployed_digest" \
            '$1 == key {print substr($0, index($0, "=") + 1); exit}' "$path")"
        [ -n "$value" ] && { printf '%s\n' "$value"; return 0; }
    fi
    auto_pull_digest_read "$app_type" "$tag" "$state_dir"
}

# Write all-tenant reconciliation state with a same-directory rename so
# readers never see a partial file. Tenant markers are removed because every
# eligible tenant has just been reconciled and the global marker supersedes
# them. Callers must hold the shared auto-pull lock.
auto_pull_digest_write() {
    local app_type="$1" tag="$2" digest="$3" image="${4:-}" state_dir="${5:-$(auto_pull_state_dir)}"
    local path tmp
    [ -n "$digest" ] || return 1
    path="$(auto_pull_digest_path "$app_type" "$tag" "$state_dir")" || return 1
    mkdir -p "$state_dir"
    tmp="${path}.$$"
    umask 077
    {
        printf 'last_seen_digest=%s\n' "$digest"
        printf 'last_deployed_digest=%s\n' "$digest"
        [ -n "$image" ] && printf 'image=%s\n' "$image"
        printf 'tag=%s\n' "$tag"
        printf 'updated_at=%s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
    } > "$tmp" || { rm -f "$tmp"; return 1; }
    mv -f "$tmp" "$path"
}

# Write only one tenant/component marker while preserving the canonical
# app-type/tag file and any other tenant markers. The rename makes retries
# idempotent and prevents readers from observing a partial state file.
auto_pull_digest_write_for_tenant() {
    local app_type="$1" tag="$2" tenant="$3" digest="$4" image="${5:-}" state_dir="${6:-$(auto_pull_state_dir)}"
    local path tmp tenant_key preserved
    [ -n "$digest" ] || return 1
    path="$(auto_pull_digest_path "$app_type" "$tag" "$state_dir")" || return 1
    tenant_key="$(auto_pull_digest_tenant_key "$tenant")" || return 1
    mkdir -p "$state_dir"
    tmp="${path}.$$"
    umask 077
    preserved=""
    if [ -f "$path" ]; then
        preserved="$(awk -F= -v prefix="${tenant_key}_" '
            index($1, prefix) != 1 { print }
        ' "$path")"
    fi
    {
        [ -z "$preserved" ] || printf '%s\n' "$preserved"
        printf '%s_last_seen_digest=%s\n' "$tenant_key" "$digest"
        printf '%s_last_deployed_digest=%s\n' "$tenant_key" "$digest"
        printf '%s_updated_at=%s\n' "$tenant_key" "$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
    } > "$tmp" || { rm -f "$tmp"; return 1; }
    mv -f "$tmp" "$path"
}

auto_pull_cron_line() {
    local script="$1" config="$2"
    printf '*/2 * * * * %q --config %q >> /var/log/auto-pull.log 2>&1' "$script" "$config"
}

# Install exactly one poller entry while preserving unrelated crontab entries.
ensure_auto_pull_schedule() {
    local script="$1" config="$2" existing filtered line
    command -v crontab >/dev/null 2>&1 || {
        echo "crontab is unavailable; install cron before enabling auto-pull." >&2
        return 1
    }
    existing="$(crontab -l 2>/dev/null || true)"
    filtered="$(printf '%s\n' "$existing" | grep -v 'auto-pull\.sh' || true)"
    line="$(auto_pull_cron_line "$script" "$config")"
    {
        [ -z "$filtered" ] || printf '%s\n' "$filtered"
        printf '%s\n' "$line"
    } | crontab - || {
        echo "failed to install auto-pull crontab entry." >&2
        return 1
    }
    if ! crontab -l 2>/dev/null | grep -Fq -- "$script"; then
        echo "auto-pull crontab verification failed; expected ${script}." >&2
        return 1
    fi
}

auto_pull_cron_status() {
    local script="${1:-}" output rc
    if ! command -v crontab >/dev/null 2>&1; then
        printf 'error\tcrontab command unavailable; install cron and rerun setup.sh'
        return 0
    fi
    if output="$(crontab -l 2>&1)"; then
        rc=0
    else
        rc=$?
    fi
    if [ "$rc" -ne 0 ]; then
        if printf '%s' "$output" | grep -qi 'no crontab for'; then
            printf 'absent\tNo user crontab exists; run sudo bash %s' "${script:-scripts/setup.sh}"
        else
            printf 'error\tUnable to read user crontab (exit %s): %s' "$rc" "$output"
        fi
        return 0
    fi
    if ! printf '%s\n' "$output" | grep -q 'auto-pull\.sh'; then
        printf 'absent\tAuto-pull cron entry is missing; run sudo bash %s' "${script:-scripts/setup.sh}"
        return 0
    fi
    if [ -n "$script" ] && [ ! -x "$script" ]; then
        printf 'error\tAuto-pull cron exists but script is missing or not executable: %s' "$script"
        return 0
    fi
    printf 'active\tAuto-pull cron is installed and references auto-pull.sh'
}

# =============================================================================
# Backup metadata helpers
# =============================================================================
# A backup "set" is one timestamped run for a tenant. It is described by a
# sidecar manifest file named "<tenant>_<timestamp>.meta.json" living next to
# the .tar.gz / .sql.gz artifacts in BACKUP_DIR. The manifest lets the backup
# tooling distinguish user-created backups (protected from policy deletion)
# from automatic backups (retained/deleted by the retention policy), and
# records whether the artifacts passed integrity verification.

# backup_id <tenant> <timestamp> -> the stable id for a backup set.
backup_id() { printf '%s_%s' "$1" "$2"; }

# json_escape <string> -> minimally escaped JSON string body (no quotes).
json_escape() {
    local s="$1"
    s="${s//\\/\\\\}"
    s="${s//\"/\\\"}"
    s="${s//$'\n'/\\n}"
    s="${s//$'\r'/\\r}"
    s="${s//$'\t'/\\t}"
    printf '%s' "$s"
}

# Read a scalar string field from a backup manifest file. Best-effort JSON
# scraping that avoids a jq dependency (the runner image may not ship jq).
#   backup_meta_field <meta-file> <field>
backup_meta_field() {
    local file="$1" field="$2"
    [ -f "$file" ] || return 1
    local value
    value="$(sed -n "s/.*\"${field}\"[[:space:]]*:[[:space:]]*\"\\([^\"]*\\)\".*/\\1/p" "$file" | head -n1)"
    if [ -n "$value" ]; then
        printf '%s\n' "$value"
        return 0
    fi
    sed -n "s/.*\"${field}\"[[:space:]]*:[[:space:]]*\\(true\\|false\\|[0-9][0-9]*\\).*/\\1/p" "$file" | head -n1
}

# Verify a gzip artifact's integrity. Works for both .tar.gz (verifies the
# tar stream too) and .sql.gz. Returns non-zero on any corruption/empty file.
verify_gzip_artifact() {
    local file="$1"
    [ -f "$file" ] || return 1
    [ -s "$file" ] || return 1
    gzip -t "$file" 2>/dev/null || return 1
    case "$file" in
        *.tar.gz) tar -tzf "$file" >/dev/null 2>&1 || return 1 ;;
    esac
    return 0
}

# backup_artifact_path <artifact> -> absolute path inside BACKUP_DIR.
# Manifest artifact names are generated by this repository and must remain
# basenames so a corrupt manifest cannot make cleanup or restore touch another
# path.
backup_artifact_path() {
    local artifact="$1"
    case "$artifact" in
        ""|"."|".."|*/*|*\\*) return 1 ;;
    esac
    printf '%s/%s' "${BACKUP_DIR:?BACKUP_DIR is not set}" "$artifact"
}

valid_backup_id() {
    local id="$1"
    [ -n "$id" ] && [ ${#id} -le 80 ] || return 1
    case "$id" in
        *[!A-Za-z0-9_-]*) return 1 ;;
    esac
}

# Write a backup manifest. Positional args keep callers simple:
#   write_backup_manifest <meta-file> <tenant> <timestamp> <origin> <owner> \
#                         <files-artifact|-> <db-artifact|-> <verified:true|false> [label]
write_backup_manifest() {
    local meta="$1" tenant="$2" ts="$3" origin="$4" owner="$5" files="$6" db="$7" verified="$8" label="${9:-}"
    local files_base="" db_base=""
    [ "$files" != "-" ] && [ -n "$files" ] && files_base="$(basename "$files")"
    [ "$db" != "-" ] && [ -n "$db" ] && db_base="$(basename "$db")"
    cat > "$meta" <<EOF
{
  "id": "$(json_escape "$(backup_id "$tenant" "$ts")")",
  "tenant": "$(json_escape "$tenant")",
  "timestamp": "$(json_escape "$ts")",
  "origin": "$(json_escape "$origin")",
  "owner": "$(json_escape "$owner")",
  "label": "$(json_escape "$label")",
  "files_artifact": "$(json_escape "$files_base")",
  "db_artifact": "$(json_escape "$db_base")",
  "label": "$(json_escape "$label")",
  "verified": ${verified},
  "created_at": "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
}

EOF
}

# =============================================================================
# Tenant migrations and registry key
# =============================================================================
# Goose is the only migration path: a tenant DB is built by the backend image's
# /app/migrate command (`up`), run before the new image is deployed. Deployment
# writes rows only; it never ALTERs or CREATEs tables in zatca_master or in a
# tenant DB. The backend refuses to start without company.tenant_key, which is
# copied from zatca_master.tenant.tenant_key and never generated here.
: "${DEPLOY_STATE_DB:=deployment_state}"

# goose_run <image> <up|status> <host> <port> <db> <user> <password>
#   Runs /app/migrate from <image> against one tenant DB. cmd/migrate reads only
#   HOST (host:port), DBNAME, DBUSER and PASSWORD (ifritah-go cmd/migrate/main.go).
#   The host is mapped the way the migration container sees it (see mysql_host_for_container).
goose_run() {
    local image="$1" command="$2" host="$3" port="$4" db="$5" user="$6" password="$7"
    case "$command" in
        up|status) ;;
        *)
            echo "[✗] Unsupported goose migration command '$command'; expected up or status." >&2
            return 2
            ;;
    esac
    host="$(mysql_host_for_container "$host")"
    docker run --rm --add-host=host.docker.internal:host-gateway \
        -e "HOST=${host}:${port}" -e "DBNAME=${db}" \
        -e "DBUSER=${user}" -e "PASSWORD=${password}" \
        --entrypoint /app/migrate "$image" "$command"
}

# tenant_registry_key <db>
#   Prints zatca_master.tenant.tenant_key for the tenant DB. Fails if it is empty.
tenant_registry_key() {
    local db="$1" key db_sql
    validate_database_identifier "${MYSQL_MASTER_DB:-zatca_master}" || return 1
    db_sql="${db//\'/\'\'}"
    key="$(run_mysql --connect-timeout=5 -N -B "${MYSQL_MASTER_DB:-zatca_master}" -e \
        "SELECT IFNULL(tenant_key, '') FROM tenant WHERE db_name='${db_sql}' LIMIT 1;")" || key=""
    if [ -z "$key" ]; then
        echo "[✗] No tenant_key in ${MYSQL_MASTER_DB:-zatca_master}.tenant for ${db}." >&2
        return 1
    fi
    printf '%s' "$key"
}

tenant_database_exists() {
    local db="$1" db_sql count
    db_sql="${db//\'/\'\'}"
    if ! count="$(run_mysql -N -B -e \
        "SELECT COUNT(*) FROM information_schema.schemata WHERE schema_name='${db_sql}';")"; then
        return 2
    fi
    count="$(printf '%s\n' "$count" | awk 'NF { print $1; exit }')"
    case "$count" in
        1) return 0 ;;
        0) return 1 ;;
        *) return 2 ;;
    esac
}

tenant_registry_entry_exists() {
    local name="$1" db="$2" name_sql db_sql count
    name_sql="${name//\'/\'\'}"
    db_sql="${db//\'/\'\'}"
    if ! count="$(run_mysql -N -B "${MYSQL_MASTER_DB:-zatca_master}" -e \
        "SELECT COUNT(*) FROM tenant WHERE name='${name_sql}' OR db_name='${db_sql}';")"; then
        return 2
    fi
    count="$(printf '%s\n' "$count" | awk 'NF { print $1; exit }')"
    case "$count" in
        0) return 1 ;;
        1) return 0 ;;
        *) return 2 ;;
    esac
}

# require_registry_tenant_key
#   Refuses to create tenant rows unless ZATCA's zatca_master migrations are applied:
#   tenant.tenant_key must exist and the BEFORE INSERT trigger tenant_key_default must
#   fill it (zatca_integration migrations/zatca_master/00002_tenant_key.sql). Read-only:
#   deployment never runs that DDL.
require_registry_tenant_key() {
    local master="${MYSQL_MASTER_DB:-zatca_master}" has_column has_trigger
    validate_database_identifier "$master" || return 1
    has_column="$(run_mysql -N -B -e "SELECT COUNT(*) FROM information_schema.columns WHERE table_schema='${master}' AND table_name='tenant' AND column_name='tenant_key';" | awk 'NF { print $1; exit }')"
    has_trigger="$(run_mysql -N -B -e "SELECT COUNT(*) FROM information_schema.triggers WHERE trigger_schema='${master}' AND event_object_table='tenant' AND trigger_name='tenant_key_default' AND action_timing='BEFORE' AND event_manipulation='INSERT';" | awk 'NF { print $1; exit }')"
    if [ "$has_column" != "1" ] || [ "$has_trigger" != "1" ]; then
        echo "[✗] ${master}.tenant is not ready: it needs column tenant_key and trigger tenant_key_default." >&2
        echo "    Apply ZATCA's zatca_master migrations first (zatca_integration: migrations/zatca_master, goose)." >&2
        echo "    This script does not run that DDL." >&2
        return 1
    fi
}

# legacy_tenant_column_expr <columns> <column> [fallback]
#   Return a safe SQL expression for a column from the legacy registry. Older
#   installations do not have every provenance column, so the upgrade must not
#   fail merely because an optional legacy column is absent.
legacy_tenant_column_expr() {
    local columns="$1" column="$2" fallback="${3:-''}"
    if printf '%s\n' "$columns" | grep -Fxq "$column"; then
        printf 'IFNULL(t.`%s`, %s)' "$column" "$fallback"
    else
        printf '%s' "$fallback"
    fi
}

# migrate_legacy_deployment_state
#   Copy pins and verified identity from the pre-deployment_state registry
#   columns. Existing deployment-owned rows win, including an explicit empty
#   pin (which means the operator intentionally unpinned that component).
#   This makes setup and upgrade reruns safe.
migrate_legacy_deployment_state() {
    local master="${MYSQL_MASTER_DB:-zatca_master}"
    local state="${DEPLOY_STATE_DB:-deployment_state}"
    local table_count source_columns
    local name_expr
    local backend_image frontend_image
    local backend_image_ref backend_image_digest backend_channel backend_version
    local backend_commit backend_commit_short backend_workflow_run backend_workflow_run_url
    local backend_built_at backend_deployed_at backend_deployment_status backend_deployment_error
    local frontend_image_ref frontend_image_digest frontend_channel frontend_version
    local frontend_commit frontend_commit_short frontend_workflow_run frontend_workflow_run_url
    local frontend_built_at frontend_deployed_at frontend_deployment_status frontend_deployment_error

    validate_database_identifier "$master" || return 1
    validate_database_identifier "$state" || return 1

    table_count="$(run_mysql -N -B -e \
        "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema='${master}' AND table_name='tenant';")" ||
        return 1
    table_count="$(printf '%s\n' "$table_count" | awk 'NF { print $1; exit }')"
    [ "$table_count" = "1" ] || return 0

    source_columns="$(run_mysql -N -B -e \
        "SELECT column_name FROM information_schema.columns WHERE table_schema='${master}' AND table_name='tenant';")" ||
        return 1
    printf '%s\n' "$source_columns" | grep -Fxq name || return 0

    name_expr="$(legacy_tenant_column_expr "$source_columns" name "''")"
    backend_image="$(legacy_tenant_column_expr "$source_columns" backend_image "''")"
    frontend_image="$(legacy_tenant_column_expr "$source_columns" frontend_image "''")"
    backend_image_ref="$(legacy_tenant_column_expr "$source_columns" backend_image_ref "''")"
    backend_image_digest="$(legacy_tenant_column_expr "$source_columns" backend_image_digest "''")"
    backend_channel="$(legacy_tenant_column_expr "$source_columns" backend_channel "''")"
    backend_version="$(legacy_tenant_column_expr "$source_columns" backend_version "''")"
    backend_commit="$(legacy_tenant_column_expr "$source_columns" backend_commit "''")"
    backend_commit_short="$(legacy_tenant_column_expr "$source_columns" backend_commit_short "''")"
    backend_workflow_run="$(legacy_tenant_column_expr "$source_columns" backend_workflow_run "''")"
    backend_workflow_run_url="$(legacy_tenant_column_expr "$source_columns" backend_workflow_run_url "''")"
    backend_built_at="$(legacy_tenant_column_expr "$source_columns" backend_built_at "''")"
    backend_deployed_at="$(legacy_tenant_column_expr "$source_columns" backend_deployed_at "NULL")"
    backend_deployment_status="$(legacy_tenant_column_expr "$source_columns" backend_deployment_status "'unknown'")"
    backend_deployment_error="$(legacy_tenant_column_expr "$source_columns" backend_deployment_error "''")"
    frontend_image_ref="$(legacy_tenant_column_expr "$source_columns" frontend_image_ref "''")"
    frontend_image_digest="$(legacy_tenant_column_expr "$source_columns" frontend_image_digest "''")"
    frontend_channel="$(legacy_tenant_column_expr "$source_columns" frontend_channel "''")"
    frontend_version="$(legacy_tenant_column_expr "$source_columns" frontend_version "''")"
    frontend_commit="$(legacy_tenant_column_expr "$source_columns" frontend_commit "''")"
    frontend_commit_short="$(legacy_tenant_column_expr "$source_columns" frontend_commit_short "''")"
    frontend_workflow_run="$(legacy_tenant_column_expr "$source_columns" frontend_workflow_run "''")"
    frontend_workflow_run_url="$(legacy_tenant_column_expr "$source_columns" frontend_workflow_run_url "''")"
    frontend_built_at="$(legacy_tenant_column_expr "$source_columns" frontend_built_at "''")"
    frontend_deployed_at="$(legacy_tenant_column_expr "$source_columns" frontend_deployed_at "NULL")"
    frontend_deployment_status="$(legacy_tenant_column_expr "$source_columns" frontend_deployment_status "'unknown'")"
    frontend_deployment_error="$(legacy_tenant_column_expr "$source_columns" frontend_deployment_error "''")"

    # Keep the copy atomic. The first insert can add a new pin before the
    # provenance insert is parsed, so a failed migration must not leave a
    # partially migrated deployment-state database behind.
    run_mysql "$state" <<SQL
START TRANSACTION;

INSERT INTO \`${state}\`.tenant_image (name, backend_image, frontend_image)
SELECT ${name_expr}, ${backend_image}, ${frontend_image}
FROM \`${master}\`.tenant AS t
WHERE ${name_expr} <> ''
ON DUPLICATE KEY UPDATE
    name=VALUES(name);

INSERT INTO \`${state}\`.tenant_identity (
    name,
    backend_image_ref, backend_image_digest, backend_channel, backend_version,
    backend_commit, backend_commit_short, backend_workflow_run,
    backend_workflow_run_url, backend_built_at, backend_deployment_status,
    backend_deployed_at, backend_deployment_error,
    frontend_image_ref, frontend_image_digest, frontend_channel, frontend_version,
    frontend_commit, frontend_commit_short, frontend_workflow_run,
    frontend_workflow_run_url, frontend_built_at, frontend_deployment_status,
    frontend_deployed_at, frontend_deployment_error
)
SELECT
    ${name_expr},
    ${backend_image_ref}, ${backend_image_digest}, ${backend_channel}, ${backend_version},
    ${backend_commit}, ${backend_commit_short}, ${backend_workflow_run},
    ${backend_workflow_run_url}, ${backend_built_at}, ${backend_deployment_status},
    ${backend_deployed_at}, ${backend_deployment_error},
    ${frontend_image_ref}, ${frontend_image_digest}, ${frontend_channel}, ${frontend_version},
    ${frontend_commit}, ${frontend_commit_short}, ${frontend_workflow_run},
    ${frontend_workflow_run_url}, ${frontend_built_at}, ${frontend_deployment_status},
    ${frontend_deployed_at}, ${frontend_deployment_error}
FROM \`${master}\`.tenant AS t
WHERE ${name_expr} <> ''
ON DUPLICATE KEY UPDATE
    name=VALUES(name);

COMMIT;
SQL
}

# ensure_deployment_state_schema
#   Creates the deployment-owned database and its tables if they are missing. These
#   are the only tables this repo creates; zatca_master and tenant DBs are never
#   altered here. Pins go in tenant_image, the verified identity of what runs in
#   tenant_identity (read by status and by rollback), and the deploy log in
#   tenant_deployment_audit.
ensure_deployment_state_schema() {
    validate_database_identifier "${DEPLOY_STATE_DB:-deployment_state}" || return 1
    run_mysql <<SQL
CREATE DATABASE IF NOT EXISTS \`${DEPLOY_STATE_DB}\` CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
CREATE TABLE IF NOT EXISTS \`${DEPLOY_STATE_DB}\`.tenant_image (
    name           VARCHAR(100) NOT NULL PRIMARY KEY COMMENT 'Tenant name, as in zatca_master.tenant.name',
    backend_image  VARCHAR(255) NOT NULL DEFAULT '' COMMENT 'Per-tenant override (empty = use global latest)',
    frontend_image VARCHAR(255) NOT NULL DEFAULT '' COMMENT 'Per-tenant override (empty = use global latest)',
    updated_at     TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP
) ENGINE=InnoDB;
CREATE TABLE IF NOT EXISTS \`${DEPLOY_STATE_DB}\`.tenant_identity (
    name                      VARCHAR(100) NOT NULL PRIMARY KEY COMMENT 'Tenant name, as in zatca_master.tenant.name',
    backend_image_ref         VARCHAR(512) NOT NULL DEFAULT '',
    backend_image_digest      VARCHAR(255) NOT NULL DEFAULT '',
    backend_channel           VARCHAR(64)  NOT NULL DEFAULT '',
    backend_version           VARCHAR(128) NOT NULL DEFAULT '',
    backend_commit            VARCHAR(128) NOT NULL DEFAULT '',
    backend_commit_short      VARCHAR(32)  NOT NULL DEFAULT '',
    backend_workflow_run      VARCHAR(128) NOT NULL DEFAULT '',
    backend_workflow_run_url  VARCHAR(512) NOT NULL DEFAULT '',
    backend_built_at          VARCHAR(64)  NOT NULL DEFAULT '',
    backend_deployment_status VARCHAR(32)  NOT NULL DEFAULT 'unknown',
    backend_deployed_at       TIMESTAMP NULL DEFAULT NULL,
    frontend_image_ref         VARCHAR(512) NOT NULL DEFAULT '',
    frontend_image_digest      VARCHAR(255) NOT NULL DEFAULT '',
    frontend_channel           VARCHAR(64)  NOT NULL DEFAULT '',
    frontend_version           VARCHAR(128) NOT NULL DEFAULT '',
    frontend_commit            VARCHAR(128) NOT NULL DEFAULT '',
    frontend_commit_short      VARCHAR(32)  NOT NULL DEFAULT '',
    frontend_workflow_run      VARCHAR(128) NOT NULL DEFAULT '',
    frontend_workflow_run_url  VARCHAR(512) NOT NULL DEFAULT '',
    frontend_built_at          VARCHAR(64)  NOT NULL DEFAULT '',
    frontend_deployment_status VARCHAR(32)  NOT NULL DEFAULT 'unknown',
    frontend_deployed_at       TIMESTAMP NULL DEFAULT NULL,
    backend_deployment_error   TEXT NULL,
    frontend_deployment_error  TEXT NULL
) ENGINE=InnoDB;
CREATE TABLE IF NOT EXISTS \`${DEPLOY_STATE_DB}\`.tenant_deployment_audit (
    id BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY,
    tenant_name VARCHAR(100) NOT NULL,
    app_type VARCHAR(16) NOT NULL,
    requested_image_ref VARCHAR(512) NOT NULL DEFAULT '',
    resolved_image_ref VARCHAR(512) NOT NULL DEFAULT '',
    image_digest VARCHAR(255) NOT NULL DEFAULT '',
    channel VARCHAR(64) NOT NULL DEFAULT '',
    semantic_version VARCHAR(128) NOT NULL DEFAULT '',
    commit_sha VARCHAR(128) NOT NULL DEFAULT '',
    commit_short VARCHAR(32) NOT NULL DEFAULT '',
    workflow_run VARCHAR(128) NOT NULL DEFAULT '',
    workflow_run_url VARCHAR(512) NOT NULL DEFAULT '',
    built_at VARCHAR(64) NOT NULL DEFAULT '',
    previous_image_ref VARCHAR(512) NOT NULL DEFAULT '',
    previous_image_digest VARCHAR(255) NOT NULL DEFAULT '',
    backup_id VARCHAR(255) NOT NULL DEFAULT '',
    backup_db_artifact VARCHAR(512) NOT NULL DEFAULT '',
    status VARCHAR(32) NOT NULL,
    error_message TEXT NULL,
    started_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
    completed_at TIMESTAMP NULL DEFAULT NULL,
    INDEX idx_tenant_deployment_audit_tenant (tenant_name, started_at),
    INDEX idx_tenant_deployment_audit_status (status, started_at)
) ENGINE=InnoDB;
SQL
    migrate_legacy_deployment_state
}

# verified_tenant_db_backup <tenant> [backup-dir]
#   Prints "<backup-id>\t<db-artifact>\t<meta-file>" for the newest verified
#   backup containing a readable tenant SQL dump. A verified files-only set is
#   deliberately not sufficient for migration safety.
verified_tenant_db_backup() {
    local tenant="$1" backup_dir="${2:-${BACKUP_DIR:-/opt/tenant-backups}}"
    local meta manifest_tenant verified db db_path backup_id
    while IFS= read -r meta; do
        [ -n "$meta" ] || continue
        manifest_tenant="$(backup_meta_field "$meta" tenant || true)"
        [ "$manifest_tenant" = "$tenant" ] || continue
        verified="$(backup_meta_field "$meta" verified || true)"
        [ "$verified" = "true" ] || continue
        db="$(backup_meta_field "$meta" db_artifact || true)"
        [ -n "$db" ] || continue
        db_path="$backup_dir/$db"
        verify_gzip_artifact "$db_path" || continue
        backup_id="$(backup_meta_field "$meta" id || true)"
        [ -n "$backup_id" ] || backup_id="$(basename "$meta" .meta.json)"
        printf '%s\t%s\t%s\n' "$backup_id" "$db_path" "$meta"
        return 0
    done < <(find "$backup_dir" -maxdepth 1 -type f -name "${tenant}_*.meta.json" 2>/dev/null | sort -r)
    return 1
}

# create_verified_tenant_db_backup <tenant> <config-file>
#   Creates and verifies an automatic backup, then returns its durable identity.
create_verified_tenant_db_backup() {
    local tenant="$1" config_file="$2"
    local backup_dir="${BACKUP_DIR:-/opt/tenant-backups}"
    bash "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/backup-tenant.sh" \
        "$tenant" --origin auto --owner deployment --require-verified --no-prune \
        --config "$config_file" >/dev/null || return 1
    verified_tenant_db_backup "$tenant" "$backup_dir"
}
