#!/usr/bin/env bash
# =============================================================================
# logs-zatca-daemon.sh — Read-only, secret-redacted ZATCA daemon log viewer.
# =============================================================================
# Usage:
#   bash scripts/logs-zatca-daemon.sh [options]
#
# Options:
#   --config <file>      Config file path (default: <repo>/config.env)
#   --env-file <file>    Alias for --config
#   --tail <N>           Recent log lines to fetch (1..5000, default: 200)
#   --since <window>     Relative duration (e.g. 30m, 1h, 1d) or RFC3339 time
#   --grep <text>        Case-insensitive fixed-string filter (post-redaction)
#   -t, --timestamps     Include Docker log timestamps
#   --with-health        Print container status and redacted /healthz summary
#   -f, --follow         Stream new log lines (CLI use)
#   -h, --help           Show this help
# =============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/lib.sh"
deployment_init_logging

CONFIG_FILE="${CONFIG_FILE:-${REPO_DIR}/config.env}"
EXPLICIT_CONFIG=false
TAIL_LINES="200"
SINCE=""
GREP_PATTERN=""
TIMESTAMPS=false
WITH_HEALTH=false
FOLLOW=false

usage() {
    sed -n '2,18p' "$0"
}

error() {
    deployment_log ERROR "logs-zatca-daemon: $*"
    echo "[x] $*" >&2
}

fail() {
    error "$*"
    exit 1
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --config|--env-file)
            [ "$#" -ge 2 ] || fail "$1 requires a path"
            CONFIG_FILE="$2"
            EXPLICIT_CONFIG=true
            shift 2
            ;;
        --config=*|--env-file=*)
            CONFIG_FILE="${1#*=}"
            [ -n "$CONFIG_FILE" ] || fail "${1%%=*} requires a path"
            EXPLICIT_CONFIG=true
            shift
            ;;
        --tail|-n)
            [ "$#" -ge 2 ] || fail "$1 requires a line count (1..5000)"
            TAIL_LINES="$2"
            shift 2
            ;;
        --tail=*)
            TAIL_LINES="${1#*=}"
            shift
            ;;
        --since)
            [ "$#" -ge 2 ] || fail "--since requires a duration or RFC3339 timestamp"
            SINCE="$2"
            shift 2
            ;;
        --since=*)
            SINCE="${1#*=}"
            shift
            ;;
        --grep)
            [ "$#" -ge 2 ] || fail "--grep requires a search string"
            GREP_PATTERN="$2"
            shift 2
            ;;
        --grep=*)
            GREP_PATTERN="${1#*=}"
            shift
            ;;
        -t|--timestamps)
            TIMESTAMPS=true
            shift
            ;;
        --with-health)
            WITH_HEALTH=true
            shift
            ;;
        -f|--follow)
            FOLLOW=true
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            fail "Unknown option: $1"
            ;;
    esac
done

if ! [[ "$TAIL_LINES" =~ ^[0-9]{1,5}$ ]] || [ "$TAIL_LINES" -lt 1 ] || [ "$TAIL_LINES" -gt 5000 ]; then
    fail "--tail must be an integer between 1 and 5000"
fi

DOCKER_SINCE=""
if [ -n "$SINCE" ]; then
    if [ "${#SINCE}" -gt 64 ]; then
        fail "--since value is too long"
    fi
    if [[ "$SINCE" =~ ^([0-9]+[smhd])+$ ]] && [[ "$SINCE" =~ [1-9] ]]; then
        # Docker's Go duration parser accepts h/m/s; convert day units (Nd) to hours.
        rem="$SINCE"
        DOCKER_SINCE=""
        while [[ "$rem" =~ ^([0-9]+)([smhd])(.*)$ ]]; do
            num="${BASH_REMATCH[1]}"
            unit="${BASH_REMATCH[2]}"
            rem="${BASH_REMATCH[3]}"
            if [ "$unit" = "d" ]; then
                DOCKER_SINCE+="$((10#$num * 24))h"
            else
                DOCKER_SINCE+="${num}${unit}"
            fi
        done
    elif [[ "$SINCE" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}(T[0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]{1,9})?(Z|[+-][0-9]{2}:[0-9]{2}))?$ ]]; then
        DOCKER_SINCE="$SINCE"
    else
        fail "--since must be a relative duration (e.g. 30m, 1h, 1d) or RFC3339 timestamp"
    fi
fi

if [ -n "$GREP_PATTERN" ]; then
    if [ "${#GREP_PATTERN}" -gt 200 ]; then
        fail "--grep pattern must be 200 characters or fewer"
    fi
    if [[ "$GREP_PATTERN" == *$'\n'* || "$GREP_PATTERN" == *$'\r'* ]]; then
        fail "--grep pattern must not contain newlines"
    fi
fi

if $EXPLICIT_CONFIG; then
    [ -f "$CONFIG_FILE" ] || fail "Config file not found: $CONFIG_FILE"
fi

if [ -f "$CONFIG_FILE" ]; then
    # shellcheck disable=SC1090
    set -a
    source <(tr -d '\r' < "$CONFIG_FILE")
    set +a
fi

CONTAINER="${ZATCA_DAEMON_CONTAINER:-zatca-daemon}"
if ! [[ "$CONTAINER" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]{0,127}$ ]]; then
    fail "Invalid ZATCA_DAEMON_CONTAINER name: $CONTAINER"
fi

command -v docker >/dev/null 2>&1 || fail "docker is required to read ZATCA daemon logs"

# Collect secret env variables without ever placing values in process argv.
SECRET_ENV_KEYS=(
    ZATCA_MONITOR_PASSWORD
    NATS_PASSWORD
    ZATCA_DB_PASSWORD
    ZATCA_ADMIN_DB_PASSWORD
    ZATCA_ENCRYPT_KEY
    ZATCA_SMTP_PASSWORD
    OPENOBSERVE_TENANT_OTLP_TOKEN
    OTEL_EXPORTER_OTLP_HEADERS
    ZATCA_OTEL_EXPORTER_OTLP_HEADERS
    ZATCA_METRICS_TOKEN
    METRICS_TOKEN
)

for _k in "${SECRET_ENV_KEYS[@]}"; do
    if [ -n "${!_k:-}" ]; then
        export "${_k}=${!_k}"
    fi
done

_DERIVED_MONITOR_BASIC=""
if [ -n "${ZATCA_MONITOR_PASSWORD:-}" ] && command -v base64 >/dev/null 2>&1; then
    _DERIVED_MONITOR_BASIC="$(printf 'health:%s' "${ZATCA_MONITOR_PASSWORD}" | base64 | tr -d '\r\n')"
fi
_DERIVED_OTLP_BASIC=""
if [ -n "${OPENOBSERVE_TENANT_OTLP_TOKEN:-}" ] && command -v base64 >/dev/null 2>&1; then
    _DERIVED_OTLP_BASIC="$(printf 'ifritah-tenant:%s' "${OPENOBSERVE_TENANT_OTLP_TOKEN}" | base64 | tr -d '\r\n')"
fi
export _DERIVED_MONITOR_BASIC _DERIVED_OTLP_BASIC

redact_stream() {
    local apply_grep="${1:-0}"
    if command -v python3 >/dev/null 2>&1; then
        _ZATCA_LOGS_APPLY_GREP="$apply_grep" \
        _ZATCA_LOGS_GREP_TEXT="$GREP_PATTERN" \
        python3 -u -c '
import os
import re
import sys

keys = [
    "ZATCA_MONITOR_PASSWORD",
    "NATS_PASSWORD",
    "ZATCA_DB_PASSWORD",
    "ZATCA_ADMIN_DB_PASSWORD",
    "ZATCA_ENCRYPT_KEY",
    "ZATCA_SMTP_PASSWORD",
    "OPENOBSERVE_TENANT_OTLP_TOKEN",
    "OTEL_EXPORTER_OTLP_HEADERS",
    "ZATCA_OTEL_EXPORTER_OTLP_HEADERS",
    "ZATCA_METRICS_TOKEN",
    "METRICS_TOKEN",
    "_DERIVED_MONITOR_BASIC",
    "_DERIVED_OTLP_BASIC",
]
secrets = sorted({os.environ.get(k, "") for k in keys if os.environ.get(k, "")}, key=len, reverse=True)
jwt_re = re.compile(r"eyJ[A-Za-z0-9_-]{8,}\.eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}")
auth_re = re.compile(r"(?i)\b(bearer|basic)\s+[A-Za-z0-9._~+/=-]{8,}")
uri_re = re.compile(r"([a-z][a-z0-9+.-]*://[^/:\s\"'\'']+:)[^@\s\"'\'']+(@)")
tcp_re = re.compile(r"([^/:\s\"'\'']+:)[^@\s\"'\'']+(@tcp\()")

apply_grep = os.environ.get("_ZATCA_LOGS_APPLY_GREP") == "1"
needle = os.environ.get("_ZATCA_LOGS_GREP_TEXT", "").lower()

for line in sys.stdin:
    for secret in secrets:
        if secret in line:
            line = line.replace(secret, "[REDACTED]")
    line = jwt_re.sub("[REDACTED_JWT]", line)
    line = auth_re.sub(r"\1 [REDACTED]", line)
    line = uri_re.sub(r"\1[REDACTED]\2", line)
    line = tcp_re.sub(r"\1[REDACTED]\2", line)
    if apply_grep and needle and needle not in line.lower():
        continue
    sys.stdout.write(line)
    sys.stdout.flush()
'
        return $?
    fi

    # Pure-Bash fallback when python3 is unavailable (literal replacement only).
    local -a secrets=()
    local k val s line grep_lower
    for k in "${SECRET_ENV_KEYS[@]}" _DERIVED_MONITOR_BASIC _DERIVED_OTLP_BASIC; do
        val="${!k:-}"
        [ -n "$val" ] && secrets+=("$val")
    done
    grep_lower="${GREP_PATTERN,,}"
    while IFS= read -r line || [ -n "$line" ]; do
        for s in "${secrets[@]}"; do
            line="${line//"$s"/[REDACTED]}"
        done
        if [ "$apply_grep" = "1" ] && [ -n "$grep_lower" ]; then
            [[ "${line,,}" == *"$grep_lower"* ]] || continue
        fi
        printf '%s\n' "$line"
    done
}

if ! docker inspect --type container "$CONTAINER" >/dev/null 2>&1; then
    fail "ZATCA daemon container '${CONTAINER}' was not found. Start it with 'deployctl setup zatca-daemon' or check ZATCA_DAEMON_CONTAINER."
fi

if $WITH_HEALTH; then
    echo "=== ZATCA daemon status (${CONTAINER}) ==="
    state_line="$(docker inspect --format 'state={{.State.Status}} health={{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}} restarts={{.RestartCount}} started_at={{.State.StartedAt}} image={{.Config.Image}}' "$CONTAINER" 2>&1 || true)"
    printf '%s\n' "$state_line" | redact_stream 0

    monitor_host="${ZATCA_NATS_MONITOR_HOST:-127.0.0.1}"
    monitor_port="${ZATCA_NATS_MONITOR_PORT:-8222}"
    if ! [[ "$monitor_port" =~ ^[0-9]{1,5}$ ]] || [ "$monitor_port" -lt 1 ] || [ "$monitor_port" -gt 65535 ]; then
        echo "healthz: skipped (invalid ZATCA_NATS_MONITOR_PORT)"
    elif [ -z "${ZATCA_MONITOR_PASSWORD:-}" ]; then
        echo "healthz: skipped (ZATCA_MONITOR_PASSWORD not configured)"
    elif ! command -v curl >/dev/null 2>&1; then
        echo "healthz: skipped (curl not installed)"
    else
        auth_cfg=""
        if [ -n "$_DERIVED_MONITOR_BASIC" ]; then
            auth_cfg="header = \"Authorization: Basic ${_DERIVED_MONITOR_BASIC}\""
        else
            esc_pass="${ZATCA_MONITOR_PASSWORD//\\/\\\\}"
            esc_pass="${esc_pass//\"/\\\"}"
            auth_cfg="user = \"health:${esc_pass}\""
        fi
        raw_healthz="$(curl --config - 2>&1 <<CURL_CFG || true
url = "http://${monitor_host}:${monitor_port}/healthz"
${auth_cfg}
silent
show-error
connect-timeout = 3
max-time = 5
write-out = "\n__HTTP_CODE__=%{http_code}\n"
CURL_CFG
)"
        http_code="$(printf '%s\n' "$raw_healthz" | sed -n 's/^__HTTP_CODE__=//p' | tail -n 1)"
        health_body="$(printf '%s\n' "$raw_healthz" | sed '/^__HTTP_CODE__=/d' | redact_stream 0 | tr '\r\n' ' ' | cut -c1-512)"
        if [ -n "$http_code" ] && [ "$http_code" != "000" ]; then
            printf 'healthz: http=%s %s\n' "$http_code" "$health_body"
        else
            printf 'healthz: unreachable (%s)\n' "${health_body:-connection failed}"
        fi
    fi
    echo "=== ZATCA daemon logs (${CONTAINER}) ==="
fi

docker_args=(--tail "$TAIL_LINES")
[ -n "$DOCKER_SINCE" ] && docker_args+=(--since "$DOCKER_SINCE")
$TIMESTAMPS && docker_args+=(-t)
$FOLLOW && docker_args+=(-f)

deployment_log INFO "streaming ZATCA daemon logs container=${CONTAINER} tail=${TAIL_LINES}"
docker logs "${docker_args[@]}" "$CONTAINER" 2>&1 | redact_stream 1
