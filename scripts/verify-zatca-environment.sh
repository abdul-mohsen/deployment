#!/usr/bin/env bash
set -euo pipefail

readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly REPO_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
readonly SETUP_SCRIPT="${SCRIPT_DIR}/setup-zatca-daemon.sh"
readonly HEALTH_SCRIPT="${SCRIPT_DIR}/health-zatca-daemon.sh"

ARG_CONFIG_FILE="${REPO_DIR}/config.env"
ARG_EXPLICIT_CONFIG=false
ARG_INSTALL_ENV=""
ARG_VERBOSE=false
ARG_DB_ONLY=false
ARG_NATS_ONLY=false
ARG_TENANT_DBS=()
ARG_TENANTS=()

SECRETS_FILE=""
SHADOWED_PASSWORDS_FILE=""
SHADOWED_NATS_PASSWORDS_FILE=""
DEPLOY_ADMIN_CREDS_FILE=""
HOST_MYSQL_ERR_FILE=""
STAGE1_ERR_FILE=""
COMPOSE_ERR_FILE=""
DATABASE_DIAGNOSTIC_FILE=""
HEALTH_DIAGNOSTIC_FILE=""
LOGS_CAPTURE_FILE=""
DEPLOYED_ENV_JSON_FILE=""

cleanup_diagnostics() {
    local f
    for f in \
        "$SECRETS_FILE" \
        "$SHADOWED_PASSWORDS_FILE" \
        "$SHADOWED_NATS_PASSWORDS_FILE" \
        "$DEPLOY_ADMIN_CREDS_FILE" \
        "$HOST_MYSQL_ERR_FILE" \
        "$STAGE1_ERR_FILE" \
        "$COMPOSE_ERR_FILE" \
        "$DATABASE_DIAGNOSTIC_FILE" \
        "$HEALTH_DIAGNOSTIC_FILE" \
        "$LOGS_CAPTURE_FILE" \
        "$DEPLOYED_ENV_JSON_FILE"; do
        [ -z "$f" ] || rm -f -- "$f"
    done
}
trap cleanup_diagnostics EXIT

usage() {
    cat <<'USAGE'
Usage: scripts/verify-zatca-environment.sh [OPTIONS]

Run a read-only, verbose, start-to-finish verification of the ZATCA deployment
configuration, host readiness, Compose resolution, running daemon parity,
direct host-Bash and Docker database access, direct NATS client connectivity
and JetStream stream verification, live readiness/JetStream monitor health,
and Dokku tenant wiring.

Options:
  --env-file PATH, --config PATH  Select a specific config.env file
                                  (also accepts --env-file=PATH / --config=PATH;
                                  default: <repo>/config.env; never falls back to .env)
  --install-env PATH              Explicit install.env path for drift comparison
                                  (also accepts --install-env=PATH;
                                  default: sibling install.env next to config.env, if present)
  --db-only                       Run direct host-Bash MySQL verification only
                                  (zero Docker calls; checks credentials, plaintext TCP,
                                  socket fallback, shadowed duplicate lines, grants, and
                                  non-secret mysql.user metadata)
  --nats-only                     Run direct NATS verification (no MySQL, Compose, or
                                  /healthz calls): checks host-to-NATS TCP/TLS handshake,
                                  NATS_USER/NATS_PASSWORD auth, PING/PONG, read-only
                                  JetStream ZATCA stream query, shadowed duplicate
                                  NATS_PASSWORD, optional --tenant-db responder probes,
                                  and—when Docker is reachable—the live deployed NATS
                                  server container and running Dokku *-backend containers'
                                  live runtime env, /etc/hosts, and container-to-NATS path
  --tenant-db DB_NAME             Verify a live ZATCA onboarding responder on
                                  control.zatca.onboard.<DB_NAME>.* using a side-effect-free
                                  validation probe (repeatable; also --tenant-db=DB_NAME)
  --tenant NAME                   Limit Stage 6 Dokku wiring and deployed container checks
                                  to the named tenant(s) (repeatable; accepts NAME or
                                  NAME-backend; also --tenant=NAME)
  --verbose, -v                   Include full non-secret mapped daemon env table,
                                  matching drift details, grant lines, and deeper logs
  -h, --help                      Show this help

Exit codes:
  0  All required verification checks passed (OVERALL PASS)
  1  One or more runtime, image, database, NATS, or health checks failed or remain unverified
  2  Invocation error, unreadable/unparseable config, or blocking configuration error
USAGE
}

config_error() {
    printf 'FAIL | configuration | %s\n' "$1" >&2
    exit 2
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --env-file|--config)
            [ "$#" -ge 2 ] || config_error "$1 requires a path"
            [ -n "$2" ] || config_error "$1 requires a path"
            ARG_CONFIG_FILE="$2"
            ARG_EXPLICIT_CONFIG=true
            shift 2
            ;;
        --env-file=*|--config=*)
            arg_val="${1#*=}"
            [ -n "$arg_val" ] || config_error "${1%%=*} requires a path"
            ARG_CONFIG_FILE="$arg_val"
            ARG_EXPLICIT_CONFIG=true
            shift
            ;;
        --install-env)
            [ "$#" -ge 2 ] || config_error "--install-env requires a path"
            [ -n "$2" ] || config_error "--install-env requires a path"
            ARG_INSTALL_ENV="$2"
            shift 2
            ;;
        --install-env=*)
            arg_val="${1#*=}"
            [ -n "$arg_val" ] || config_error "--install-env requires a path"
            ARG_INSTALL_ENV="$arg_val"
            shift
            ;;
        --db-only)
            ARG_DB_ONLY=true
            shift
            ;;
        --nats-only)
            ARG_NATS_ONLY=true
            shift
            ;;
        --tenant-db)
            [ "$#" -ge 2 ] || config_error "--tenant-db requires a database name"
            [ -n "$2" ] || config_error "--tenant-db requires a database name"
            [[ "$2" =~ ^[A-Za-z0-9_]{1,64}$ ]] || config_error "--tenant-db must be a valid MySQL database identifier (1-64 ASCII letters, digits, or underscores)"
            ARG_TENANT_DBS+=("$2")
            shift 2
            ;;
        --tenant-db=*)
            arg_val="${1#*=}"
            [ -n "$arg_val" ] || config_error "--tenant-db requires a database name"
            [[ "$arg_val" =~ ^[A-Za-z0-9_]{1,64}$ ]] || config_error "--tenant-db must be a valid MySQL database identifier (1-64 ASCII letters, digits, or underscores)"
            ARG_TENANT_DBS+=("$arg_val")
            shift
            ;;
        --tenant)
            [ "$#" -ge 2 ] || config_error "--tenant requires a tenant name"
            [ -n "$2" ] || config_error "--tenant requires a tenant name"
            [[ "$2" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,62}$ ]] || config_error "--tenant must be a valid tenant name (1-63 ASCII letters, digits, dots, underscores, or hyphens)"
            ARG_TENANTS+=("$2")
            shift 2
            ;;
        --tenant=*)
            arg_val="${1#*=}"
            [ -n "$arg_val" ] || config_error "--tenant requires a tenant name"
            [[ "$arg_val" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,62}$ ]] || config_error "--tenant must be a valid tenant name (1-63 ASCII letters, digits, dots, underscores, or hyphens)"
            ARG_TENANTS+=("$arg_val")
            shift
            ;;
        --verbose|-v)
            ARG_VERBOSE=true
            shift
            ;;
        --help|-h)
            usage
            exit 0
            ;;
        *)
            config_error "unknown invocation option"
            ;;
    esac
done

if [ "$ARG_DB_ONLY" = true ] && [ "$ARG_NATS_ONLY" = true ]; then
    config_error "--db-only and --nats-only cannot be combined"
fi
if [ "$ARG_DB_ONLY" = true ] && [ "${#ARG_TENANT_DBS[@]}" -gt 0 ]; then
    config_error "--tenant-db cannot be combined with --db-only"
fi
if [ "$ARG_DB_ONLY" = true ] && [ "${#ARG_TENANTS[@]}" -gt 0 ]; then
    config_error "--tenant cannot be combined with --db-only"
fi

if [ "$ARG_EXPLICIT_CONFIG" = true ] && [[ "$ARG_CONFIG_FILE" != /* ]]; then
    ARG_CONFIG_FILE="${PWD}/${ARG_CONFIG_FILE}"
fi
if [ -n "$ARG_INSTALL_ENV" ] && [[ "$ARG_INSTALL_ENV" != /* ]]; then
    ARG_INSTALL_ENV="${PWD}/${ARG_INSTALL_ENV}"
fi

[ -f "$ARG_CONFIG_FILE" ] || config_error "selected configuration file does not exist"
[ -r "$ARG_CONFIG_FILE" ] || config_error "selected configuration file is not readable"
if [ -n "$ARG_INSTALL_ENV" ] && [ ! -r "$ARG_INSTALL_ENV" ]; then
    config_error "explicit --install-env file is not readable"
fi

readonly SELECTED_CONFIG_FILE="$ARG_CONFIG_FILE"
readonly SELECTED_CONFIG_DIR="$(cd "$(dirname "$SELECTED_CONFIG_FILE")" && pwd)"
readonly EXPLICIT_CONFIG="$ARG_EXPLICIT_CONFIG"
readonly EXPLICIT_INSTALL_ENV="$ARG_INSTALL_ENV"
readonly VERBOSE="$ARG_VERBOSE"
readonly DB_ONLY="$ARG_DB_ONLY"
readonly NATS_ONLY="$ARG_NATS_ONLY"

set +e
set -a
# shellcheck disable=SC1090
source "$SELECTED_CONFIG_FILE" >/dev/null 2>&1
source_status=$?
set +a
set +x
set -euo pipefail

CONFIG_FILE="$SELECTED_CONFIG_FILE"
[ "$source_status" -eq 0 ] || config_error "selected configuration file could not be loaded"

VERIFICATION_OK=true
CONFIG_BLOCKED=false
PASS_COUNT=0
WARN_COUNT=0
FAIL_COUNT=0
NOT_VERIFIED_COUNT=0
NEXT_STEPS=()

HAS_DOCKER=false
HAS_PYTHON=false
HAS_CURL=false
HAS_MYSQL_CLIENT=false
command -v docker >/dev/null 2>&1 && HAS_DOCKER=true
command -v python3 >/dev/null 2>&1 && HAS_PYTHON=true
command -v curl >/dev/null 2>&1 && HAS_CURL=true
command -v mysql >/dev/null 2>&1 && HAS_MYSQL_CLIENT=true

add_next_step() {
    local step="$1" existing
    [ -n "$step" ] || return 0
    for existing in "${NEXT_STEPS[@]+"${NEXT_STEPS[@]}"}"; do
        [ "$existing" = "$step" ] && return 0
    done
    NEXT_STEPS+=("$step")
}

emit_stage() {
    printf '\n=== %s ===\n' "$1"
}

emit_pass() {
    PASS_COUNT=$((PASS_COUNT + 1))
    printf 'PASS | %s | %s\n' "$1" "$2"
}

emit_info() {
    printf 'INFO | %s | %s\n' "$1" "$2"
}

emit_warn() {
    WARN_COUNT=$((WARN_COUNT + 1))
    printf 'WARN | %s | %s\n' "$1" "$2"
}

emit_hint() {
    printf 'HINT | %s | %s\n' "$1" "$2"
}

mark_failure() {
    local status="$1" check="$2" message="$3"
    printf '%s | %s | %s\n' "$status" "$check" "$message"
    VERIFICATION_OK=false
    if [ "$status" = "FAIL" ]; then
        FAIL_COUNT=$((FAIL_COUNT + 1))
    else
        NOT_VERIFIED_COUNT=$((NOT_VERIFIED_COUNT + 1))
    fi
}

# Build a private, mode-600 secrets inventory so every helper can scrub secret
# literals before printing diagnostics, errors, or bounded container logs.
init_secrets_file() {
    SECRETS_FILE="$(mktemp 2>/dev/null || true)"
    [ -n "$SECRETS_FILE" ] || return 0
    chmod 600 "$SECRETS_FILE" 2>/dev/null || true
    [ "$HAS_PYTHON" = true ] || return 0

    local install_candidate=""
    if [ -n "$EXPLICIT_INSTALL_ENV" ]; then
        install_candidate="$EXPLICIT_INSTALL_ENV"
    elif [ -r "${SELECTED_CONFIG_DIR}/install.env" ]; then
        install_candidate="${SELECTED_CONFIG_DIR}/install.env"
    fi
    local dotenv_candidate=""
    if [ -r "${SELECTED_CONFIG_DIR}/.env" ]; then
        dotenv_candidate="${SELECTED_CONFIG_DIR}/.env"
    fi

    python3 - "$SECRETS_FILE" "$SELECTED_CONFIG_FILE" "$install_candidate" "$dotenv_candidate" <<'PY' 2>/dev/null || true
import base64
import os
import re
import sys

out_path, cfg_path, install_path, dotenv_path = sys.argv[1:5]
secret_key_re = re.compile(
    r"(?:PASS|PASSWORD|PASSWD|SECRET|TOKEN|ENCRYPT_KEY|PRIVATE_KEY|API_KEY|AUTH_KEY|OTLP_HEADERS)",
    re.IGNORECASE,
)
known_secret_keys = {
    "ZATCA_DB_PASSWORD",
    "ZATCA_ADMIN_DB_PASSWORD",
    "ZATCA_ENCRYPT_KEY",
    "ZATCA_MONITOR_PASSWORD",
    "NATS_PASSWORD",
    "ZATCA_SMTP_PASSWORD",
    "MYSQL_ROOT_PASSWORD",
    "MYSQL_ADMIN_PASSWORD",
    "WEBHOOK_SECRET",
    "OPENOBSERVE_TENANT_OTLP_TOKEN",
    "OTEL_EXPORTER_OTLP_HEADERS",
    "ZATCA_OTEL_EXPORTER_OTLP_HEADERS",
    "METRICS_TOKEN",
    "DB_PASS",
    "ADMIN_DB_PASS",
    "ENCRYPT_KEY",
    "MONITOR_PASS",
    "SMTP_PASS",
    "PASSWORD",
    "JWT_SECERT_KEY",
    "JWT_SECRET_KEY",
    "SESSION_SECRET",
}

secrets = set()

def add_val(v, key=""):
    if not isinstance(v, str):
        return
    s = v.strip()
    if len(s) >= 4:
        secrets.add(s)
        if key == "OPENOBSERVE_TENANT_OTLP_TOKEN":
            encoded = base64.b64encode(("ifritah-tenant:" + s).encode("utf-8")).decode("ascii")
            secrets.add(encoded)
            secrets.add("Authorization=Basic " + encoded)

for k, v in os.environ.items():
    if k in known_secret_keys or secret_key_re.search(k):
        add_val(v, k)

def parse_env_file(path):
    if not path or not os.path.isfile(path):
        return
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as fh:
            for raw_line in fh:
                line = raw_line.strip()
                if not line or line.startswith("#"):
                    continue
                if line.startswith("export "):
                    line = line[7:].strip()
                if "=" not in line:
                    continue
                k, v = line.split("=", 1)
                k = k.strip()
                if k in known_secret_keys or secret_key_re.search(k):
                    add_val(v, k)
                    if len(v) >= 2 and v[0] == v[-1] and v[0] in ("'", '"'):
                        add_val(v[1:-1], k)
    except OSError:
        pass

for p in (cfg_path, install_path, dotenv_path):
    parse_env_file(p)

with open(out_path, "w", encoding="utf-8") as fh:
    for item in sorted(secrets, key=len, reverse=True):
        fh.write(item.replace("\n", "") + "\n")
PY
}

append_running_env_secrets() {
    local running_json="$1" py_code=""
    [ -n "$SECRETS_FILE" ] && [ "$HAS_PYTHON" = true ] && [ -n "$running_json" ] || return 0
    IFS= read -r -d '' py_code <<'PY' || true
import json
import re
import sys

secrets_path = sys.argv[1]
known_secret_keys = {
    "OTEL_EXPORTER_OTLP_HEADERS",
    "ZATCA_OTEL_EXPORTER_OTLP_HEADERS",
}
secret_key_re = re.compile(
    r"(?:PASS|PASSWORD|PASSWD|SECRET|TOKEN|ENCRYPT_KEY|PRIVATE_KEY|API_KEY|AUTH_KEY|OTLP_HEADERS)",
    re.IGNORECASE,
)
try:
    items = json.load(sys.stdin)
except Exception:
    raise SystemExit(0)
if not isinstance(items, list):
    raise SystemExit(0)

existing = set()
try:
    with open(secrets_path, "r", encoding="utf-8", errors="replace") as fh:
        for line in fh:
            s = line.rstrip("\n")
            if s:
                existing.add(s)
except OSError:
    pass

for item in items:
    if not isinstance(item, str) or "=" not in item:
        continue
    k, v = item.split("=", 1)
    if (k in known_secret_keys or secret_key_re.search(k)) and len(v.strip()) >= 4:
        existing.add(v.strip())

with open(secrets_path, "w", encoding="utf-8") as fh:
    for s in sorted(existing, key=len, reverse=True):
        fh.write(s.replace("\n", "") + "\n")
PY
    printf '%s' "$running_json" | python3 -c "$py_code" "$SECRETS_FILE" 2>/dev/null || true
}

redact_stdin() {
    local py_code=""
    if [ "$HAS_PYTHON" != true ]; then
        printf '[diagnostics redacted; python3 unavailable]\n'
        return 0
    fi
    IFS= read -r -d '' py_code <<'PY' || true
import re
import sys

secrets_path = sys.argv[1]
secrets = []
if secrets_path:
    try:
        with open(secrets_path, "r", encoding="utf-8", errors="replace") as fh:
            secrets = [line.rstrip("\n") for line in fh if len(line.rstrip("\n")) >= 4]
    except OSError:
        secrets = []
secrets.sort(key=len, reverse=True)

text = sys.stdin.read()
for s in secrets:
    if s in text:
        text = text.replace(s, "[REDACTED]")

# Scrub ANSI escapes and non-printable control characters except tab/newline
text = re.sub(r"\x1b\[[0-9;]*[A-Za-z]", "", text)
text = re.sub(r"[\x00-\x08\x0b-\x1f\x7f]", "", text)

# Scrub URI user:pass@, MySQL Go DSN user:pass@tcp(, legacy GRANT hashes, Bearer/Basic auth, key=value secrets
_SQL_STR = r"(?:'(?:\\.|''|[^'\\])*'|\"(?:\\.|\"\"|[^\"\\])*\")"
text = re.sub(r"([a-zA-Z][a-zA-Z0-9+.-]*://)([^:@/\s]+):([^@/\s]+)@", r"\1[REDACTED]@", text)
text = re.sub(r"([A-Za-z0-9._-]+):([^@\s]+)@tcp\(", r"\1:[REDACTED]@tcp(", text)
text = re.sub(
    rf"(?i)\bIDENTIFIED\s+BY\s+(?:PASSWORD\s+)?{_SQL_STR}",
    "IDENTIFIED BY '[REDACTED]'",
    text,
)
text = re.sub(
    rf"(?i)\bIDENTIFIED\s+WITH\s+\S+\s+(?:AS|BY)\s+{_SQL_STR}",
    "IDENTIFIED WITH [REDACTED]",
    text,
)
text = re.sub(
    rf"(?i)\bIDENTIFIED\s+VIA\s+(?:{_SQL_STR}|[^\n;])+",
    lambda m: re.sub(
        rf"(?i)\bUSING\s+(?:PASSWORD\s+)?{_SQL_STR}",
        "USING '[REDACTED]'",
        m.group(0),
    ),
    text,
)
text = re.sub(r"(?i)\b(Bearer|Basic)\s+[A-Za-z0-9+/=._-]{4,}", r"\1 [REDACTED]", text)

def _redact_kv(match):
    prefix_start = max(0, match.start() - 6)
    before = text[prefix_start:match.start()].lower()
    if (
        before == "using "
        and match.group(1).lower() == "password"
        and match.group(2) == ":"
        and re.fullmatch(r"(?i)(?:YES|NO)\)?", match.group(3))
    ):
        return match.group(0)
    return f"{match.group(1)}{match.group(2)}[REDACTED]"

text = re.sub(
    r'(?i)\b([A-Za-z0-9_.-]*(?:password|passwd|pass|pwd|secret|token|encrypt_key|monitor_pass|api_key|authorization))\s*([:=])\s*("[^"]*"|\'[^\']*\'|[^\s,;}\]]+)',
    _redact_kv,
    text,
)
sys.stdout.write(text)
PY
    python3 -c "$py_code" "${SECRETS_FILE:-}" 2>/dev/null || printf '[diagnostics redacted]\n'
}

safe_display_value() {
    local raw="${1:-}" allow_at="${2:-false}" py_code=""
    if [ -z "$raw" ]; then
        printf '(empty)'
        return 0
    fi
    if [ "$HAS_PYTHON" != true ]; then
        if [[ "$raw" =~ ^[A-Za-z0-9._:/-]+$ ]] && [ "${#raw}" -le 120 ]; then
            printf '%s' "$raw"
        else
            printf '[REDACTED]'
        fi
        return 0
    fi
    IFS= read -r -d '' py_code <<'PY' || true
import re
import sys

secrets_path = sys.argv[1]
allow_at = sys.argv[2] == "true"
val = sys.stdin.read()

if not val:
    print("(empty)", end="")
    raise SystemExit(0)

if any(ord(ch) < 32 or ord(ch) == 127 for ch in val):
    print("[REDACTED]", end="")
    raise SystemExit(0)

if not allow_at and "@" in val:
    print("[REDACTED]", end="")
    raise SystemExit(0)

if secrets_path:
    try:
        with open(secrets_path, "r", encoding="utf-8", errors="replace") as fh:
            for line in fh:
                s = line.rstrip("\n")
                if len(s) >= 4 and s in val:
                    print("[REDACTED]", end="")
                    raise SystemExit(0)
    except OSError:
        pass

if re.search(r"://[^:@/\s]+:[^@/\s]+@", val):
    print("[REDACTED]", end="")
    raise SystemExit(0)

if len(val) > 160:
    val = val[:157] + "..."
print(val, end="")
PY
    printf '%s' "$raw" | python3 -c "$py_code" "${SECRETS_FILE:-}" "$allow_at" 2>/dev/null || printf '[REDACTED]'
}

is_valid_port() {
    local p="${1:-}"
    [[ "$p" =~ ^[0-9]{1,5}$ ]] && (( 10#$p >= 1 && 10#$p <= 65535 ))
}

init_secrets_file

# =============================================================================
# Stage 1: Configuration, Security Gates & File Drift
# =============================================================================
emit_stage "Stage 1/6: Configuration, Security Gates & File Drift"

config_source_kind="default"
[ "$EXPLICIT_CONFIG" = true ] && config_source_kind="explicit"
emit_info "config.file" "path=${SELECTED_CONFIG_FILE} source=${config_source_kind}"

DAEMON_ENABLED=false
case "${ZATCA_DAEMON_ENABLED:-}" in
    1|true|yes) DAEMON_ENABLED=true ;;
esac

EFFECTIVE_TENANT_DB_PREFIX=""

if [ "$HAS_PYTHON" = true ]; then
    SHADOWED_PASSWORDS_FILE="$(mktemp 2>/dev/null || true)"
    [ -z "$SHADOWED_PASSWORDS_FILE" ] || chmod 600 "$SHADOWED_PASSWORDS_FILE" 2>/dev/null || true
    SHADOWED_NATS_PASSWORDS_FILE="$(mktemp 2>/dev/null || true)"
    [ -z "$SHADOWED_NATS_PASSWORDS_FILE" ] || chmod 600 "$SHADOWED_NATS_PASSWORDS_FILE" 2>/dev/null || true
    DEPLOY_ADMIN_CREDS_FILE="$(mktemp 2>/dev/null || true)"
    [ -z "$DEPLOY_ADMIN_CREDS_FILE" ] || chmod 600 "$DEPLOY_ADMIN_CREDS_FILE" 2>/dev/null || true
    stage1_output="$(
        python3 - "$SELECTED_CONFIG_FILE" "$EXPLICIT_INSTALL_ENV" "$VERBOSE" "$SECRETS_FILE" "$DB_ONLY" "$NATS_ONLY" "$SHADOWED_PASSWORDS_FILE" "$SHADOWED_NATS_PASSWORDS_FILE" "$DEPLOY_ADMIN_CREDS_FILE" <<'PY'
import base64
import datetime
import ipaddress
import json
import os
import re
import stat
import sys

cfg_path, explicit_install, verbose_str, secrets_path, db_only_str, nats_only_str, shadowed_path, shadowed_nats_path, deploy_admin_path = sys.argv[1:10]
verbose = verbose_str == "true"
db_only = db_only_str == "true"
nats_only = nats_only_str == "true"
cfg_dir = os.path.dirname(os.path.abspath(cfg_path))

secrets = []
if secrets_path and os.path.isfile(secrets_path):
    try:
        with open(secrets_path, "r", encoding="utf-8", errors="replace") as fh:
            secrets = [line.rstrip("\n") for line in fh if len(line.rstrip("\n")) >= 4]
    except OSError:
        secrets = []
secrets.sort(key=len, reverse=True)

secret_key_re = re.compile(
    r"(?:PASS|PASSWORD|PASSWD|SECRET|TOKEN|ENCRYPT_KEY|PRIVATE_KEY|API_KEY|AUTH_KEY)",
    re.IGNORECASE,
)

def safe_nonsecret(val, allow_at=False):
    if val is None or val == "":
        return "(empty)"
    if any(ord(c) < 32 or ord(c) == 127 for c in val):
        return "[REDACTED]"
    if not allow_at and "@" in val:
        return "[REDACTED]"
    for s in secrets:
        if s in val:
            return "[REDACTED]"
    if re.search(r"://[^:@/\s]+:[^@/\s]+@", val):
        return "[REDACTED]"
    return val[:157] + "..." if len(val) > 160 else val

def emit(kind, check, msg, blocking="0", step=""):
    msg = msg.replace("\t", " ").replace("\n", " ").replace("\r", "")
    step = step.replace("\t", " ").replace("\n", " ").replace("\r", "")
    print(f"{kind}\t{check}\t{msg}\t{blocking}\t{step}")

# 1. File hygiene: CRLF & permissions
try:
    with open(cfg_path, "rb") as fh:
        raw_bytes = fh.read()
    crlf_count = raw_bytes.count(b"\r\n")
    if crlf_count > 0:
        emit(
            "FAIL",
            "config.format.crlf",
            f"CRLF line endings detected on {crlf_count} line(s) in {cfg_path}; Bash and Docker Compose may retain trailing \\r in values",
            "1",
            f"Strip CRLF line endings from {cfg_path}: sed -i 's/\\r$//' {cfg_path}",
        )
    else:
        emit("PASS", "config.format.crlf", "configuration file uses Unix LF line endings")
except OSError:
    emit("WARN", "config.format.crlf", "could not inspect line endings")

try:
    mode = stat.S_IMODE(os.stat(cfg_path).st_mode)
    if mode & stat.S_IROTH:
        emit(
            "WARN",
            "config.permissions",
            f"configuration file mode is {mode:04o} (world-readable); restrict permissions because it holds secrets",
            "0",
            f"Restrict config file permissions: chmod 600 {cfg_path}",
        )
    elif mode & stat.S_IWGRP or mode & stat.S_IWOTH:
        emit(
            "WARN",
            "config.permissions",
            f"configuration file mode is {mode:04o} (group/world writable); restrict to 0600",
            "0",
            f"Restrict config file permissions: chmod 600 {cfg_path}",
        )
    elif verbose:
        emit("PASS", "config.permissions", f"configuration file mode is {mode:04o}")
except OSError:
    pass

# 2. Raw env-file static scan (duplicates with line numbers + value diff, $, trailing whitespace, inline #)
def parse_raw_env(path):
    entries = {}
    occurrences = {}
    dollar_keys = []
    trailing_ws_keys = []
    hash_keys = []
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as fh:
            for lineno, raw_line in enumerate(fh, 1):
                line = raw_line.rstrip("\r\n")
                stripped = line.lstrip()
                if not stripped or stripped.startswith("#"):
                    continue
                if stripped.startswith("export "):
                    stripped = stripped[7:].lstrip()
                if "=" not in stripped:
                    continue
                k, raw_v = stripped.split("=", 1)
                k = k.strip()
                if not re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", k):
                    continue
                unquoted = raw_v
                is_quoted = len(raw_v) >= 2 and raw_v[0] == raw_v[-1] and raw_v[0] in ("'", '"')
                if is_quoted:
                    unquoted = raw_v[1:-1]
                else:
                    if raw_v and raw_v != raw_v.rstrip(" \t"):
                        if k not in trailing_ws_keys:
                            trailing_ws_keys.append(k)
                    if "#" in raw_v and k not in hash_keys:
                        hash_keys.append(k)
                if "$" in raw_v and "$$" not in raw_v and k not in dollar_keys:
                    dollar_keys.append(k)
                entries[k] = unquoted
                occurrences.setdefault(k, []).append((lineno, unquoted))
    except OSError:
        return None, {}, [], [], []
    return entries, occurrences, dollar_keys, trailing_ws_keys, hash_keys

def env_get(key, default=""):
    val = os.environ.get(key)
    if val is None:
        return default
    return val.rstrip("\r")

raw_entries, raw_occurrences, dollar_keys, ws_keys, hash_keys = parse_raw_env(cfg_path)
dup_keys = sorted(k for k, occs in raw_occurrences.items() if len(occs) > 1)
if dup_keys:
    dup_details = []
    for k in dup_keys:
        occs = raw_occurrences[k]
        line_nums = ", ".join(str(ln) for ln, _ in occs)
        distinct_vals = {val for _, val in occs}
        if len(distinct_vals) > 1:
            dup_details.append(f"{k} (lines {line_nums}; values DIFFER — line {occs[-1][0]} overrides earlier line(s))")
        else:
            dup_details.append(f"{k} (lines {line_nums}; identical values)")
    emit(
        "WARN",
        "config.duplicate_keys",
        "keys defined multiple times in selected config (last value wins): " + "; ".join(dup_details),
        "0",
        f"Remove duplicate key definitions in {cfg_path}: " + ", ".join(dup_keys),
    )

# Record distinct shadowed ZATCA_DB_PASSWORD values (line + value) privately for Stage 4 host-Bash probe
if shadowed_path and "ZATCA_DB_PASSWORD" in raw_occurrences and len(raw_occurrences["ZATCA_DB_PASSWORD"]) > 1:
    eff_pass = env_get("ZATCA_DB_PASSWORD", "")
    last_line = raw_occurrences["ZATCA_DB_PASSWORD"][-1][0]
    seen_vals = {eff_pass}
    candidates = []
    for ln, val in raw_occurrences["ZATCA_DB_PASSWORD"][:-1]:
        if val and val not in seen_vals:
            seen_vals.add(val)
            candidates.append({"line": ln, "effective_line": last_line, "value": val})
    if candidates:
        try:
            with open(shadowed_path, "w", encoding="utf-8") as fh:
                json.dump(candidates, fh)
        except OSError:
            pass

# Record distinct shadowed NATS_PASSWORD values (line + value) privately for Stage 5 direct NATS probe
if shadowed_nats_path and "NATS_PASSWORD" in raw_occurrences and len(raw_occurrences["NATS_PASSWORD"]) > 1:
    eff_nats_pass = env_get("NATS_PASSWORD", "")
    last_nats_line = raw_occurrences["NATS_PASSWORD"][-1][0]
    seen_nats_vals = {eff_nats_pass}
    nats_candidates = []
    for ln, val in raw_occurrences["NATS_PASSWORD"][:-1]:
        if val and val not in seen_nats_vals:
            seen_nats_vals.add(val)
            nats_candidates.append({"line": ln, "effective_line": last_nats_line, "value": val})
    if nats_candidates:
        try:
            with open(shadowed_nats_path, "w", encoding="utf-8") as fh:
                json.dump(nats_candidates, fh)
        except OSError:
            pass

if dollar_keys:
    emit(
        "WARN",
        "config.syntax.dollar",
        "keys contain unescaped '$' which Docker Compose interpolates differently from Bash: " + ", ".join(sorted(dollar_keys)),
        "0",
        "Check keys containing '$' in " + cfg_path + " (" + ", ".join(sorted(dollar_keys)) + "); avoid '$' or verify Bash-vs-Compose interpolation parity",
    )
if ws_keys:
    emit(
        "WARN",
        "config.syntax.whitespace",
        "unquoted trailing whitespace detected on keys: " + ", ".join(sorted(ws_keys)),
        "0",
        f"Remove trailing spaces on keys in {cfg_path}: " + ", ".join(sorted(ws_keys)),
    )
if hash_keys:
    emit(
        "WARN",
        "config.syntax.hash",
        "unquoted '#' detected in values (Bash vs Docker Compose comment rules differ): " + ", ".join(sorted(hash_keys)),
        "0",
        f"Verify keys containing '#' in {cfg_path}: " + ", ".join(sorted(hash_keys)),
    )

# 3. Daemon enabled flag
enabled_raw = env_get("ZATCA_DAEMON_ENABLED", "")
daemon_enabled = enabled_raw in ("1", "true", "yes")
if db_only:
    emit("INFO", "config.enabled", f"ZATCA_DAEMON_ENABLED={safe_nonsecret(enabled_raw)} (not gating --db-only host MySQL check)")
elif nats_only:
    emit("INFO", "config.enabled", f"ZATCA_DAEMON_ENABLED={safe_nonsecret(enabled_raw)} (not gating --nats-only direct NATS check)")
elif daemon_enabled:
    emit("PASS", "config.enabled", f"ZATCA_DAEMON_ENABLED={safe_nonsecret(enabled_raw)}")
else:
    emit(
        "FAIL",
        "config.enabled",
        f"ZATCA_DAEMON_ENABLED must be enabled (1, true, or yes); currently {safe_nonsecret(enabled_raw)}",
        "1",
        f"Set ZATCA_DAEMON_ENABLED=1 in {cfg_path} once all required settings and security gates are configured",
    )

# 4. Required settings checked together
if db_only:
    required_keys = ["ZATCA_DB_USER", "ZATCA_DB_PASSWORD"]
elif nats_only:
    required_keys = ["NATS_USER", "NATS_PASSWORD"]
else:
    required_keys = [
        "ZATCA_DAEMON_IMAGE",
        "ZATCA_DB_USER",
        "ZATCA_DB_PASSWORD",
        "ZATCA_ENCRYPT_KEY",
        "ZATCA_MONITOR_PASSWORD",
        "NATS_USER",
        "NATS_PASSWORD",
    ]
missing_required = [k for k in required_keys if not env_get(k, "")]
if not missing_required:
    if db_only:
        emit("PASS", "config.required", "required ZATCA database settings (ZATCA_DB_USER, ZATCA_DB_PASSWORD) are populated")
    elif nats_only:
        emit("PASS", "config.required", "required NATS authentication settings (NATS_USER, NATS_PASSWORD) are populated")
    else:
        emit("PASS", "config.required", "all 7 required daemon settings are populated")
else:
    emit(
        "FAIL",
        "config.required",
        "missing required settings: " + ", ".join(missing_required),
        "1",
        f"Populate missing required keys in {cfg_path}: " + ", ".join(missing_required),
    )

# 5. Optional account pairs & same-user password alignment inside selected config
z_user = env_get("ZATCA_DB_USER", "")
z_pass = env_get("ZATCA_DB_PASSWORD", "")
if not nats_only:
    admin_user = env_get("ZATCA_ADMIN_DB_USER", "")
    admin_pass = env_get("ZATCA_ADMIN_DB_PASSWORD", "")
    if bool(admin_user) != bool(admin_pass):
        emit(
            "FAIL",
            "config.optional.admin_db",
            "ZATCA_ADMIN_DB_USER and ZATCA_ADMIN_DB_PASSWORD must be configured together",
            "1",
            f"Set both ZATCA_ADMIN_DB_USER and ZATCA_ADMIN_DB_PASSWORD in {cfg_path}, or unset both",
        )
    elif admin_user:
        emit("PASS", "config.optional.admin_db", f"onboarding DB account configured (user={safe_nonsecret(admin_user)})")
    else:
        emit("INFO", "config.optional.admin_db", "optional onboarding DB account (ZATCA_ADMIN_DB_*) not configured")

    if z_user and admin_user and z_user == admin_user and z_pass and admin_pass and z_pass != admin_pass:
        emit(
            "WARN",
            "config.db_password_mismatch",
            f"ZATCA_DB_USER and ZATCA_ADMIN_DB_USER are both '{safe_nonsecret(z_user)}', but ZATCA_DB_PASSWORD differs from ZATCA_ADMIN_DB_PASSWORD (values withheld)",
            "0",
            f"Align ZATCA_DB_PASSWORD and ZATCA_ADMIN_DB_PASSWORD for shared MySQL user '{safe_nonsecret(z_user)}' in {cfg_path}",
        )
    for u_key, p_key in (
        ("MYSQL_ADMIN_USER", "MYSQL_ADMIN_PASSWORD"),
        ("MYSQL_ROOT_USER", "MYSQL_ROOT_PASSWORD"),
    ):
        c_u = env_get(u_key, "")
        c_p = env_get(p_key, "")
        if z_user and c_u and z_user == c_u and z_pass and c_p and z_pass != c_p:
            emit(
                "WARN",
                "config.db_password_mismatch",
                f"ZATCA_DB_USER matches {u_key} ('{safe_nonsecret(z_user)}') in selected config, but ZATCA_DB_PASSWORD differs from {p_key} (values withheld)",
                "0",
                f"Align ZATCA_DB_PASSWORD with {p_key} for shared MySQL user '{safe_nonsecret(z_user)}' in {cfg_path}",
            )

if not db_only and not nats_only:
    smtp_user = env_get("ZATCA_SMTP_USER", "")
    smtp_pass = env_get("ZATCA_SMTP_PASSWORD", "")
    if bool(smtp_user) != bool(smtp_pass):
        emit(
            "WARN",
            "config.optional.smtp",
            "ZATCA_SMTP_USER and ZATCA_SMTP_PASSWORD are only partially configured",
            "0",
            f"Set both ZATCA_SMTP_USER and ZATCA_SMTP_PASSWORD in {cfg_path}, or leave both empty",
        )

    # 6. ZATCA_ENCRYPT_KEY format check (32-byte AES-256 hex/base64/raw)
    enc_key = env_get("ZATCA_ENCRYPT_KEY", "")
    if enc_key:
        enc_ok = False
        enc_kind = ""
        if re.fullmatch(r"[0-9a-fA-F]{64}", enc_key):
            enc_ok = True
            enc_kind = "32-byte hex"
        else:
            for decoder in (base64.b64decode, base64.urlsafe_b64decode):
                try:
                    padded = enc_key + ("=" * ((4 - len(enc_key) % 4) % 4))
                    decoded = decoder(padded.encode("ascii"))
                    if len(decoded) == 32:
                        enc_ok = True
                        enc_kind = "32-byte base64"
                        break
                except Exception:
                    pass
            if not enc_ok and len(enc_key.encode("utf-8")) == 32:
                enc_ok = True
                enc_kind = "32-byte raw"
        if enc_ok:
            emit("PASS", "config.encrypt_key", f"ZATCA_ENCRYPT_KEY format valid ({enc_kind} AES-256 key)")
        else:
            emit(
                "WARN",
                "config.encrypt_key",
                "ZATCA_ENCRYPT_KEY does not decode to 32 bytes (expected 44-char base64 or 64-char hex for AES-256); branch config decryption may fail",
                "0",
                f"Verify ZATCA_ENCRYPT_KEY in {cfg_path} is a valid 32-byte AES-256 key (e.g. openssl rand -base64 32) matching stored branch certificates",
            )

    # 7. All NATS security gates checked individually
    gate_failures = []

    if env_get("NATS_PRIVATE_NETWORK_ONLY", "false") not in ("1", "true", "yes"):
        gate_failures.append("NATS_PRIVATE_NETWORK_ONLY must be true (overlay runs NATS without TLS)")
    if env_get("NATS_PRIVATE_NETWORK_FIREWALL_CONFIRMED", "false") not in ("1", "true", "yes"):
        gate_failures.append("NATS_PRIVATE_NETWORK_FIREWALL_CONFIRMED must be true after confirming host firewall restricts NATS port")
    if env_get("NATS_SHARED_CREDENTIALS_ACKNOWLEDGED", "false") not in ("1", "true", "yes"):
        gate_failures.append("NATS_SHARED_CREDENTIALS_ACKNOWLEDGED must be true")
    if not env_get("NATS_SHARED_CREDENTIALS_APPROVAL_ID", ""):
        gate_failures.append("NATS_SHARED_CREDENTIALS_APPROVAL_ID is empty")

    expires = env_get("NATS_SHARED_CREDENTIALS_EXPIRES", "")
    if not re.fullmatch(r"[0-9]{4}-[0-9]{2}-[0-9]{2}", expires):
        gate_failures.append("NATS_SHARED_CREDENTIALS_EXPIRES must use YYYY-MM-DD format")
    else:
        try:
            exp_date = datetime.date.fromisoformat(expires)
            today_utc = datetime.datetime.now(datetime.timezone.utc).date()
            if exp_date <= today_utc:
                gate_failures.append(f"NATS_SHARED_CREDENTIALS_EXPIRES ({expires}) is expired (must be after {today_utc.isoformat()})")
            else:
                days_left = (exp_date - today_utc).days
                if days_left <= 14:
                    emit(
                        "WARN",
                        "config.security_gates.expiry",
                        f"NATS_SHARED_CREDENTIALS_EXPIRES ({expires}) expires in {days_left} day(s)",
                        "0",
                        f"Renew NATS_SHARED_CREDENTIALS_EXPIRES in {cfg_path} before {expires}",
                    )
        except ValueError:
            gate_failures.append("NATS_SHARED_CREDENTIALS_EXPIRES is not a valid calendar date")

    if not gate_failures:
        emit(
            "PASS",
            "config.security_gates",
            f"all 5 NATS security gates are valid (approval_id={safe_nonsecret(env_get('NATS_SHARED_CREDENTIALS_APPROVAL_ID', ''))} expires={safe_nonsecret(expires)})",
        )
    else:
        for idx, reason in enumerate(gate_failures, 1):
            emit(
                "FAIL",
                f"config.security_gates.{idx}",
                reason,
                "1",
                f"Update NATS security gate settings in {cfg_path}: {reason}",
            )

# 8. Numeric ports & thresholds (never print invalid raw values)
if db_only:
    port_specs = [("MYSQL_PORT", "3306", True)]
elif nats_only:
    port_specs = (
        [("ZATCA_NATS_PORT", "4222", True)]
        if daemon_enabled
        else [("NATS_PORT", "4222", True), ("ZATCA_NATS_PORT", "4222", False)]
    )
else:
    port_specs = [
        ("MYSQL_PORT", "3306", True),
        ("ZATCA_NATS_PORT", "4222", True),
        ("ZATCA_NATS_MONITOR_PORT", "8222", True),
        ("ZATCA_SMTP_PORT", "25", False),
        ("DOKKU_PORT", "8080", False),
    ]
port_errors = []
resolved_ports = {}
for key, default_val, required_valid in port_specs:
    raw_val = env_get(key, "")
    effective = raw_val if raw_val != "" else default_val
    if re.fullmatch(r"[0-9]{1,5}", effective) and 1 <= int(effective) <= 65535:
        resolved_ports[key] = int(effective)
    else:
        resolved_ports[key] = None
        if required_valid or raw_val != "":
            port_errors.append(key)
            emit(
                "FAIL",
                f"config.port.{key}",
                f"{key} is not a valid TCP port (expected integer 1-65535)",
                "1" if (nats_only and required_valid) else "0",
                f"Set {key} in {cfg_path} to a valid integer TCP port between 1 and 65535",
            )
if not port_errors:
    if db_only:
        emit("PASS", "config.ports", f"configured MySQL TCP port is valid (mysql={resolved_ports['MYSQL_PORT']})")
    elif nats_only:
        active_nats_port = resolved_ports.get("ZATCA_NATS_PORT") if daemon_enabled else resolved_ports.get("NATS_PORT")
        emit("PASS", "config.ports", f"configured NATS TCP port is valid (nats={active_nats_port})")
    else:
        emit(
            "PASS",
            "config.ports",
            f"all configured TCP ports are valid (mysql={resolved_ports['MYSQL_PORT']} nats={resolved_ports['ZATCA_NATS_PORT']} monitor={resolved_ports['ZATCA_NATS_MONITOR_PORT']})",
        )

if not db_only and not nats_only:
    for key, default_val, allow_zero in (
        ("ZATCA_MAX_PENDING", "1000", False),
        ("ZATCA_MAX_ACK_PENDING", "100", True),
    ):
        raw_val = env_get(key, "")
        eff = raw_val if raw_val != "" else default_val
        ok = re.fullmatch(r"[0-9]+", eff) is not None and (int(eff) >= 0 if allow_zero else int(eff) > 0)
        if not ok:
            emit(
                "FAIL",
                f"config.threshold.{key}",
                f"{key} must be a {'non-negative' if allow_zero else 'positive'} integer",
                "0",
                f"Set {key} in {cfg_path} to a valid {'non-negative' if allow_zero else 'positive'} integer",
            )

if not db_only:
    # 9. NATS_URL consistency with ZATCA_NATS_PORT / NATS_PORT
    nats_url = env_get("NATS_URL", "")
    nats_port = (
        (resolved_ports.get("ZATCA_NATS_PORT") or 4222)
        if daemon_enabled
        else (resolved_ports.get("NATS_PORT") or resolved_ports.get("ZATCA_NATS_PORT") or 4222)
    )
    if not nats_url:
        emit("INFO", "config.nats_url", f"NATS_URL is empty; backend apps will derive nats://host.docker.internal:{nats_port}")
    else:
        if not (nats_url.startswith("nats://") or nats_url.startswith("tls://")):
            emit(
                "FAIL",
                "config.nats_url",
                "NATS_URL must start with nats:// or tls://",
                "1",
                f"Fix NATS_URL in {cfg_path} (leave empty to derive nats://host.docker.internal:{nats_port})",
            )
        elif "@" in nats_url or "," in nats_url or re.search(r"\s", nats_url):
            emit(
                "FAIL",
                "config.nats_url",
                "NATS_URL must not contain embedded credentials, commas, or whitespace",
                "1",
                f"Remove embedded credentials/spaces from NATS_URL in {cfg_path}; use NATS_USER and NATS_PASSWORD instead",
            )
        else:
            hostport = nats_url.split("://", 1)[1].split("/", 1)[0]
            url_port = 4222
            if ":" in hostport and not hostport.endswith("]"):
                maybe_port = hostport.rsplit(":", 1)[1]
                if re.fullmatch(r"[0-9]{1,5}", maybe_port) and 1 <= int(maybe_port) <= 65535:
                    url_port = int(maybe_port)
                else:
                    url_port = None
            if url_port is None:
                emit(
                    "FAIL",
                    "config.nats_url",
                    "NATS_URL contains an invalid port (must be 1-65535)",
                    "1",
                    f"Fix the port in NATS_URL in {cfg_path} to match ZATCA_NATS_PORT={nats_port}",
                )
            elif daemon_enabled and resolved_ports.get("ZATCA_NATS_PORT") is not None and url_port != nats_port:
                emit(
                    "FAIL",
                    "config.nats_url",
                    f"NATS_URL port ({url_port}) does not match ZATCA_NATS_PORT ({nats_port})",
                    "1",
                    f"Align NATS_URL port with ZATCA_NATS_PORT={nats_port} in {cfg_path} (or leave NATS_URL empty)",
                )
            else:
                if daemon_enabled:
                    emit("PASS", "config.nats_url", f"NATS_URL is valid and matches ZATCA_NATS_PORT={nats_port} ({safe_nonsecret(nats_url)})")
                else:
                    emit("PASS", "config.nats_url", f"NATS_URL is valid ({safe_nonsecret(nats_url)})")

# 9b. Tenant DB prefix scoping (TENANT_DB_PREFIX / TENANT_NAME_PREFIX)
raw_db_prefix = env_get("TENANT_DB_PREFIX", "").strip()
raw_name_prefix = env_get("TENANT_NAME_PREFIX", "").strip()
prefix_error = False
derived_db_prefix = ""

if raw_db_prefix:
    if not re.fullmatch(r"[A-Za-z0-9_]{1,63}", raw_db_prefix):
        prefix_error = True
        emit(
            "FAIL",
            "config.tenant_scope",
            "TENANT_DB_PREFIX is invalid (expected 1-63 ASCII letters, digits, or underscores, e.g. tenant_dev_ or tenant_prod_)",
            "1",
            f"Fix TENANT_DB_PREFIX in {cfg_path} (e.g. TENANT_DB_PREFIX=tenant_dev_ or unset to derive from TENANT_NAME_PREFIX)",
        )

if raw_name_prefix:
    norm_name = raw_name_prefix.lower()
    body = norm_name[:-1] if norm_name.endswith("-") else norm_name
    if not body or not re.fullmatch(r"[a-z0-9]+(?:-[a-z0-9]+)*", body):
        prefix_error = True
        emit(
            "FAIL",
            "config.tenant_scope",
            "TENANT_NAME_PREFIX is invalid (expected lowercase letters, digits, and single hyphens, e.g. dev- or prod-)",
            "1",
            f"Fix TENANT_NAME_PREFIX in {cfg_path} (e.g. TENANT_NAME_PREFIX=dev- or TENANT_NAME_PREFIX=prod-)",
        )
    else:
        derived_db_prefix = "tenant_" + body.replace("-", "_") + "_"
        if len(derived_db_prefix) > 63:
            prefix_error = True
            emit(
                "FAIL",
                "config.tenant_scope",
                "derived TENANT_DB_PREFIX from TENANT_NAME_PREFIX exceeds 63 characters",
                "1",
                f"Shorten TENANT_NAME_PREFIX in {cfg_path} so tenant_<prefix>_ is at most 63 characters",
            )

if not prefix_error:
    if raw_db_prefix and derived_db_prefix and raw_db_prefix != derived_db_prefix:
        emit(
            "FAIL",
            "config.tenant_scope",
            f"conflicting tenant prefix configuration: TENANT_DB_PREFIX={safe_nonsecret(raw_db_prefix)} does not match TENANT_NAME_PREFIX={safe_nonsecret(raw_name_prefix)} (derived {safe_nonsecret(derived_db_prefix)})",
            "1",
            f"Align TENANT_DB_PREFIX with TENANT_NAME_PREFIX (or unset TENANT_DB_PREFIX to derive {safe_nonsecret(derived_db_prefix)}) in {cfg_path}",
        )
    elif raw_db_prefix:
        emit("META", "effective_tenant_db_prefix", raw_db_prefix)
        src_note = (
            f"explicit TENANT_DB_PREFIX (matches TENANT_NAME_PREFIX={safe_nonsecret(raw_name_prefix)})"
            if derived_db_prefix
            else "explicit TENANT_DB_PREFIX"
        )
        emit(
            "PASS",
            "config.tenant_scope",
            f"ZATCA daemon tenant DB scope active: prefix={safe_nonsecret(raw_db_prefix)} ({src_note})",
        )
    elif derived_db_prefix:
        emit("META", "effective_tenant_db_prefix", derived_db_prefix)
        emit(
            "PASS",
            "config.tenant_scope",
            f"ZATCA daemon tenant DB scope active: prefix={safe_nonsecret(derived_db_prefix)} (derived from TENANT_NAME_PREFIX={safe_nonsecret(raw_name_prefix)})",
        )
    else:
        emit(
            "INFO",
            "config.tenant_scope",
            "tenant DB prefix scoping is unset (daemon will load all enabled tenants in zatca_master; set TENANT_NAME_PREFIX=dev-/prod- or TENANT_DB_PREFIX=tenant_dev_/tenant_prod_ to isolate shared registries)",
        )

# Helper to collect deployment control-plane MySQL accounts (matching lib.sh mysql_admin_user/password)
def extract_deploy_admin(source_label, mapping, fallback_host, fallback_port):
    u = mapping.get("MYSQL_ADMIN_USER", "")
    if not u:
        u = mapping.get("MYSQL_ROOT_USER", "")
    if not u:
        if mapping.get("MYSQL_ROOT_PASSWORD", "") and not mapping.get("MYSQL_ADMIN_PASSWORD", ""):
            u = "root"
        else:
            u = "dokku_admin"
    p = mapping.get("MYSQL_ADMIN_PASSWORD", "") or mapping.get("MYSQL_ROOT_PASSWORD", "")
    if not p or p == "changeme":
        return None
    h = mapping.get("MYSQL_HOST", "") or fallback_host or "127.0.0.1"
    pt = mapping.get("MYSQL_PORT", "") or fallback_port or "3306"
    return {"source": source_label, "user": u, "password": p, "host": h, "port": pt}

deploy_admins = []
seen_admin_sigs = set()
cfg_admin = extract_deploy_admin(
    os.path.basename(cfg_path),
    {
        "MYSQL_ADMIN_USER": env_get("MYSQL_ADMIN_USER", ""),
        "MYSQL_ADMIN_PASSWORD": env_get("MYSQL_ADMIN_PASSWORD", ""),
        "MYSQL_ROOT_USER": env_get("MYSQL_ROOT_USER", ""),
        "MYSQL_ROOT_PASSWORD": env_get("MYSQL_ROOT_PASSWORD", ""),
        "MYSQL_HOST": env_get("MYSQL_HOST", ""),
        "MYSQL_PORT": env_get("MYSQL_PORT", ""),
    },
    env_get("MYSQL_HOST", ""),
    env_get("MYSQL_PORT", ""),
)
if cfg_admin:
    sig = (cfg_admin["user"], cfg_admin["password"], cfg_admin["host"], cfg_admin["port"])
    seen_admin_sigs.add(sig)
    deploy_admins.append(cfg_admin)

# 10. Sibling install.env drift check
local_host_aliases = {"host.docker.internal", "localhost", "127.0.0.1", "::1"}
install_path = explicit_install if explicit_install else os.path.join(cfg_dir, "install.env")
if os.path.isfile(install_path) and os.path.realpath(install_path) != os.path.realpath(cfg_path):
    inst_entries, _, _, _, _ = parse_raw_env(install_path)
    if inst_entries is None:
        emit("WARN", "config.drift.install_env", f"sibling install.env at {install_path} could not be read")
    else:
        inst_admin = extract_deploy_admin(
            os.path.basename(install_path),
            inst_entries,
            env_get("MYSQL_HOST", ""),
            env_get("MYSQL_PORT", ""),
        )
        if inst_admin:
            sig = (inst_admin["user"], inst_admin["password"], inst_admin["host"], inst_admin["port"])
            if sig not in seen_admin_sigs:
                seen_admin_sigs.add(sig)
                deploy_admins.append(inst_admin)
        drift_found = False
        shared_nonsecret = [
            "MYSQL_HOST",
            "MYSQL_PORT",
            "MYSQL_MASTER_DB",
            "TENANT_NAME_PREFIX",
            "TENANT_DB_PREFIX",
            "DOKKU_PORT",
            "BASE_DOMAIN",
            "STORAGE_ROOT",
            "BACKUP_DIR",
        ]
        for k in shared_nonsecret:
            c_val = env_get(k, "")
            i_val = inst_entries.get(k, "")
            if c_val and i_val and c_val != i_val:
                if (
                    k == "MYSQL_HOST"
                    and c_val.casefold() in local_host_aliases
                    and i_val.casefold() in local_host_aliases
                ):
                    emit(
                        "INFO",
                        "config.drift.install_env",
                        f"MYSQL_HOST uses compatible local aliases between selected config ({safe_nonsecret(c_val)}) and {os.path.basename(install_path)} ({safe_nonsecret(i_val)})",
                    )
                    continue
                drift_found = True
                emit(
                    "WARN",
                    "config.drift.install_env",
                    f"{k} differs between selected config ({safe_nonsecret(c_val)}) and {os.path.basename(install_path)} ({safe_nonsecret(i_val)})",
                    "0",
                    f"Reconcile {k} between {cfg_path} and {install_path}",
                )
        # Boolean-only password consistency when usernames match
        for u_key, p_key in (
            ("MYSQL_ADMIN_USER", "MYSQL_ADMIN_PASSWORD"),
            ("MYSQL_ROOT_USER", "MYSQL_ROOT_PASSWORD"),
        ):
            i_user = inst_entries.get(u_key, "")
            i_pass = inst_entries.get(p_key, "")
            if z_user and i_user and z_user == i_user and z_pass and i_pass:
                if z_pass != i_pass:
                    drift_found = True
                    emit(
                        "WARN",
                        "config.drift.install_env",
                        f"ZATCA_DB_USER matches {os.path.basename(install_path)} {u_key} ({safe_nonsecret(z_user)}), but ZATCA_DB_PASSWORD differs from {p_key}",
                        "0",
                        f"Verify password alignment for MySQL user {safe_nonsecret(z_user)} between {cfg_path} (ZATCA_DB_PASSWORD) and {install_path} ({p_key})",
                    )
                elif verbose:
                    emit(
                        "PASS",
                        "config.drift.install_env",
                        f"ZATCA_DB_PASSWORD matches {os.path.basename(install_path)} {p_key} for shared user {safe_nonsecret(z_user)}",
                    )
        c_root_user = env_get("MYSQL_ROOT_USER", "")
        c_root_pass = env_get("MYSQL_ROOT_PASSWORD", "")
        i_root_user = inst_entries.get("MYSQL_ROOT_USER", "")
        i_root_pass = inst_entries.get("MYSQL_ROOT_PASSWORD", "")
        if c_root_user and i_root_user and c_root_user == i_root_user and c_root_pass and i_root_pass and c_root_pass != i_root_pass:
            drift_found = True
            emit(
                "WARN",
                "config.drift.install_env",
                f"MYSQL_ROOT_PASSWORD in selected config differs from {os.path.basename(install_path)} for user {safe_nonsecret(c_root_user)}",
                "0",
                f"Reconcile MYSQL_ROOT_PASSWORD between {cfg_path} and {install_path}",
            )
        if not drift_found:
            emit("PASS", "config.drift.install_env", f"sibling {os.path.basename(install_path)} settings align with selected config")
else:
    emit("INFO", "config.drift.install_env", "no sibling install.env found (skipped)")

if deploy_admin_path and deploy_admins:
    try:
        with open(deploy_admin_path, "w", encoding="utf-8") as fh:
            json.dump(deploy_admins, fh)
    except OSError:
        pass

# 11. Sibling .env drift/shadowing check
dotenv_path = os.path.join(cfg_dir, ".env")
if os.path.isfile(dotenv_path) and os.path.realpath(dotenv_path) != os.path.realpath(cfg_path):
    dot_entries, _, _, _, _ = parse_raw_env(dotenv_path)
    if dot_entries:
        watched = [
            "ZATCA_DAEMON_ENABLED",
            "ZATCA_DAEMON_IMAGE",
            "ZATCA_DB_USER",
            "ZATCA_DB_PASSWORD",
            "MYSQL_HOST",
            "MYSQL_PORT",
            "MYSQL_MASTER_DB",
            "TENANT_NAME_PREFIX",
            "TENANT_DB_PREFIX",
            "ZATCA_ADMIN_DB_USER",
            "ZATCA_ADMIN_DB_PASSWORD",
            "ZATCA_ENCRYPT_KEY",
            "ZATCA_MONITOR_PASSWORD",
            "NATS_USER",
            "NATS_PASSWORD",
            "ZATCA_NATS_PORT",
            "ZATCA_NATS_MONITOR_PORT",
        ]
        present = [k for k in watched if k in dot_entries]
        if present:
            diffs = [k for k in present if dot_entries.get(k, "") != env_get(k, "")]
            if diffs:
                emit(
                    "WARN",
                    "config.drift.dotenv",
                    f"sibling .env differs from selected config on {len(diffs)} key(s): " + ", ".join(diffs) + "; plain 'docker compose' without --env-file would load stale .env values",
                    "0",
                    f"Always pass --env-file {cfg_path} to docker compose, or remove/sync stale ZATCA keys in {dotenv_path}",
                )
            elif verbose:
                emit("INFO", "config.drift.dotenv", "sibling .env exists and matches selected config (always pass --env-file when invoking docker compose)")
PY
    )"

    while IFS=$'\t' read -r kind check msg blocking step; do
        [ -n "$kind" ] || continue
        case "$kind" in
            META)
                if [ "$check" = "effective_tenant_db_prefix" ]; then
                    EFFECTIVE_TENANT_DB_PREFIX="$msg"
                fi
                ;;
            PASS) emit_pass "$check" "$msg" ;;
            INFO) emit_info "$check" "$msg" ;;
            WARN) emit_warn "$check" "$msg" ;;
            FAIL)
                mark_failure "FAIL" "$check" "$msg"
                if [ "$blocking" = "1" ]; then
                    CONFIG_BLOCKED=true
                fi
                ;;
        esac
        [ -z "$step" ] || add_next_step "$step"
    done <<< "$stage1_output"
else
    # Pure-Bash fallback if python3 is unavailable
    if [ "$DB_ONLY" = true ]; then
        emit_info "config.enabled" "ZATCA_DAEMON_ENABLED=$(safe_display_value "${ZATCA_DAEMON_ENABLED:-}") (not gating --db-only host MySQL check)"
        missing_bash=()
        for required_setting in ZATCA_DB_USER ZATCA_DB_PASSWORD; do
            [ -n "${!required_setting:-}" ] || missing_bash+=("$required_setting")
        done
        if [ "${#missing_bash[@]}" -eq 0 ]; then
            emit_pass "config.required" "required ZATCA database settings (ZATCA_DB_USER, ZATCA_DB_PASSWORD) are populated"
        else
            mark_failure "FAIL" "config.required" "missing required settings: ${missing_bash[*]}"
            CONFIG_BLOCKED=true
        fi
    elif [ "$NATS_ONLY" = true ]; then
        emit_info "config.enabled" "ZATCA_DAEMON_ENABLED=$(safe_display_value "${ZATCA_DAEMON_ENABLED:-}") (not gating --nats-only direct NATS check)"
        missing_bash=()
        for required_setting in NATS_USER NATS_PASSWORD; do
            [ -n "${!required_setting:-}" ] || missing_bash+=("$required_setting")
        done
        if [ "${#missing_bash[@]}" -eq 0 ]; then
            emit_pass "config.required" "required NATS authentication settings (NATS_USER, NATS_PASSWORD) are populated"
        else
            mark_failure "FAIL" "config.required" "missing required settings: ${missing_bash[*]}"
            CONFIG_BLOCKED=true
        fi
    else
        if [ "$DAEMON_ENABLED" = true ]; then
            emit_pass "config.enabled" "ZATCA_DAEMON_ENABLED is enabled"
        else
            mark_failure "FAIL" "config.enabled" "ZATCA_DAEMON_ENABLED must be enabled"
            CONFIG_BLOCKED=true
        fi
        missing_bash=()
        for required_setting in \
            ZATCA_DAEMON_IMAGE \
            ZATCA_DB_USER \
            ZATCA_DB_PASSWORD \
            ZATCA_ENCRYPT_KEY \
            ZATCA_MONITOR_PASSWORD \
            NATS_USER \
            NATS_PASSWORD; do
            [ -n "${!required_setting:-}" ] || missing_bash+=("$required_setting")
        done
        if [ "${#missing_bash[@]}" -eq 0 ]; then
            emit_pass "config.required" "all 7 required daemon settings are populated"
        else
            mark_failure "FAIL" "config.required" "missing required settings: ${missing_bash[*]}"
            CONFIG_BLOCKED=true
        fi
        if { [ -n "${ZATCA_ADMIN_DB_USER:-}" ] && [ -z "${ZATCA_ADMIN_DB_PASSWORD:-}" ]; } ||
            { [ -z "${ZATCA_ADMIN_DB_USER:-}" ] && [ -n "${ZATCA_ADMIN_DB_PASSWORD:-}" ]; }; then
            mark_failure "FAIL" "config.optional.admin_db" "ZATCA_ADMIN_DB_USER and ZATCA_ADMIN_DB_PASSWORD must be configured together"
            CONFIG_BLOCKED=true
        fi
    fi
fi

# Run setup-zatca-daemon.sh --validate-only when enabled (skipped in --db-only and --nats-only modes)
SETUP_VALIDATION_OK=false
if [ "$DB_ONLY" = true ]; then
    emit_info "config.validation" "skipped setup-zatca-daemon.sh --validate-only (--db-only mode)"
elif [ "$NATS_ONLY" = true ]; then
    emit_info "config.validation" "skipped setup-zatca-daemon.sh --validate-only (--nats-only mode)"
elif [ ! -f "$SETUP_SCRIPT" ]; then
    mark_failure "FAIL" "config.validation" "daemon configuration validator (${SETUP_SCRIPT}) is unavailable"
    CONFIG_BLOCKED=true
elif [ "$DAEMON_ENABLED" != true ]; then
    emit_info "config.validation" "skipped setup-zatca-daemon.sh --validate-only because ZATCA_DAEMON_ENABLED is disabled"
else
    STAGE1_ERR_FILE="$(mktemp 2>/dev/null || true)"
    if [ -n "$STAGE1_ERR_FILE" ]; then
        chmod 600 "$STAGE1_ERR_FILE" 2>/dev/null || true
        if bash "$SETUP_SCRIPT" --config "$CONFIG_FILE" --validate-only >/dev/null 2>"$STAGE1_ERR_FILE"; then
            SETUP_VALIDATION_OK=true
            emit_pass "config.validation" "required settings and Compose validation passed"
        else
            redacted_setup_err=""
            if [ -s "$STAGE1_ERR_FILE" ]; then
                redacted_setup_err="$(head -n 3 "$STAGE1_ERR_FILE" | redact_stdin | tr '\n' ' ' | sed 's/  */ /g; s/^ //; s/ $//')"
            fi
            if [ -n "$redacted_setup_err" ]; then
                mark_failure "FAIL" "config.validation" "daemon configuration validation failed (${redacted_setup_err})"
            else
                mark_failure "FAIL" "config.validation" "daemon configuration validation failed"
            fi
            CONFIG_BLOCKED=true
            add_next_step "Fix the Stage 1 configuration/Compose errors above, then re-run: bash scripts/setup-zatca-daemon.sh --config ${CONFIG_FILE} --validate-only"
        fi
    else
        mark_failure "NOT VERIFIED" "config.validation" "could not allocate temporary diagnostic file"
    fi
fi

# =============================================================================
# Stage 2: Host Tooling, Directories & Port Conflicts
# =============================================================================
emit_stage "Stage 2/6: Host Tooling, Directories & Port Conflicts"

DOCKER_DAEMON_REACHABLE=false
RUNNING_CONTAINER_NAMES=""
if [ "$DB_ONLY" = true ]; then
    emit_info "host.docker" "skipped Docker check (--db-only mode runs direct host-Bash MySQL probes without Docker)"
elif [ "$NATS_ONLY" = true ]; then
    if [ "$HAS_DOCKER" = true ]; then
        if RUNNING_CONTAINER_NAMES="$(docker ps --format '{{.Names}}' 2>/dev/null)"; then
            DOCKER_DAEMON_REACHABLE=true
            emit_pass "host.docker" "Docker CLI and daemon are reachable (will also inspect deployed NATS and *-backend containers)"
        else
            RUNNING_CONTAINER_NAMES=""
            emit_info "host.docker" "Docker daemon is not reachable (continuing with host-only direct NATS verification)"
        fi
    else
        emit_info "host.docker" "Docker CLI is unavailable (continuing with host-only direct NATS verification)"
    fi
elif [ "$HAS_DOCKER" = true ]; then
    if RUNNING_CONTAINER_NAMES="$(docker ps --format '{{.Names}}' 2>/dev/null)"; then
        DOCKER_DAEMON_REACHABLE=true
    else
        RUNNING_CONTAINER_NAMES=""
    fi
    emit_pass "host.docker" "Docker CLI is available"
else
    mark_failure "NOT VERIFIED" "docker" "Docker is unavailable"
    add_next_step "Install/start Docker and ensure the current user can access the Docker daemon"
fi

if [ "$HAS_PYTHON" = true ]; then
    emit_pass "host.python3" "Python 3 is available"
elif [ "$NATS_ONLY" = true ]; then
    mark_failure "NOT VERIFIED" "python3" "Python 3 is unavailable (required for --nats-only direct NATS wire-protocol verification)"
    add_next_step "Install python3 on this host to enable direct NATS connection verification"
else
    mark_failure "NOT VERIFIED" "python3" "Python 3 is unavailable"
    add_next_step "Install python3 on this host so structured verification checks can run"
fi

if [ "$NATS_ONLY" = true ]; then
    emit_info "host.mysql" "skipped host mysql CLI check (--nats-only mode)"
elif [ "$HAS_MYSQL_CLIENT" = true ]; then
    emit_pass "host.mysql" "host mysql CLI is available for direct non-Docker database verification"
elif [ "$DB_ONLY" = true ]; then
    mark_failure "NOT VERIFIED" "host.mysql" "host mysql CLI is not installed (required for --db-only direct host-Bash MySQL verification)"
    add_next_step "Install mysql-client (or mariadb-client) on this host to enable direct host-Bash MySQL verification"
else
    emit_info "host.mysql" "host mysql CLI is not installed; Stage 4 will rely on Docker zatca-check only"
fi

if [ "$DB_ONLY" = true ]; then
    emit_info "host.curl" "skipped curl/directory/NATS port checks (--db-only mode)"
elif [ "$NATS_ONLY" = true ]; then
    emit_info "host.curl" "skipped curl/directory/NATS container checks (--nats-only mode)"
else
    if [ "$HAS_CURL" = true ]; then
        emit_pass "host.curl" "curl is available"
    else
        mark_failure "NOT VERIFIED" "host.curl" "curl is unavailable (required for /healthz and /jsz checks)"
        add_next_step "Install curl on this host"
    fi

    NATS_DATA_ROOT="${ZATCA_NATS_DATA_ROOT:-/opt/zatca-nats}"
    if [ -d "$NATS_DATA_ROOT" ]; then
        if [ -w "$NATS_DATA_ROOT" ]; then
            emit_pass "host.path.nats_data" "JetStream data directory exists and is writable ($(safe_display_value "$NATS_DATA_ROOT"))"
        else
            emit_warn "host.path.nats_data" "JetStream data directory exists but is not writable by current user ($(safe_display_value "$NATS_DATA_ROOT"))"
        fi
    else
        emit_info "host.path.nats_data" "JetStream data directory does not exist yet ($(safe_display_value "$NATS_DATA_ROOT"); setup-zatca-daemon.sh creates it on start)"
    fi

    if [ -n "${ZATCA_DAEMON_SOURCE_DIR:-}" ]; then
        if [ -d "$ZATCA_DAEMON_SOURCE_DIR" ]; then
            emit_pass "host.path.daemon_source" "ZATCA_DAEMON_SOURCE_DIR exists ($(safe_display_value "$ZATCA_DAEMON_SOURCE_DIR"))"
        else
            emit_warn "host.path.daemon_source" "ZATCA_DAEMON_SOURCE_DIR does not exist ($(safe_display_value "$ZATCA_DAEMON_SOURCE_DIR"); required for rebuild-zatca-daemon.sh)"
        fi
    fi
    if [ -n "${ZATCA_DAEMON_SDK_CONTEXT:-}" ]; then
        if [ -d "$ZATCA_DAEMON_SDK_CONTEXT" ]; then
            emit_pass "host.path.sdk_context" "ZATCA_DAEMON_SDK_CONTEXT exists ($(safe_display_value "$ZATCA_DAEMON_SDK_CONTEXT"))"
        else
            emit_warn "host.path.sdk_context" "ZATCA_DAEMON_SDK_CONTEXT does not exist ($(safe_display_value "$ZATCA_DAEMON_SDK_CONTEXT"); required for rebuild-zatca-daemon.sh)"
        fi
    fi
fi

LEGACY_NATS_CONTAINER="${NATS_CONTAINER_NAME:-nats}"
CONFIGURED_NATS_PORT="${ZATCA_NATS_PORT:-4222}"
if [ "$DB_ONLY" != true ] && [ "$NATS_ONLY" != true ] && [ "$HAS_DOCKER" = true ] && [ -n "$RUNNING_CONTAINER_NAMES" ] &&
    printf '%s\n' "$RUNNING_CONTAINER_NAMES" | grep -qxF "$LEGACY_NATS_CONTAINER"; then
    legacy_port="$(docker port "$LEGACY_NATS_CONTAINER" 4222/tcp 2>/dev/null | awk -F: 'NR == 1 {print $NF; exit}' || true)"
    if [ -n "$legacy_port" ] && [ "$legacy_port" = "$CONFIGURED_NATS_PORT" ]; then
        mark_failure "FAIL" "host.nats_port_conflict" \
            "legacy standalone NATS container '${LEGACY_NATS_CONTAINER}' owns host port ${CONFIGURED_NATS_PORT}; it conflicts with embedded NATS in zatca-daemon"
        add_next_step "Stop and remove the legacy standalone NATS container before starting zatca-daemon: docker rm -f ${LEGACY_NATS_CONTAINER}"
    else
        emit_info "host.nats_port_conflict" "legacy NATS container '${LEGACY_NATS_CONTAINER}' is running on a different port (${legacy_port:-none})"
    fi
elif [ "$DB_ONLY" != true ] && [ "$NATS_ONLY" != true ] && [ "$HAS_DOCKER" = true ]; then
    emit_pass "host.nats_port_conflict" "no running legacy standalone NATS container ('${LEGACY_NATS_CONTAINER}') conflicts with ZATCA_NATS_PORT"
fi

# =============================================================================
# Stage 3: Compose Resolution, Container Runtime, Image & Env Parity
# =============================================================================
emit_stage "Stage 3/6: Compose Resolution, Container Runtime, Image & Env Parity"

COMPOSE_FILE="${ZATCA_DAEMON_COMPOSE_FILE:-${REPO_DIR}/dashboard/docker-compose.zatca.yml}"
CONTAINER="${ZATCA_DAEMON_CONTAINER:-zatca-daemon}"
compose_json=""
running_env_json=""
COMPOSE_MONITOR_BIND_BAD=false
RUNNING_MONITOR_BIND_BAD=false
COMPOSE_MONITOR_BIND_DISPLAY="unavailable"
RUNNING_MONITOR_BIND_DISPLAY="unavailable"
CONTAINER_IPS_DISPLAY="unavailable"
CONTAINER_RUNNING=false
CONTAINER_EXISTS=false
CONFIGURED_IMAGE_ID=""
RUNNING_IMAGE_ID=""
RECREATE_REASONS=()

if [ "$DB_ONLY" = true ]; then
    emit_info "compose.resolved" "skipped Docker Compose, container, image, and parity checks (--db-only mode)"
elif [ "$NATS_ONLY" = true ]; then
    emit_info "compose.resolved" "skipped Docker Compose, container, image, and parity checks (--nats-only mode)"
elif [ "$DAEMON_ENABLED" != true ]; then
    emit_info "compose.resolved" "skipped daemon Compose, container, image, and parity checks because ZATCA_DAEMON_ENABLED is disabled"
else
    if [ ! -f "$COMPOSE_FILE" ]; then
        mark_failure "NOT VERIFIED" "compose.resolved" "daemon Compose file is unavailable ($(safe_display_value "$COMPOSE_FILE"))"
        add_next_step "Ensure dashboard/docker-compose.zatca.yml exists or fix ZATCA_DAEMON_COMPOSE_FILE in ${CONFIG_FILE}"
    elif [ "$HAS_DOCKER" = true ]; then
        COMPOSE_ERR_FILE="$(mktemp 2>/dev/null || true)"
        [ -z "$COMPOSE_ERR_FILE" ] || chmod 600 "$COMPOSE_ERR_FILE" 2>/dev/null || true
        if compose_json="$(
            (
                if [ -f "${SCRIPT_DIR}/lib.sh" ]; then
                    # shellcheck disable=SC1091
                    source "${SCRIPT_DIR}/lib.sh"
                    openobserve_export_zatca_env_readonly >/dev/null 2>&1 || true
                fi
                docker compose --env-file "$CONFIG_FILE" -f "$COMPOSE_FILE" \
                    --profile zatca config --format json
            ) 2>"${COMPOSE_ERR_FILE:-/dev/null}"
        )"; then
            emit_pass "compose.resolved" "daemon Compose environment resolved"
        else
            redacted_compose_err=""
            if [ -n "$COMPOSE_ERR_FILE" ] && [ -s "$COMPOSE_ERR_FILE" ]; then
                redacted_compose_err="$(head -n 3 "$COMPOSE_ERR_FILE" | redact_stdin | tr '\n' ' ' | sed 's/  */ /g; s/^ //; s/ $//')"
            fi
            if [ -n "$redacted_compose_err" ]; then
                mark_failure "NOT VERIFIED" "compose.resolved" "daemon Compose environment could not be resolved (${redacted_compose_err})"
            else
                mark_failure "NOT VERIFIED" "compose.resolved" "daemon Compose environment could not be resolved"
            fi
            compose_json=""
            add_next_step "Resolve Compose errors with: docker compose --env-file ${CONFIG_FILE} -f ${COMPOSE_FILE} --profile zatca config"
        fi
    else
        mark_failure "NOT VERIFIED" "compose.resolved" "Docker is unavailable for Compose resolution"
    fi

    # Compare Bash-sourced config values vs Compose-resolved values & check Compose NATS_MONITOR_HOST
    if [ -n "$compose_json" ] && [ "$HAS_PYTHON" = true ]; then
        py_compose_audit=""
        IFS= read -r -d '' py_compose_audit <<'PY' || true
import ipaddress
import json
import os
import re
import sys

cfg_path, verbose_str, secrets_path = sys.argv[1:4]
verbose = verbose_str == "true"

secrets = []
if secrets_path and os.path.isfile(secrets_path):
    try:
        with open(secrets_path, "r", encoding="utf-8", errors="replace") as fh:
            secrets = [line.rstrip("\n") for line in fh if len(line.rstrip("\n")) >= 4]
    except OSError:
        secrets = []
secrets.sort(key=len, reverse=True)

secret_env_keys = {
    "DB_PASS", "ADMIN_DB_PASS", "ENCRYPT_KEY", "NATS_PASSWORD", "MONITOR_PASS", "SMTP_PASS",
    "OTEL_EXPORTER_OTLP_HEADERS", "ZATCA_OTEL_EXPORTER_OTLP_HEADERS", "METRICS_TOKEN",
}
secret_key_re = re.compile(r"(?:PASS|PASSWORD|SECRET|TOKEN|ENCRYPT_KEY)", re.IGNORECASE)

def is_secret(k):
    return k in secret_env_keys or bool(secret_key_re.search(k))

def safe_val(v, allow_at=False):
    if v == "":
        return "(empty)"
    if any(ord(c) < 32 or ord(c) == 127 for c in v):
        return "[REDACTED]"
    if not allow_at and "@" in v:
        return "[REDACTED]"
    for s in secrets:
        if s in v:
            return "[REDACTED]"
    return v[:157] + "..." if len(v) > 160 else v

try:
    doc = json.load(sys.stdin)
    env_map = doc["services"]["zatca-daemon"]["environment"]
    if not isinstance(env_map, dict):
        raise ValueError("not dict")
except Exception:
    print("INVALID")
    raise SystemExit(0)

# Read raw lines of config.env to see if a mismatched source key has interpolation/quoting hazards
raw_lines = {}
try:
    with open(cfg_path, "r", encoding="utf-8", errors="replace") as fh:
        for raw_line in fh:
            s = raw_line.rstrip("\r\n").lstrip()
            if not s or s.startswith("#"):
                continue
            if s.startswith("export "):
                s = s[7:].lstrip()
            if "=" in s:
                k, rv = s.split("=", 1)
                raw_lines[k.strip()] = rv
except OSError:
    pass

# Expected mapping from config.env -> compose daemon environment
mapping = [
    ("DB_USER", "ZATCA_DB_USER", ""),
    ("DB_PASS", "ZATCA_DB_PASSWORD", ""),
    ("DB_HOST", "MYSQL_HOST", "host.docker.internal"),
    ("DB_PORT", "MYSQL_PORT", "3306"),
    ("MASTER_DB", "MYSQL_MASTER_DB", "zatca_master"),
    ("TENANT_NAME_PREFIX", "TENANT_NAME_PREFIX", ""),
    ("TENANT_DB_PREFIX", "TENANT_DB_PREFIX", ""),
    ("ADMIN_DB_USER", "ZATCA_ADMIN_DB_USER", ""),
    ("ADMIN_DB_PASS", "ZATCA_ADMIN_DB_PASSWORD", ""),
    ("ADMIN_DB_HOST", "ZATCA_ADMIN_DB_HOST", ""),
    ("ENCRYPT_KEY", "ZATCA_ENCRYPT_KEY", ""),
    ("NATS_USER", "NATS_USER", ""),
    ("NATS_PASSWORD", "NATS_PASSWORD", ""),
    ("NATS_PRIVATE_NETWORK_ONLY", "NATS_PRIVATE_NETWORK_ONLY", ""),
    ("NATS_PRIVATE_NETWORK_FIREWALL_CONFIRMED", "NATS_PRIVATE_NETWORK_FIREWALL_CONFIRMED", "false"),
    ("NATS_SHARED_CREDENTIALS_ACKNOWLEDGED", "NATS_SHARED_CREDENTIALS_ACKNOWLEDGED", "false"),
    ("NATS_SHARED_CREDENTIALS_APPROVAL_ID", "NATS_SHARED_CREDENTIALS_APPROVAL_ID", ""),
    ("NATS_SHARED_CREDENTIALS_EXPIRES", "NATS_SHARED_CREDENTIALS_EXPIRES", ""),
    ("MONITOR_PASS", "ZATCA_MONITOR_PASSWORD", ""),
    ("NATS_MONITOR_PRIVATE_NETWORK_ONLY", "NATS_PRIVATE_NETWORK_ONLY", ""),
    ("SMTP_HOST", "ZATCA_SMTP_HOST", "host.docker.internal"),
    ("SMTP_PORT", "ZATCA_SMTP_PORT", "25"),
    ("SMTP_USER", "ZATCA_SMTP_USER", ""),
    ("SMTP_PASS", "ZATCA_SMTP_PASSWORD", ""),
    ("SMTP_FROM", "ZATCA_SMTP_FROM", "zatca-daemon@localhost"),
]

interp_hazards = []
nonhazard_diffs = []
for compose_k, cfg_k, default_v in mapping:
    if compose_k not in env_map:
        continue
    c_val = env_map[compose_k]
    if c_val is None:
        c_val = ""
    elif not isinstance(c_val, str):
        c_val = str(c_val)
    b_val = os.environ.get(cfg_k, "")
    if b_val == "":
        b_val = default_v
    if c_val != b_val:
        raw_v = raw_lines.get(cfg_k, "")
        has_syntax_hazard = (
            "$" in raw_v
            or "'" in raw_v
            or '"' in raw_v
            or "\\" in raw_v
            or "#" in raw_v
            or (raw_v != raw_v.rstrip(" \t"))
        )
        if has_syntax_hazard:
            interp_hazards.append(f"{compose_k}({cfg_k})")
        else:
            nonhazard_diffs.append(compose_k)

if interp_hazards:
    print("INTERP_FAIL\t" + ", ".join(interp_hazards))
elif nonhazard_diffs:
    print("INTERP_WARN\t" + ", ".join(nonhazard_diffs))
else:
    print("INTERP_PASS\t" + str(len(mapping)))

# Check Compose NATS_MONITOR_HOST
mon_host = env_map.get("NATS_MONITOR_HOST")
if not isinstance(mon_host, str) or not mon_host.strip():
    print("MONITOR_BAD\tunset\tNATS_MONITOR_HOST is unset in Compose (daemon defaults to 127.0.0.1 inside container, causing host curl error 56)")
else:
    mh = mon_host.strip()
    is_loopback = mh.casefold() == "localhost"
    if not is_loopback:
        addr = mh[1:-1] if mh.startswith("[") and mh.endswith("]") else mh
        try:
            is_loopback = ipaddress.ip_address(addr).is_loopback
        except ValueError:
            is_loopback = False
    if is_loopback:
        print(f"MONITOR_BAD\t{safe_val(mh)}\tNATS_MONITOR_HOST={safe_val(mh)} binds monitor to container loopback only, breaking host port mapping (causes curl error 56)")
    else:
        print(f"MONITOR_OK\t{safe_val(mh)}\tCompose sets NATS_MONITOR_HOST={safe_val(mh)} inside container (host port remains 127.0.0.1-only)")

if verbose:
    for k in sorted(env_map.keys()):
        v = "" if env_map[k] is None else str(env_map[k])
        if is_secret(k):
            disp = "[REDACTED]" if v else "(empty)"
        else:
            disp = safe_val(v, allow_at=(k == "SMTP_FROM"))
        print(f"ENV_ROW\t{k}\t{disp}")
PY
        compose_audit="$(
            printf '%s' "$compose_json" | python3 -c "$py_compose_audit" "$SELECTED_CONFIG_FILE" "$VERBOSE" "$SECRETS_FILE" 2>/dev/null || true
        )"

        while IFS=$'\t' read -r tag col1 col2; do
            case "$tag" in
                INTERP_PASS)
                    emit_pass "config.interpolation" "Bash-sourced config and Compose-resolved daemon environment match (${col1} mapped keys checked)"
                    ;;
                INTERP_WARN)
                    emit_warn "compose.override" "Compose resolved different value(s) than sourced config.env for: ${col1}"
                    ;;
                INTERP_FAIL)
                    mark_failure "FAIL" "config.interpolation" \
                        "Bash and Docker Compose resolved different values for ${col1} (likely unescaped '\$', quotes, or '#' in ${CONFIG_FILE}; values withheld)"
                    add_next_step "Inspect quoting/'\$' escaping in ${CONFIG_FILE} for ${col1} so Bash and Docker Compose resolve identical values, then recreate zatca-daemon"
                    ;;
                MONITOR_OK)
                    COMPOSE_MONITOR_BIND_DISPLAY="$col1"
                    emit_pass "compose.monitor_bind" "$col2"
                    ;;
                MONITOR_BAD)
                    COMPOSE_MONITOR_BIND_BAD=true
                    COMPOSE_MONITOR_BIND_DISPLAY="$col1"
                    mark_failure "FAIL" "compose.monitor_bind" "$col2"
                    add_next_step "Ensure dashboard/docker-compose.zatca.yml sets NATS_MONITOR_HOST: \"0.0.0.0\" under &zatca-daemon-environment (host mapping stays 127.0.0.1-only), then recreate zatca-daemon"
                    ;;
                ENV_ROW)
                    emit_info "compose.env" "${col1}=${col2}"
                    ;;
            esac
        done <<< "$compose_audit"
    fi

    # Inspect running container state & optional details
    if [ "$HAS_DOCKER" = true ]; then
        if container_state="$(docker inspect --format '{{.State.Running}}' "$CONTAINER" 2>/dev/null)"; then
            CONTAINER_EXISTS=true
            if [ "$container_state" = true ]; then
                CONTAINER_RUNNING=true
                emit_pass "daemon.container" "configured daemon container '${CONTAINER}' is running"
            else
                mark_failure "FAIL" "daemon.container" "configured daemon container '${CONTAINER}' exists but is not running (running=${container_state})"
                RECREATE_REASONS+=("start stopped container")
            fi

            # Best-effort container metadata (health, restarts, networks/IPs, extra_hosts)
            if [ "$HAS_PYTHON" = true ]; then
                state_json="$(docker inspect --format '{{json .State}}' "$CONTAINER" 2>/dev/null || true)"
                nets_json="$(docker inspect --format '{{json .NetworkSettings.Networks}}' "$CONTAINER" 2>/dev/null || true)"
                extra_hosts_json="$(docker inspect --format '{{json .HostConfig.ExtraHosts}}' "$CONTAINER" 2>/dev/null || true)"
                restarts_raw="$(docker inspect --format '{{.RestartCount}}' "$CONTAINER" 2>/dev/null || true)"
                container_meta="$(
                    python3 - "$state_json" "$nets_json" "$extra_hosts_json" "$restarts_raw" <<'PY' 2>/dev/null || true
import json
import sys

state_s, nets_s, extra_s, restarts_s = sys.argv[1:5]
parts = []
ips = []
warn_restarts = None

try:
    st = json.loads(state_s)
    if isinstance(st, dict):
        if st.get("Status"):
            parts.append("status=" + str(st["Status"]))
        health = st.get("Health")
        if isinstance(health, dict) and health.get("Status"):
            parts.append("health=" + str(health["Status"]))
        if st.get("OOMKilled") is True:
            parts.append("oom_killed=true")
            warn_restarts = "container was OOMKilled"
except Exception:
    pass

if restarts_s.isdigit():
    r = int(restarts_s)
    parts.append(f"restarts={r}")
    if r > 0 and not warn_restarts:
        warn_restarts = f"container has restarted {r} time(s)"

try:
    nets = json.loads(nets_s)
    if isinstance(nets, dict) and nets:
        net_desc = []
        for n_name, n_info in sorted(nets.items()):
            ip = (n_info or {}).get("IPAddress") or ""
            if ip:
                ips.append(ip)
                net_desc.append(f"{n_name}={ip}")
            else:
                net_desc.append(n_name)
        parts.append("networks=" + ",".join(net_desc))
except Exception:
    pass

try:
    eh = json.loads(extra_s)
    if isinstance(eh, list) and eh:
        parts.append("extra_hosts=" + ",".join(str(x) for x in eh))
except Exception:
    pass

if parts:
    print("DETAILS\t" + " ".join(parts))
if ips:
    print("IPS\t" + ",".join(ips))
if warn_restarts:
    print("WARN\t" + warn_restarts)
PY
                )"
                while IFS=$'\t' read -r mtag mval; do
                    case "$mtag" in
                        DETAILS) emit_info "daemon.container.details" "$mval" ;;
                        IPS) CONTAINER_IPS_DISPLAY="$mval" ;;
                        WARN) emit_warn "daemon.container.restarts" "$mval; inspect container logs" ;;
                    esac
                done <<< "$container_meta"
            fi
        else
            mark_failure "NOT VERIFIED" "daemon.container" "configured daemon container '${CONTAINER}' could not be inspected (not created or Docker error)"
            add_next_step "Start the ZATCA daemon: bash scripts/setup-zatca-daemon.sh --config ${CONFIG_FILE}"
        fi

        # Inspect running container environment & check running NATS_MONITOR_HOST + env.parity
        if running_env_json="$(
            docker inspect --format '{{json .Config.Env}}' "$CONTAINER" 2>/dev/null
        )"; then
            append_running_env_secrets "$running_env_json"

            # Check running container NATS_MONITOR_HOST directly
            if [ "$HAS_PYTHON" = true ]; then
                py_running_mon=""
                IFS= read -r -d '' py_running_mon <<'PY' || true
import ipaddress
import json
import sys

try:
    items = json.load(sys.stdin)
except Exception:
    raise SystemExit(0)
if not isinstance(items, list):
    raise SystemExit(0)
env = {}
for item in items:
    if isinstance(item, str) and "=" in item:
        k, v = item.split("=", 1)
        env[k] = v

mh = env.get("NATS_MONITOR_HOST", "").strip()
if not mh:
    print("BAD\tunset\trunning container has NATS_MONITOR_HOST unset (defaults to 127.0.0.1 inside container; host /healthz and /jsz fail with curl error 56)")
else:
    is_loopback = mh.casefold() == "localhost"
    if not is_loopback:
        addr = mh[1:-1] if mh.startswith("[") and mh.endswith("]") else mh
        try:
            is_loopback = ipaddress.ip_address(addr).is_loopback
        except ValueError:
            is_loopback = False
    if is_loopback:
        print(f"BAD\t{mh}\trunning container sets NATS_MONITOR_HOST={mh} (loopback-only inside container; host /healthz and /jsz fail with curl error 56)")
    else:
        print(f"OK\t{mh}\trunning container binds monitor on NATS_MONITOR_HOST={mh}")
PY
                running_mon_check="$(
                    printf '%s' "$running_env_json" | python3 -c "$py_running_mon" 2>/dev/null || true
                )"
                if [ -n "$running_mon_check" ]; then
                    IFS=$'\t' read -r mon_status mon_val mon_msg <<< "$running_mon_check"
                    RUNNING_MONITOR_BIND_DISPLAY="$(safe_display_value "$mon_val")"
                    if [ "$mon_status" = "OK" ]; then
                        emit_pass "daemon.monitor_bind" "$mon_msg"
                    else
                        RUNNING_MONITOR_BIND_BAD=true
                        mark_failure "FAIL" "daemon.monitor_bind" "$mon_msg"
                        RECREATE_REASONS+=("apply NATS_MONITOR_HOST=0.0.0.0")
                    fi
                fi
            fi

            if [ -n "$compose_json" ] && [ "$HAS_PYTHON" = true ]; then
                py_parity=""
                IFS= read -r -d '' py_parity <<'PY' || true
import json
import os
import re
import sys

secrets_path = sys.argv[1]
secrets = []
if secrets_path and os.path.isfile(secrets_path):
    try:
        with open(secrets_path, "r", encoding="utf-8", errors="replace") as fh:
            secrets = [line.rstrip("\n") for line in fh if len(line.rstrip("\n")) >= 4]
    except OSError:
        secrets = []
secrets.sort(key=len, reverse=True)

secret_keys = {
    "DB_PASS", "ADMIN_DB_PASS", "ENCRYPT_KEY", "NATS_PASSWORD", "MONITOR_PASS", "SMTP_PASS",
    "OTEL_EXPORTER_OTLP_HEADERS", "ZATCA_OTEL_EXPORTER_OTLP_HEADERS", "METRICS_TOKEN",
}
secret_key_re = re.compile(r"(?:PASS|PASSWORD|PASSWD|SECRET|TOKEN|ENCRYPT_KEY|PRIVATE_KEY|API_KEY)", re.IGNORECASE)

def is_secret(k):
    return k in secret_keys or bool(secret_key_re.search(k))

def safe_nonsecret(v, allow_at=False):
    if v is None or v == "":
        return "(empty)"
    if any(ord(c) < 32 or ord(c) == 127 for c in v):
        return "[REDACTED]"
    if not allow_at and "@" in v:
        return "[REDACTED]"
    for s in secrets:
        if s in v:
            return "[REDACTED]"
    return v[:157] + "..." if len(v) > 160 else v

def invalid():
    print("INVALID")
    raise SystemExit(0)

parts = sys.stdin.buffer.read().split(b"\0")
if len(parts) != 2:
    invalid()
try:
    compose = json.loads(parts[0])
    running = json.loads(parts[1])
except (TypeError, ValueError):
    invalid()

try:
    mapped = compose["services"]["zatca-daemon"]["environment"]
except (KeyError, TypeError):
    invalid()
if not isinstance(mapped, dict) or not mapped:
    invalid()

key_pattern = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*$")
expected = {}
for key, value in mapped.items():
    if not isinstance(key, str) or not key_pattern.fullmatch(key):
        invalid()
    if not isinstance(value, str):
        invalid()
    expected[key] = value

if not isinstance(running, list):
    invalid()
actual = {}
for item in running:
    if not isinstance(item, str):
        invalid()
    key, separator, value = item.partition("=")
    if not separator or not key_pattern.fullmatch(key) or key in actual:
        invalid()
    actual[key] = value

mismatched = sorted(key for key, value in expected.items() if actual.get(key) != value)
if not mismatched:
    print(f"MATCH\t{len(expected)}")
else:
    print("MISMATCH\t" + "\t".join(mismatched))
    for k in mismatched:
        if is_secret(k):
            print(f"DIFF_SECRET\t{k}")
        else:
            exp_s = safe_nonsecret(expected.get(k, ""), allow_at=(k == "SMTP_FROM"))
            act_s = safe_nonsecret(actual.get(k), allow_at=(k == "SMTP_FROM")) if k in actual else "(unset)"
            print(f"DIFF_PLAIN\t{k}\t{exp_s}\t{act_s}")
PY
                if parity_result="$(
                    printf '%s\0%s' "$compose_json" "$running_env_json" |
                        python3 -c "$py_parity" "$SECRETS_FILE"
                )"; then
                    first_line="$(printf '%s\n' "$parity_result" | head -n 1)"
                    case "$first_line" in
                        MATCH$'\t'*)
                            key_count="${first_line#MATCH$'\t'}"
                            emit_pass "env.parity" "every mapped daemon setting matches the running container (${key_count} keys checked)"
                            ;;
                        MISMATCH$'\t'*)
                            mismatch_keys="${first_line#MISMATCH$'\t'}"
                            mismatch_keys="${mismatch_keys//$'\t'/, }"
                            mark_failure "FAIL" "env.parity" "mismatched keys: ${mismatch_keys}"
                            while IFS=$'\t' read -r dtag dk de da; do
                                case "$dtag" in
                                    DIFF_PLAIN)
                                        emit_info "env.parity.diff" "${dk}: expected=${de} actual=${da}"
                                        ;;
                                    DIFF_SECRET)
                                        emit_info "env.parity.diff" "${dk}: secret value differs between selected config and running container (values withheld)"
                                        ;;
                                esac
                            done <<< "$parity_result"
                            RECREATE_REASONS+=("sync running container env with ${CONFIG_FILE}")
                            ;;
                        *)
                            mark_failure "NOT VERIFIED" "env.parity" "Compose or container environment evidence is malformed"
                            ;;
                    esac
                else
                    mark_failure "NOT VERIFIED" "env.parity" "environment parity comparison could not be completed"
                fi
            else
                mark_failure "NOT VERIFIED" "env.parity" "Compose environment is unavailable for comparison"
            fi
        else
            mark_failure "NOT VERIFIED" "env.parity" "running daemon environment could not be inspected"
        fi
    fi

    # Image identity & OCI revision provenance
    is_valid_image_id() {
        [[ "$1" =~ ^sha256:[0-9a-f]{64}$ ]]
    }

    read_safe_image_revision() {
        local image="$1" revision
        if revision="$(
            docker image inspect \
                --format '{{index .Config.Labels "org.opencontainers.image.revision"}}' \
                "$image" 2>/dev/null
        )" && [[ "$revision" =~ ^[[:xdigit:]]{7,40}$ ]]; then
            printf '%s' "${revision,,}"
        else
            printf 'unavailable'
        fi
    }

    CONFIGURED_IMAGE_ID_DISPLAY="unavailable"
    RUNNING_IMAGE_ID_DISPLAY="unavailable"
    CONFIGURED_IMAGE_REVISION="unavailable"
    RUNNING_IMAGE_REVISION="unavailable"

    if [ "$HAS_DOCKER" = true ] && [ -n "${ZATCA_DAEMON_IMAGE:-}" ]; then
        if CONFIGURED_IMAGE_ID="$(
            docker image inspect --format '{{.Id}}' "$ZATCA_DAEMON_IMAGE" 2>/dev/null
        )"; then
            if is_valid_image_id "$CONFIGURED_IMAGE_ID"; then
                CONFIGURED_IMAGE_ID_DISPLAY="$CONFIGURED_IMAGE_ID"
                CONFIGURED_IMAGE_REVISION="$(read_safe_image_revision "$CONFIGURED_IMAGE_ID")"
            else
                CONFIGURED_IMAGE_ID=""
                mark_failure "NOT VERIFIED" "daemon.image" "configured daemon image returned an invalid image ID"
            fi
        else
            mark_failure "NOT VERIFIED" "daemon.image" "configured daemon image '$(safe_display_value "$ZATCA_DAEMON_IMAGE")' is unavailable locally"
            add_next_step "Build or pull the configured daemon image ($(safe_display_value "$ZATCA_DAEMON_IMAGE")), e.g. bash scripts/rebuild-zatca-daemon.sh --config ${CONFIG_FILE}"
        fi
    elif [ -z "${ZATCA_DAEMON_IMAGE:-}" ]; then
        mark_failure "NOT VERIFIED" "daemon.image" "ZATCA_DAEMON_IMAGE is not set in ${CONFIG_FILE}"
    fi

    if [ "$HAS_DOCKER" = true ]; then
        if RUNNING_IMAGE_ID="$(
            docker inspect --format '{{.Image}}' "$CONTAINER" 2>/dev/null
        )"; then
            if is_valid_image_id "$RUNNING_IMAGE_ID"; then
                RUNNING_IMAGE_ID_DISPLAY="$RUNNING_IMAGE_ID"
                RUNNING_IMAGE_REVISION="$(read_safe_image_revision "$RUNNING_IMAGE_ID")"
            else
                RUNNING_IMAGE_ID=""
                mark_failure "NOT VERIFIED" "daemon.image" "running daemon returned an invalid image ID"
            fi
        else
            mark_failure "NOT VERIFIED" "daemon.image" "running daemon image could not be inspected"
        fi
    fi

    emit_info "daemon.image.provenance" \
        "configured_id=${CONFIGURED_IMAGE_ID_DISPLAY} configured_revision=${CONFIGURED_IMAGE_REVISION} running_id=${RUNNING_IMAGE_ID_DISPLAY} running_revision=${RUNNING_IMAGE_REVISION}"

    if [ -n "$CONFIGURED_IMAGE_ID" ] && [ -n "$RUNNING_IMAGE_ID" ]; then
        if [ "$CONFIGURED_IMAGE_ID" = "$RUNNING_IMAGE_ID" ]; then
            emit_pass "daemon.image" "configured image matches the running daemon image"
        else
            mark_failure "FAIL" "daemon.image" "configured image does not match the running daemon image"
            emit_hint "daemon.image" "configured and running image IDs differ; matching source revision labels do not prove identical image artifacts. Run scripts/rebuild-zatca-daemon.sh, then rerun scripts/verify-zatca-environment.sh"
            add_next_step "Align the running daemon image with the configured image: bash scripts/rebuild-zatca-daemon.sh --config ${CONFIG_FILE} (or bash scripts/setup-zatca-daemon.sh --config ${CONFIG_FILE} --recreate if the image is already built)"
        fi
    fi

    if [ "${#RECREATE_REASONS[@]}" -gt 0 ]; then
        recreate_summary="${RECREATE_REASONS[0]}"
        for ((ri = 1; ri < ${#RECREATE_REASONS[@]}; ri++)); do
            recreate_summary="${recreate_summary}; ${RECREATE_REASONS[$ri]}"
        done
        add_next_step "Recreate the ZATCA daemon (${recreate_summary}): bash scripts/setup-zatca-daemon.sh --config ${CONFIG_FILE} --recreate"
    fi
fi

# =============================================================================
# Stage 4: Database Target, Docker Verifier & Direct Host-Bash MySQL Verification
# =============================================================================
emit_stage "Stage 4/6: Database Target & Live MySQL Verification"

database_target_output=$'unavailable\tunavailable\tunavailable\tunavailable\tunavailable\tunavailable'
if [ "$NATS_ONLY" = true ]; then
    emit_info "database.verify" "skipped database target, Docker zatca-check, and direct host-Bash MySQL probes (--nats-only mode)"
elif [ "$DB_ONLY" = true ]; then
    raw_db_host="${MYSQL_HOST:-host.docker.internal}"
    raw_db_port="${MYSQL_PORT:-3306}"
    db_only_class="custom_host_redacted"
    case "${raw_db_host,,}" in
        host.docker.internal) db_only_class="host_gateway" ;;
        localhost|127.0.0.1|::1|"[::1]") db_only_class="container_loopback" ;;
    esac
    db_only_port="unavailable"
    if is_valid_port "$raw_db_port"; then
        db_only_port="$raw_db_port"
    fi
    db_only_host="$(safe_display_value "$raw_db_host")"
    db_only_user="$(safe_display_value "${ZATCA_DB_USER:-}")"
    [ "$db_only_user" = "(empty)" ] && db_only_user="unavailable"
    db_only_master="$(safe_display_value "${MYSQL_MASTER_DB:-zatca_master}")"
    db_only_admin="none"
    if [ -n "${ZATCA_ADMIN_DB_USER:-}" ]; then
        db_only_admin="$(safe_display_value "$ZATCA_ADMIN_DB_USER")"
    fi
    database_target_output="$(printf '%s\t%s\t%s\t%s\t%s\t%s' \
        "$db_only_class" "$db_only_port" "$db_only_host" "$db_only_user" "$db_only_master" "$db_only_admin")"
elif [ -n "$compose_json" ] && [ "$HAS_PYTHON" = true ]; then
    py_db_target=""
    IFS= read -r -d '' py_db_target <<'PY' || true
import ipaddress
import json
import os
import re
import sys

secrets_path = sys.argv[1]
secrets = []
if secrets_path and os.path.isfile(secrets_path):
    try:
        with open(secrets_path, "r", encoding="utf-8", errors="replace") as fh:
            secrets = [line.rstrip("\n") for line in fh if len(line.rstrip("\n")) >= 4]
    except OSError:
        secrets = []
secrets.sort(key=len, reverse=True)

def safe_ident(v):
    if not isinstance(v, str) or not v.strip():
        return "unavailable"
    s = v.strip()
    if any(ord(c) < 32 or ord(c) == 127 for c in s) or "@" in s:
        return "[REDACTED]"
    for sec in secrets:
        if sec in s:
            return "[REDACTED]"
    return s[:128]

def unavailable():
    print("unavailable\tunavailable\tunavailable\tunavailable\tunavailable\tunavailable")

try:
    document = json.load(sys.stdin)
except json.JSONDecodeError:
    unavailable()
    raise SystemExit(0)

services = document.get("services") if isinstance(document, dict) else None
service = services.get("zatca-daemon") if isinstance(services, dict) else None
environment = service.get("environment") if isinstance(service, dict) else None
if not isinstance(environment, dict):
    unavailable()
    raise SystemExit(0)

host = environment.get("DB_HOST")
if not isinstance(host, str) or not host.strip():
    target_class = "unavailable"
    safe_host = "unavailable"
else:
    host = host.strip()
    safe_host = safe_ident(host)
    if host.casefold() == "host.docker.internal":
        target_class = "host_gateway"
    elif host.casefold() == "localhost":
        target_class = "container_loopback"
    else:
        address = host[1:-1] if host.startswith("[") and host.endswith("]") else host
        try:
            is_loopback = ipaddress.ip_address(address).is_loopback
        except ValueError:
            is_loopback = False
        target_class = "container_loopback" if is_loopback else "custom_host_redacted"

port = environment.get("DB_PORT")
if type(port) is int:
    numeric_port = port
elif isinstance(port, str) and re.fullmatch(r"[0-9]{1,5}", port):
    numeric_port = int(port)
else:
    numeric_port = None
safe_port = str(numeric_port) if numeric_port is not None and 1 <= numeric_port <= 65535 else "unavailable"
safe_user = safe_ident(environment.get("DB_USER"))
safe_master = safe_ident(environment.get("MASTER_DB"))
admin_u = environment.get("ADMIN_DB_USER")
safe_admin = safe_ident(admin_u) if isinstance(admin_u, str) and admin_u.strip() else "none"
print("%s\t%s\t%s\t%s\t%s\t%s" % (target_class, safe_port, safe_host, safe_user, safe_master, safe_admin))
PY
    if parsed_database_target="$(
        printf '%s' "$compose_json" | python3 -c "$py_db_target" "$SECRETS_FILE"
    )" 2>/dev/null; then
        [ -z "$parsed_database_target" ] || database_target_output="$parsed_database_target"
    fi
fi

IFS=$'\t' read -r database_target_class database_target_port database_target_host database_target_user database_target_master database_target_admin <<< "$database_target_output"
case "$database_target_class" in
    host_gateway|container_loopback|custom_host_redacted|unavailable) ;;
    *) database_target_class="unavailable"; database_target_port="unavailable" ;;
esac
if [ "$database_target_port" != "unavailable" ] && ! is_valid_port "$database_target_port"; then
    database_target_port="unavailable"
fi
if [ "$database_target_class" = "unavailable" ]; then
    database_target_port="unavailable"
fi

if [ "$NATS_ONLY" != true ]; then
    emit_info "database.target" "class=${database_target_class} port=${database_target_port}"
    emit_info "database.target.details" \
        "user=${database_target_user} host=${database_target_host} port=${database_target_port} master_db=${database_target_master} admin_user=${database_target_admin} container_ips=${CONTAINER_IPS_DISPLAY}"
fi

if [ "$DB_ONLY" != true ] && [ "$NATS_ONLY" != true ] && [ "$database_target_class" = "container_loopback" ]; then
    emit_warn "database.target.loopback" \
        "DB_HOST resolves to container loopback inside zatca-daemon; unless MySQL shares the container network namespace, set MYSQL_HOST=host.docker.internal"
    add_next_step "Set MYSQL_HOST=host.docker.internal in ${CONFIG_FILE} (containers cannot reach host MySQL via 127.0.0.1/localhost), then recreate zatca-daemon"
fi

database_report=""
database_exit_status=125
database_probe_started=false
DOCKER_DB_CHECK_PASSED=false
DOCKER_DB_RUNTIME_1045=false
DOCKER_DB_FAILED=false
if [ "$NATS_ONLY" = true ]; then
    :
elif [ "$DB_ONLY" = true ]; then
    emit_info "database.report" "skipped Docker zatca-check (--db-only mode runs direct host-Bash MySQL probes instead)"
elif [ "$DAEMON_ENABLED" != true ]; then
    emit_info "database.report" "skipped one-shot --verify-db probe because ZATCA_DAEMON_ENABLED is disabled"
elif [ "$CONFIG_BLOCKED" = true ]; then
    mark_failure "NOT VERIFIED" "database.report" "skipped one-shot verifier because Stage 1 configuration validation failed"
elif [ -n "$CONFIGURED_IMAGE_ID" ] && [ -n "$compose_json" ] && [ "$HAS_DOCKER" = true ]; then
    if DATABASE_DIAGNOSTIC_FILE="$(mktemp 2>/dev/null)"; then
        chmod 600 "$DATABASE_DIAGNOSTIC_FILE" 2>/dev/null || true
        database_probe_started=true
        if database_report="$(
            docker compose --env-file "$CONFIG_FILE" -f "$COMPOSE_FILE" \
                --profile zatca-check run --rm --no-deps zatca-check \
                2>"$DATABASE_DIAGNOSTIC_FILE"
        )"; then
            database_exit_status=0
        else
            database_exit_status=$?
        fi
    else
        mark_failure "NOT VERIFIED" "database.report" \
            "private diagnostic capture could not be created; verifier was not started"
        DOCKER_DB_FAILED=true
    fi
else
    mark_failure "NOT VERIFIED" "database.report" "one-shot verifier image or Compose evidence is unavailable"
    DOCKER_DB_FAILED=true
fi

if [ "$database_probe_started" = true ]; then
    if [ -n "$database_report" ]; then
        if [ "$HAS_PYTHON" = true ] && database_validation="$(
            printf '%s' "$database_report" |
                DAEMON_EXIT_STATUS="$database_exit_status" python3 -c '
import json
import os
import re
import sys

def invalid():
    raise SystemExit(2)

raw = sys.stdin.read()
if "\n" in raw or "\r" in raw:
    invalid()
try:
    report = json.loads(raw)
except (TypeError, ValueError):
    invalid()
if not isinstance(report, dict) or set(report) != {"schema_version", "overall_status", "checks"}:
    invalid()
if type(report["schema_version"]) is not int or report["schema_version"] != 1:
    invalid()

statuses = {"PASS", "FAIL", "NOT_VERIFIED"}
categories = {
    "configuration", "connection", "timeout", "registry", "schema",
    "permission", "decryption", "not_ready", "internal",
}
target_fields = {"account_role", "tenant_id", "database", "branch_id", "operation"}
id_pattern = re.compile(r"^[A-Za-z0-9._:-]{1,256}$")
safe_value = re.compile(r"^[A-Za-z0-9._:$-]{1,128}$")
checks = report["checks"]
if not isinstance(checks, list) or not checks:
    invalid()

seen = set()
observed = []
lines = []
for check in checks:
    if not isinstance(check, dict):
        invalid()
    keys = set(check)
    if not {"id", "status", "target"}.issubset(keys) or keys - {
        "id", "status", "target", "error_category", "mysql_code",
    }:
        invalid()
    check_id = check["id"]
    status = check["status"]
    target = check["target"]
    if not isinstance(check_id, str) or not id_pattern.fullmatch(check_id) or check_id in seen:
        invalid()
    if not isinstance(status, str) or status not in statuses:
        invalid()
    if not isinstance(target, dict) or set(target) - target_fields:
        invalid()
    role = target.get("account_role")
    if role is not None and (
        not isinstance(role, str) or role not in {"runtime", "onboarding"}
    ):
        invalid()
    for field in ("tenant_id", "database", "operation"):
        value = target.get(field)
        if value is not None and (not isinstance(value, str) or not safe_value.fullmatch(value)):
            invalid()
    branch_id = target.get("branch_id")
    if branch_id is not None and (type(branch_id) is not int or branch_id <= 0):
        invalid()
    category = check.get("error_category")
    if category is not None and (
        not isinstance(category, str) or category not in categories
    ):
        invalid()
    mysql_code = check.get("mysql_code")
    if mysql_code is not None and (type(mysql_code) is not int or mysql_code < 0):
        invalid()
    if status == "PASS" and ("error_category" in check or "mysql_code" in check):
        invalid()

    seen.add(check_id)
    observed.append(status)
    context = []
    for field in ("account_role", "tenant_id", "database", "branch_id", "operation"):
        if field in target:
            context.append("%s=%s" % (field, target[field]))
    if category is not None:
        context.append("error_category=%s" % category)
    if mysql_code is not None:
        context.append("mysql_code=%s" % mysql_code)
    lines.append("CHECK\t%s\t%s\t%s" % (
        "NOT VERIFIED" if status == "NOT_VERIFIED" else status,
        check_id,
        ", ".join(context) if context else "target=unspecified",
    ))

if "FAIL" in observed:
    aggregate = "FAIL"
elif "NOT_VERIFIED" in observed:
    aggregate = "NOT_VERIFIED"
else:
    aggregate = "PASS"
if report["overall_status"] != aggregate:
    invalid()
process_status = int(os.environ["DAEMON_EXIT_STATUS"])
if (process_status == 0) != (aggregate == "PASS"):
    invalid()
print("REPORT\t" + aggregate)
for line in lines:
    print(line)
' 2>/dev/null
        )"; then
            database_report_status=""
            while IFS=$'\t' read -r record_type status check_id context; do
                case "$record_type" in
                    REPORT)
                        database_report_status="$status"
                        ;;
                    CHECK)
                        case "$status" in
                            PASS)
                                emit_pass "database.${check_id}" "$context"
                                ;;
                            FAIL)
                                mark_failure "FAIL" "database.${check_id}" "$context"
                                if [[ "$context" == *"mysql_code=1045"* ]]; then
                                    DOCKER_DB_RUNTIME_1045=true
                                    emit_hint "database.${check_id}" \
                                        "MySQL 1045 means the server denied this tested connection; it does not prove the password is wrong. A successful Dokku admin test does not verify the daemon connection account/host match; compare the daemon target (user=${database_target_user}, host=${database_target_host}, container_ips=${CONTAINER_IPS_DISPLAY}) and MySQL host grants from its Compose network before changing credentials, without exposing them."
                                    add_next_step "Inspect MySQL grants for user '${database_target_user}' from container network IP(s) (${CONTAINER_IPS_DISPLAY}) and verify ZATCA_DB_PASSWORD matches the grant before rotating credentials"
                                elif [[ "$context" == *"error_category=connection"* ]] || [[ "$context" == *"error_category=timeout"* ]]; then
                                    emit_hint "database.${check_id}" \
                                        "Verify MySQL is listening on ${database_target_host}:${database_target_port} (bind-address / firewall) and reachable from Docker containers via host-gateway"
                                    add_next_step "Verify MySQL TCP reachability from Docker containers to ${database_target_host}:${database_target_port} (check MySQL bind-address and host firewall)"
                                elif [[ "$context" == *"error_category=permission"* ]]; then
                                    emit_hint "database.${check_id}" \
                                        "MySQL user '${database_target_user}' lacks required privileges for this operation; verify SELECT/INSERT/UPDATE grants on ${database_target_master} and tenant databases"
                                    add_next_step "Grant required privileges to MySQL user '${database_target_user}' on ${database_target_master} and enabled tenant databases"
                                elif [[ "$context" == *"error_category=schema"* ]]; then
                                    emit_hint "database.${check_id}" \
                                        "Required tables or columns are missing; run master/tenant migrations first"
                                    add_next_step "Apply pending ZATCA master/tenant database migrations (e.g. bash scripts/deployctl.sh --config ${CONFIG_FILE} db migrate-master)"
                                elif [[ "$context" == *"error_category=decryption"* ]]; then
                                    emit_hint "database.${check_id}" \
                                        "Branch credentials/certificates could not be decrypted; confirm ZATCA_ENCRYPT_KEY matches the key that encrypted the branch records"
                                    add_next_step "Verify ZATCA_ENCRYPT_KEY in ${CONFIG_FILE} matches the key used to encrypt active branch ZATCA configs"
                                elif [[ "$context" == *"error_category=registry"* ]]; then
                                    emit_hint "database.${check_id}" \
                                        "Tenant registry lookup failed in ${database_target_master}; verify tenant rows and enabled status"
                                    add_next_step "Verify enabled tenant rows exist in ${database_target_master}.tenant"
                                fi
                                ;;
                            "NOT VERIFIED")
                                mark_failure "NOT VERIFIED" "database.${check_id}" "$context"
                                ;;
                        esac
                        ;;
                esac
            done <<< "$database_validation"
            if [ "$database_report_status" = PASS ]; then
                DOCKER_DB_CHECK_PASSED=true
            else
                DOCKER_DB_FAILED=true
                VERIFICATION_OK=false
            fi
        else
            DOCKER_DB_FAILED=true
            mark_failure "NOT VERIFIED" "database.report" "daemon JSON report is malformed, unknown, or inconsistent"
            add_next_step "Verify the daemon image supports the schema v1 --verify-db --json report format"
        fi
    else
        DOCKER_DB_FAILED=true
        if grep -Eiq 'unknown flag|flag provided but not defined' "$DATABASE_DIAGNOSTIC_FILE"; then
            database_failure_detail="daemon image rejected --verify-db/--json; database probe was not run"
            add_next_step "Rebuild and refresh the ZATCA daemon image to a revision that supports --verify-db --json: bash scripts/rebuild-zatca-daemon.sh --config ${CONFIG_FILE}"
        elif [ "$database_exit_status" -eq 125 ]; then
            database_failure_detail="Docker could not start the one-shot verifier (exit 125); no database result was produced"
            add_next_step "Inspect Docker Compose / image startup failure for zatca-check before re-running verification"
        elif [ "$database_exit_status" -eq 0 ]; then
            database_failure_detail="one-shot verifier exited successfully without a JSON report; database result is unavailable"
        else
            database_failure_detail="one-shot verifier exited with status ${database_exit_status} without JSON; database connection and permissions were not verified"
            if [ -s "$DATABASE_DIAGNOSTIC_FILE" ] && [ "$HAS_PYTHON" = true ]; then
                redacted_db_stderr="$(head -n 3 "$DATABASE_DIAGNOSTIC_FILE" | redact_stdin | tr '\n' ' ' | sed 's/  */ /g; s/^ //; s/ $//')"
                if [ -n "$redacted_db_stderr" ]; then
                    emit_hint "database.report.stderr" "redacted verifier stderr: ${redacted_db_stderr}"
                fi
            fi
        fi
        mark_failure "NOT VERIFIED" "database.report" "$database_failure_detail"
    fi
fi

# -----------------------------------------------------------------------------
# Stage 4B: Direct Host-Bash MySQL Probe Engine (non-Docker, uses host mysql CLI)
# -----------------------------------------------------------------------------
resolve_host_mysql_tcp() {
    local raw_host="${1:-}"
    case "${raw_host,,}" in
        ""|host.docker.internal|localhost|127.0.0.1|::1|"[::1]")
            printf '127.0.0.1'
            ;;
        *)
            printf '%s' "$raw_host"
            ;;
    esac
}

is_local_mysql_host() {
    local raw_host="${1:-}"
    case "${raw_host,,}" in
        ""|host.docker.internal|localhost|127.0.0.1|::1|"[::1]")
            return 0
            ;;
        *)
            return 1
            ;;
    esac
}

sql_escape_literal() {
    local s="$1"
    s="${s//$'\r'/}"
    s="${s//$'\n'/}"
    s="${s//\\/\\\\}"
    s="${s//\'/\'\'}"
    printf '%s' "$s"
}

MYSQL_NO_TLS_FLAG=""
MYSQL_PUBLIC_KEY_FLAG=""

detect_mysql_client_flags() {
    local help_out=""
    MYSQL_NO_TLS_FLAG=""
    MYSQL_PUBLIC_KEY_FLAG=""
    help_out="$(mysql --help 2>&1 || true)"
    if printf '%s' "$help_out" | grep -q -- '--ssl-mode'; then
        MYSQL_NO_TLS_FLAG="--ssl-mode=DISABLED"
    elif printf '%s' "$help_out" | grep -q -- '--skip-ssl'; then
        MYSQL_NO_TLS_FLAG="--skip-ssl"
    elif printf '%s' "$help_out" | grep -q -- '--ssl='; then
        MYSQL_NO_TLS_FLAG="--ssl=0"
    fi
    if printf '%s' "$help_out" | grep -q -- '--get-server-public-key'; then
        MYSQL_PUBLIC_KEY_FLAG="--get-server-public-key"
    fi
}

HOST_MYSQL_OUT=""
HOST_MYSQL_ERR=""
HOST_MYSQL_CODE=""

host_mysql_query() {
    local mode="$1"
    local host="$2"
    local port="$3"
    local user="$4"
    local pass="$5"
    local sql="$6"
    local extra_arg="${7:-}"

    HOST_MYSQL_OUT=""
    HOST_MYSQL_ERR=""
    HOST_MYSQL_CODE=""

    if [ -z "$HOST_MYSQL_ERR_FILE" ]; then
        HOST_MYSQL_ERR_FILE="$(mktemp 2>/dev/null || true)"
        [ -z "$HOST_MYSQL_ERR_FILE" ] || chmod 600 "$HOST_MYSQL_ERR_FILE" 2>/dev/null || true
    fi
    local err_target="${HOST_MYSQL_ERR_FILE:-/dev/null}"
    : > "$err_target" 2>/dev/null || true

    local -a args=()
    local mycnf_home=""
    case "$mode" in
        tcp)
            args+=(--no-defaults --protocol=TCP -h "$host" -P "$port")
            [ -n "$MYSQL_PUBLIC_KEY_FLAG" ] && args+=("$MYSQL_PUBLIC_KEY_FLAG")
            ;;
        tcp_plaintext)
            args+=(--no-defaults --protocol=TCP -h "$host" -P "$port")
            [ -n "$extra_arg" ] && args+=("$extra_arg")
            [ -n "$MYSQL_PUBLIC_KEY_FLAG" ] && args+=("$MYSQL_PUBLIC_KEY_FLAG")
            ;;
        socket)
            args+=(--no-defaults --protocol=SOCKET -h localhost)
            ;;
        default_opts)
            args+=(--protocol=TCP -h "$host" -P "$port")
            [ -n "$MYSQL_PUBLIC_KEY_FLAG" ] && args+=("$MYSQL_PUBLIC_KEY_FLAG")
            if [ -n "$extra_arg" ]; then
                mycnf_home="$(dirname "$extra_arg")"
            fi
            ;;
        *)
            return 1
            ;;
    esac
    args+=(-u "$user" --connect-timeout=5 -N -B -e "$sql")

    local rc=0
    if [ "$mode" = "default_opts" ]; then
        if [ -n "$mycnf_home" ]; then
            if HOST_MYSQL_OUT="$(env -u MYSQL_PWD HOME="$mycnf_home" mysql "${args[@]}" 2>"$err_target")"; then
                rc=0
            else
                rc=$?
            fi
        elif HOST_MYSQL_OUT="$(env -u MYSQL_PWD mysql "${args[@]}" 2>"$err_target")"; then
            rc=0
        else
            rc=$?
        fi
    else
        if HOST_MYSQL_OUT="$(MYSQL_PWD="$pass" mysql "${args[@]}" 2>"$err_target")"; then
            rc=0
        else
            rc=$?
        fi
    fi

    if [ "$rc" -ne 0 ] && [ -n "$HOST_MYSQL_ERR_FILE" ] && [ -s "$HOST_MYSQL_ERR_FILE" ]; then
        local raw_err=""
        raw_err="$(grep -v '^mysql: \[Warning\]' "$HOST_MYSQL_ERR_FILE" | head -n 4 || true)"
        if [ -z "$raw_err" ]; then
            raw_err="$(head -n 4 "$HOST_MYSQL_ERR_FILE" || true)"
        fi
        HOST_MYSQL_ERR="$(printf '%s\n' "$raw_err" | redact_stdin | tr '\n' ' ' | sed 's/  */ /g; s/^ //; s/ $//')"
        HOST_MYSQL_CODE="$(printf '%s' "$raw_err" | grep -Eo 'ERROR [0-9]{4}' | head -n 1 | awk '{print $2}' || true)"
    fi
    return "$rc"
}

run_host_mysql_probes=true
if [ "$NATS_ONLY" = true ]; then
    run_host_mysql_probes=false
elif [ "$DB_ONLY" != true ] && [ "$DAEMON_ENABLED" != true ]; then
    emit_info "database.host" "skipped direct host-Bash MySQL probe because ZATCA_DAEMON_ENABLED is disabled"
    run_host_mysql_probes=false
elif [ "$DB_ONLY" != true ] && [ "$CONFIG_BLOCKED" = true ]; then
    emit_info "database.host" "skipped direct host-Bash MySQL probe because Stage 1 configuration validation failed (use --db-only to test MySQL independently)"
    run_host_mysql_probes=false
elif [ "$HAS_MYSQL_CLIENT" != true ]; then
    if [ "$DB_ONLY" = true ]; then
        mark_failure "NOT VERIFIED" "database.host" "host mysql CLI is unavailable; cannot run direct host-Bash MySQL verification"
    else
        emit_info "database.host" "skipped direct host-Bash MySQL probe because host mysql CLI is not installed"
    fi
    run_host_mysql_probes=false
elif ! is_valid_port "${MYSQL_PORT:-3306}"; then
    mark_failure "NOT VERIFIED" "database.host" "skipped direct host-Bash MySQL probe because MYSQL_PORT is not a valid TCP port"
    run_host_mysql_probes=false
elif [ -z "${ZATCA_DB_USER:-}" ] || [ -z "${ZATCA_DB_PASSWORD:-}" ]; then
    mark_failure "NOT VERIFIED" "database.host" "skipped direct host-Bash MySQL probe because ZATCA_DB_USER or ZATCA_DB_PASSWORD is missing"
    run_host_mysql_probes=false
fi

if [ "$run_host_mysql_probes" = true ]; then
    HOST_MYSQL_RAW_HOST="${MYSQL_HOST:-host.docker.internal}"
    HOST_MYSQL_TCP_HOST="$(resolve_host_mysql_tcp "$HOST_MYSQL_RAW_HOST")"
    HOST_MYSQL_PORT="${MYSQL_PORT:-3306}"
    HOST_MASTER_DB="${MYSQL_MASTER_DB:-zatca_master}"
    HOST_RUNTIME_USER="${ZATCA_DB_USER:-}"
    HOST_RUNTIME_PASS="${ZATCA_DB_PASSWORD:-}"
    HOST_ADMIN_USER="${ZATCA_ADMIN_DB_USER:-}"
    HOST_ADMIN_PASS="${ZATCA_ADMIN_DB_PASSWORD:-}"
    HOST_ADMIN_RAW_HOST="${ZATCA_ADMIN_DB_HOST:-$HOST_MYSQL_RAW_HOST}"
    HOST_ADMIN_TCP_HOST="$(resolve_host_mysql_tcp "$HOST_ADMIN_RAW_HOST")"
    HOST_IS_LOCAL=false
    is_local_mysql_host "$HOST_MYSQL_RAW_HOST" && HOST_IS_LOCAL=true
    detect_mysql_client_flags

    emit_info "database.host.target" \
        "mode=host_bash_tcp host=$(safe_display_value "$HOST_MYSQL_TCP_HOST") port=${HOST_MYSQL_PORT} configured_host=$(safe_display_value "$HOST_MYSQL_RAW_HOST") user=$(safe_display_value "$HOST_RUNTIME_USER") master_db=$(safe_display_value "$HOST_MASTER_DB")"

    HOST_RT_TCP_OK=false
    HOST_RT_TCP_CODE=""
    HOST_RT_TCP_CURR_USER=""
    HOST_RT_TCP_CONN_USER=""
    HOST_RT_TCP_VERSION=""
    HOST_RT_PLAIN_OK="unknown"
    HOST_RT_PLAIN_CODE=""
    HOST_RT_SOCKET_OK=false
    HOST_RT_SOCKET_CURR_USER=""
    HOST_RT_MYCNF_OK=false
    HOST_RT_MYCNF_CURR_USER=""
    HOST_RT_SHADOW_OK=false
    HOST_RT_SHADOW_LINE=""
    HOST_RT_SHADOW_EFF_LINE=""
    HOST_RT_SHADOW_CURR_USER=""
    HOST_ONBOARD_TCP_OK=false
    HOST_ONBOARD_SAME_TARGET=false
    HOST_DEPLOY_ADMIN_OK=false
    HOST_DEPLOY_ADMIN_USER=""
    HOST_DEPLOY_ADMIN_SOURCE=""
    HOST_DEPLOY_ADMIN_CURR_USER=""

    META_CONN_MODE=""
    META_CONN_HOST=""
    META_CONN_PORT=""
    META_CONN_USER=""
    META_CONN_PASS=""
    META_CONN_LABEL=""

    # 1. Runtime TCP probe (--no-defaults --protocol=TCP)
    if host_mysql_query "tcp" "$HOST_MYSQL_TCP_HOST" "$HOST_MYSQL_PORT" "$HOST_RUNTIME_USER" "$HOST_RUNTIME_PASS" \
        "SELECT CURRENT_USER(), USER(), @@version;"; then
        HOST_RT_TCP_OK=true
        IFS=$'\t' read -r HOST_RT_TCP_CURR_USER HOST_RT_TCP_CONN_USER HOST_RT_TCP_VERSION <<< "$(printf '%s\n' "$HOST_MYSQL_OUT" | head -n 1)"
        emit_pass "database.host.runtime_tcp" \
            "direct host-Bash TCP login succeeded for user=$(safe_display_value "$HOST_RUNTIME_USER") (current_user=$(safe_display_value "$HOST_RT_TCP_CURR_USER" true) session_user=$(safe_display_value "$HOST_RT_TCP_CONN_USER" true) server=$(safe_display_value "$HOST_RT_TCP_VERSION"))"
        META_CONN_MODE="tcp"
        META_CONN_HOST="$HOST_MYSQL_TCP_HOST"
        META_CONN_PORT="$HOST_MYSQL_PORT"
        META_CONN_USER="$HOST_RUNTIME_USER"
        META_CONN_PASS="$HOST_RUNTIME_PASS"
        META_CONN_LABEL="runtime"

        # Verify master DB visibility
        esc_master="$(sql_escape_literal "$HOST_MASTER_DB")"
        if host_mysql_query "tcp" "$HOST_MYSQL_TCP_HOST" "$HOST_MYSQL_PORT" "$HOST_RUNTIME_USER" "$HOST_RUNTIME_PASS" \
            "SELECT SCHEMA_NAME FROM INFORMATION_SCHEMA.SCHEMATA WHERE SCHEMA_NAME='${esc_master}';" && [ -n "$HOST_MYSQL_OUT" ]; then
            emit_pass "database.host.master_db" \
                "master database '$(safe_display_value "$HOST_MASTER_DB")' is visible to $(safe_display_value "$HOST_RT_TCP_CURR_USER" true)"
        else
            if [ "$DB_ONLY" = true ]; then
                mark_failure "FAIL" "database.host.master_db" \
                    "master database '$(safe_display_value "$HOST_MASTER_DB")' is missing or not visible to $(safe_display_value "$HOST_RT_TCP_CURR_USER" true)"
            else
                emit_warn "database.host.master_db" \
                    "master database '$(safe_display_value "$HOST_MASTER_DB")' is missing or not visible to $(safe_display_value "$HOST_RT_TCP_CURR_USER" true)"
            fi
            add_next_step "Verify MYSQL_MASTER_DB=$(safe_display_value "$HOST_MASTER_DB") exists and grant privileges to $(safe_display_value "$HOST_RT_TCP_CURR_USER" true)"
        fi

        # Redacted SHOW GRANTS FOR CURRENT_USER()
        if host_mysql_query "tcp" "$HOST_MYSQL_TCP_HOST" "$HOST_MYSQL_PORT" "$HOST_RUNTIME_USER" "$HOST_RUNTIME_PASS" \
            "SHOW GRANTS FOR CURRENT_USER();" && [ -n "$HOST_MYSQL_OUT" ]; then
            grant_limit=12
            [ "$VERBOSE" = true ] && grant_limit=30
            grant_count=0
            while IFS= read -r gline; do
                [ -n "$gline" ] || continue
                grant_count=$((grant_count + 1))
                if [ "$grant_count" -le "$grant_limit" ]; then
                    emit_info "database.host.runtime_grants" "$gline"
                fi
            done < <(printf '%s\n' "$HOST_MYSQL_OUT" | redact_stdin)
            if [ "$grant_count" -gt "$grant_limit" ]; then
                emit_info "database.host.runtime_grants" "... (${grant_count} total grant rows; rerun with --verbose for more)"
            fi
        fi

        # Plaintext TCP probe (matches Go zatca-daemon dbutil/dsn.go TLSConfig="")
        if [ -n "$MYSQL_NO_TLS_FLAG" ]; then
            if host_mysql_query "tcp_plaintext" "$HOST_MYSQL_TCP_HOST" "$HOST_MYSQL_PORT" "$HOST_RUNTIME_USER" "$HOST_RUNTIME_PASS" \
                "SELECT 1;" "$MYSQL_NO_TLS_FLAG"; then
                HOST_RT_PLAIN_OK="true"
                emit_pass "database.host.runtime_plaintext" \
                    "plaintext TCP login (${MYSQL_NO_TLS_FLAG}, matching Go zatca-daemon DSN) succeeded"
            else
                HOST_RT_PLAIN_OK="false"
                HOST_RT_PLAIN_CODE="$HOST_MYSQL_CODE"
                if [ "$DB_ONLY" != true ] && [ "$DOCKER_DB_CHECK_PASSED" = true ]; then
                    emit_warn "database.host.runtime_plaintext" \
                        "plaintext TCP login (${MYSQL_NO_TLS_FLAG}) failed (${HOST_MYSQL_ERR:-error}), though Docker zatca-check passed"
                else
                    mark_failure "FAIL" "database.host.runtime_plaintext" \
                        "TLS TCP login succeeded, but plaintext TCP (${MYSQL_NO_TLS_FLAG}, matching Go zatca-daemon DSN) FAILED (${HOST_MYSQL_ERR:-TLS required})"
                    emit_hint "database.host.runtime_plaintext" \
                        "Go zatca-daemon connects over plaintext TCP (empty TLSConfig). Check MySQL require_secure_transport=ON or REQUIRE SSL / REQUIRE X509 on $(safe_display_value "$HOST_RT_TCP_CURR_USER" true)."
                    add_next_step "Check MySQL require_secure_transport and REQUIRE SSL on $(safe_display_value "$HOST_RT_TCP_CURR_USER" true); Go zatca-daemon connects over plaintext TCP"
                fi
            fi
        else
            HOST_RT_PLAIN_OK="skipped"
            emit_info "database.host.runtime_plaintext" "skipped plaintext TLS-disabled probe (host mysql client does not advertise --ssl-mode or --skip-ssl)"
        fi
    else
        HOST_RT_TCP_OK=false
        HOST_RT_TCP_CODE="$HOST_MYSQL_CODE"
        if [ "$DB_ONLY" != true ] && [ "$DOCKER_DB_CHECK_PASSED" = true ]; then
            emit_info "database.host.runtime_tcp" \
                "direct host-Bash TCP login to ${HOST_MYSQL_TCP_HOST}:${HOST_MYSQL_PORT} was denied (${HOST_MYSQL_ERR:-error}), while Docker zatca-check PASSED — account likely has Docker-subnet-only host grants (e.g. '172.%') rather than '127.0.0.1'/'%'"
        else
            mark_failure "FAIL" "database.host.runtime_tcp" \
                "direct host-Bash TCP login FAILED for user=$(safe_display_value "$HOST_RUNTIME_USER") at ${HOST_MYSQL_TCP_HOST}:${HOST_MYSQL_PORT} (${HOST_MYSQL_ERR:-connection failed})"

            # 2. Unix socket fallback when targeting local MySQL
            if [ "$HOST_IS_LOCAL" = true ]; then
                if host_mysql_query "socket" "localhost" "$HOST_MYSQL_PORT" "$HOST_RUNTIME_USER" "$HOST_RUNTIME_PASS" \
                    "SELECT CURRENT_USER(), USER();"; then
                    HOST_RT_SOCKET_OK=true
                    IFS=$'\t' read -r HOST_RT_SOCKET_CURR_USER _ <<< "$(printf '%s\n' "$HOST_MYSQL_OUT" | head -n 1)"
                    emit_warn "database.host.runtime_socket" \
                        "Unix socket login (--protocol=SOCKET -h localhost) SUCCEEDED as $(safe_display_value "$HOST_RT_SOCKET_CURR_USER" true) while TCP 127.0.0.1:${HOST_MYSQL_PORT} FAILED — credentials work on localhost socket only, not TCP"
                    add_next_step "MySQL accepts '$(safe_display_value "$HOST_RUNTIME_USER")' on Unix socket (localhost) but not TCP; ensure a TCP host grant (e.g. '%' or Docker subnet) exists and check MySQL bind_address/skip_networking"
                    META_CONN_MODE="socket"
                    META_CONN_HOST="localhost"
                    META_CONN_PORT="$HOST_MYSQL_PORT"
                    META_CONN_USER="$HOST_RUNTIME_USER"
                    META_CONN_PASS="$HOST_RUNTIME_PASS"
                    META_CONN_LABEL="runtime_socket"
                else
                    emit_info "database.host.runtime_socket" \
                        "Unix socket fallback (--protocol=SOCKET -h localhost) also failed (${HOST_MYSQL_ERR:-error})"
                fi
            fi

            # 3. ~/.my.cnf option-file precedence check
            mycnf_found=""
            if [ -n "${HOME:-}" ] && [ -r "${HOME}/.my.cnf" ]; then
                mycnf_found="${HOME}/.my.cnf"
            elif [ -r "/root/.my.cnf" ]; then
                mycnf_found="/root/.my.cnf"
            fi
            if [ -n "$mycnf_found" ]; then
                if host_mysql_query "default_opts" "$HOST_MYSQL_TCP_HOST" "$HOST_MYSQL_PORT" "$HOST_RUNTIME_USER" "" \
                    "SELECT CURRENT_USER(), USER();" "$mycnf_found"; then
                    HOST_RT_MYCNF_OK=true
                    IFS=$'\t' read -r HOST_RT_MYCNF_CURR_USER _ <<< "$(printf '%s\n' "$HOST_MYSQL_OUT" | head -n 1)"
                    emit_warn "database.host.my_cnf" \
                        "mysql WITHOUT --no-defaults (reading ${mycnf_found}) SUCCEEDED as $(safe_display_value "$HOST_RT_MYCNF_CURR_USER" true) while --no-defaults with config.env ZATCA_DB_PASSWORD FAILED — ${mycnf_found} supplies a different working password or client setting"
                    add_next_step "Compare ${mycnf_found} against ZATCA_DB_PASSWORD in ${CONFIG_FILE}; ${mycnf_found} authenticated without --no-defaults while config.env failed"
                else
                    emit_info "database.host.my_cnf" \
                        "${mycnf_found} exists, and default-options mysql also failed (${HOST_MYSQL_ERR:-error})"
                fi
            fi

            # 4. Shadowed duplicate ZATCA_DB_PASSWORD probe
            if [ -n "$SHADOWED_PASSWORDS_FILE" ] && [ -s "$SHADOWED_PASSWORDS_FILE" ] && [ "$HAS_PYTHON" = true ]; then
                while IFS= read -r -d '' sh_line && IFS= read -r -d '' sh_eff_line && IFS= read -r -d '' sh_pass; do
                    if host_mysql_query "tcp" "$HOST_MYSQL_TCP_HOST" "$HOST_MYSQL_PORT" "$HOST_RUNTIME_USER" "$sh_pass" \
                        "SELECT CURRENT_USER(), USER();"; then
                        HOST_RT_SHADOW_OK=true
                        HOST_RT_SHADOW_LINE="$sh_line"
                        HOST_RT_SHADOW_EFF_LINE="$sh_eff_line"
                        IFS=$'\t' read -r HOST_RT_SHADOW_CURR_USER _ <<< "$(printf '%s\n' "$HOST_MYSQL_OUT" | head -n 1)"
                        emit_warn "database.host.shadowed_password" \
                            "EARLIER shadowed ZATCA_DB_PASSWORD on line ${sh_line} of ${CONFIG_FILE} AUTHENTICATED over host TCP as $(safe_display_value "$HOST_RT_SHADOW_CURR_USER" true), whereas effective line ${sh_eff_line} FAILED — duplicate definition in ${CONFIG_FILE} is overriding the working password (values withheld)"
                        add_next_step "Remove the stale duplicate ZATCA_DB_PASSWORD on line ${sh_eff_line} of ${CONFIG_FILE} (earlier line ${sh_line} authenticated over host TCP), then recreate zatca-daemon"
                        if [ -z "$META_CONN_MODE" ]; then
                            META_CONN_MODE="tcp"
                            META_CONN_HOST="$HOST_MYSQL_TCP_HOST"
                            META_CONN_PORT="$HOST_MYSQL_PORT"
                            META_CONN_USER="$HOST_RUNTIME_USER"
                            META_CONN_PASS="$sh_pass"
                            META_CONN_LABEL="shadowed_line_${sh_line}"
                        fi
                        break
                    else
                        emit_info "database.host.shadowed_password" \
                            "shadowed ZATCA_DB_PASSWORD on line ${sh_line} of ${CONFIG_FILE} also failed host TCP (${HOST_MYSQL_ERR:-error})"
                    fi
                done < <(python3 - "$SHADOWED_PASSWORDS_FILE" <<'PY' 2>/dev/null || true
import json
import sys
for item in json.load(open(sys.argv[1], "r", encoding="utf-8")):
    sys.stdout.write(f"{item['line']}\0{item['effective_line']}\0{item['value']}\0")
PY
                )
            fi
        fi
    fi

    # 5. Onboarding (ZATCA_ADMIN_DB_USER) host TCP probe
    if [ -n "$HOST_ADMIN_USER" ] && [ -n "$HOST_ADMIN_PASS" ]; then
        if [ "$HOST_RT_TCP_OK" = true ] && [ "$DB_ONLY" != true ] && [ "$VERBOSE" != true ] &&
            [ "$HOST_ADMIN_USER" = "$HOST_RUNTIME_USER" ] && [ "$HOST_ADMIN_PASS" = "$HOST_RUNTIME_PASS" ] &&
            [ "$HOST_ADMIN_TCP_HOST" = "$HOST_MYSQL_TCP_HOST" ]; then
            emit_info "database.host.onboarding_tcp" "ZATCA_ADMIN_DB_* matches verified runtime account and host"
        elif host_mysql_query "tcp" "$HOST_ADMIN_TCP_HOST" "$HOST_MYSQL_PORT" "$HOST_ADMIN_USER" "$HOST_ADMIN_PASS" \
            "SELECT CURRENT_USER(), USER();"; then
            HOST_ONBOARD_TCP_OK=true
            IFS=$'\t' read -r onboard_curr _ <<< "$(printf '%s\n' "$HOST_MYSQL_OUT" | head -n 1)"
            if [ "$HOST_ADMIN_TCP_HOST" = "$HOST_MYSQL_TCP_HOST" ]; then
                HOST_ONBOARD_SAME_TARGET=true
                emit_pass "database.host.onboarding_tcp" \
                    "direct host-Bash TCP login succeeded for ZATCA_ADMIN_DB_USER=$(safe_display_value "$HOST_ADMIN_USER") (current_user=$(safe_display_value "$onboard_curr" true))"
                META_CONN_MODE="tcp"
                META_CONN_HOST="$HOST_ADMIN_TCP_HOST"
                META_CONN_PORT="$HOST_MYSQL_PORT"
                META_CONN_USER="$HOST_ADMIN_USER"
                META_CONN_PASS="$HOST_ADMIN_PASS"
                META_CONN_LABEL="onboarding"
            else
                emit_pass "database.host.onboarding_tcp" \
                    "direct host-Bash TCP login succeeded for ZATCA_ADMIN_DB_USER=$(safe_display_value "$HOST_ADMIN_USER") at $(safe_display_value "$HOST_ADMIN_TCP_HOST"):${HOST_MYSQL_PORT} (current_user=$(safe_display_value "$onboard_curr" true); different host from runtime target $(safe_display_value "$HOST_MYSQL_TCP_HOST"), not used as runtime metadata source)"
            fi
        else
            if [ "$DB_ONLY" != true ] && [ "$DOCKER_DB_CHECK_PASSED" = true ]; then
                emit_info "database.host.onboarding_tcp" \
                    "direct host-Bash TCP login for ZATCA_ADMIN_DB_USER=$(safe_display_value "$HOST_ADMIN_USER") was denied (${HOST_MYSQL_ERR:-error}), while Docker zatca-check PASSED"
            else
                mark_failure "FAIL" "database.host.onboarding_tcp" \
                    "direct host-Bash TCP login FAILED for ZATCA_ADMIN_DB_USER=$(safe_display_value "$HOST_ADMIN_USER") at ${HOST_ADMIN_TCP_HOST}:${HOST_MYSQL_PORT} (${HOST_MYSQL_ERR:-error})"
            fi
        fi
    fi

    # 6. Deployment control-plane admin (MYSQL_ADMIN_* / MYSQL_ROOT_*) host TCP probe (advisory)
    if [ -n "$DEPLOY_ADMIN_CREDS_FILE" ] && [ -s "$DEPLOY_ADMIN_CREDS_FILE" ] && [ "$HAS_PYTHON" = true ] &&
        { [ "$HOST_RT_TCP_OK" != true ] || [ "$DOCKER_DB_FAILED" = true ] || [ "$DB_ONLY" = true ] || [ "$VERBOSE" = true ]; }; then
        while IFS= read -r -d '' da_source && IFS= read -r -d '' da_user && IFS= read -r -d '' da_pass && IFS= read -r -d '' da_host && IFS= read -r -d '' da_port; do
            da_tcp_host="$(resolve_host_mysql_tcp "$da_host")"
            if ! is_valid_port "$da_port"; then
                da_port="$HOST_MYSQL_PORT"
            fi
            if [ "$da_tcp_host" != "$HOST_MYSQL_TCP_HOST" ] || [ "$da_port" != "$HOST_MYSQL_PORT" ]; then
                emit_info "database.host.deploy_admin" \
                    "skipped deployment control-plane account from ${da_source} (targets $(safe_display_value "$da_tcp_host"):${da_port}, different from runtime target $(safe_display_value "$HOST_MYSQL_TCP_HOST"):${HOST_MYSQL_PORT})"
                continue
            fi
            if host_mysql_query "tcp" "$da_tcp_host" "$da_port" "$da_user" "$da_pass" \
                "SELECT CURRENT_USER(), USER();"; then
                HOST_DEPLOY_ADMIN_OK=true
                HOST_DEPLOY_ADMIN_USER="$da_user"
                HOST_DEPLOY_ADMIN_SOURCE="$da_source"
                IFS=$'\t' read -r HOST_DEPLOY_ADMIN_CURR_USER _ <<< "$(printf '%s\n' "$HOST_MYSQL_OUT" | head -n 1)"
                emit_pass "database.host.deploy_admin" \
                    "deployment control-plane account from ${da_source} authenticated via host TCP as user=$(safe_display_value "$da_user") (current_user=$(safe_display_value "$HOST_DEPLOY_ADMIN_CURR_USER" true))"
                META_CONN_MODE="tcp"
                META_CONN_HOST="$da_tcp_host"
                META_CONN_PORT="$da_port"
                META_CONN_USER="$da_user"
                META_CONN_PASS="$da_pass"
                META_CONN_LABEL="deploy_admin:${da_source}"
                break
            else
                emit_info "database.host.deploy_admin" \
                    "deployment control-plane account from ${da_source} (user=$(safe_display_value "$da_user")) did not authenticate over host TCP (${HOST_MYSQL_ERR:-error})"
            fi
        done < <(python3 - "$DEPLOY_ADMIN_CREDS_FILE" <<'PY' 2>/dev/null || true
import json
import sys
for item in json.load(open(sys.argv[1], "r", encoding="utf-8")):
    sys.stdout.write(f"{item['source']}\0{item['user']}\0{item['password']}\0{item['host']}\0{item['port']}\0")
PY
        )
    fi

    # 7. Read-only MySQL server variables & non-secret mysql.user metadata via highest-privilege working connection
    if [ -n "$META_CONN_MODE" ]; then
        if host_mysql_query "$META_CONN_MODE" "$META_CONN_HOST" "$META_CONN_PORT" "$META_CONN_USER" "$META_CONN_PASS" \
            "SHOW VARIABLES WHERE Variable_name IN ('bind_address','port','require_secure_transport','default_authentication_plugin');" && [ -n "$HOST_MYSQL_OUT" ]; then
            srv_bind=""
            srv_port=""
            srv_req_ssl=""
            srv_def_plugin=""
            while IFS=$'\t' read -r vname vval; do
                case "$vname" in
                    bind_address) srv_bind="$vval" ;;
                    port) srv_port="$vval" ;;
                    require_secure_transport) srv_req_ssl="$vval" ;;
                    default_authentication_plugin) srv_def_plugin="$vval" ;;
                esac
            done <<< "$HOST_MYSQL_OUT"
            emit_info "database.host.server_vars" \
                "via=${META_CONN_LABEL} bind_address=$(safe_display_value "${srv_bind:-unknown}") port=$(safe_display_value "${srv_port:-unknown}") require_secure_transport=$(safe_display_value "${srv_req_ssl:-unknown}") default_authentication_plugin=$(safe_display_value "${srv_def_plugin:-unknown}")"

            case "${srv_req_ssl^^}" in
                ON|1|TRUE)
                    if [ "$DB_ONLY" != true ] && [ "$DOCKER_DB_CHECK_PASSED" = true ]; then
                        emit_warn "database.host.tls_policy" \
                            "MySQL require_secure_transport=${srv_req_ssl}; Go zatca-daemon defaults to plaintext TCP"
                    else
                        mark_failure "FAIL" "database.host.tls_policy" \
                            "MySQL server sets require_secure_transport=${srv_req_ssl}, which rejects plaintext TCP connections from Go zatca-daemon"
                        add_next_step "Disable require_secure_transport for local private-network access or update zatca-daemon DSN to support TLS"
                    fi
                    ;;
            esac

            case "${srv_bind,,}" in
                127.0.0.1|::1|localhost)
                    if [ "$DB_ONLY" != true ] && [ "$DOCKER_DB_CHECK_PASSED" != true ]; then
                        emit_warn "database.host.bind_address" \
                            "MySQL bind_address=${srv_bind} (loopback-only); Docker containers cannot reach host MySQL via host.docker.internal"
                        add_next_step "Update MySQL bind-address to include the Docker bridge interface or 0.0.0.0 (restricted by host firewall) so containers can reach host MySQL"
                    fi
                    ;;
            esac
        fi

        # Non-secret mysql.user inspection (NEVER reads authentication_string or password hashes)
        user_in_list="'$(sql_escape_literal "$HOST_RUNTIME_USER")'"
        if [ -n "$HOST_ADMIN_USER" ] && [ "$HOST_ADMIN_USER" != "$HOST_RUNTIME_USER" ]; then
            user_in_list="${user_in_list},'$(sql_escape_literal "$HOST_ADMIN_USER")'"
        fi
        if [ -n "$HOST_DEPLOY_ADMIN_USER" ] && [ "$HOST_DEPLOY_ADMIN_USER" != "$HOST_RUNTIME_USER" ] && [ "$HOST_DEPLOY_ADMIN_USER" != "$HOST_ADMIN_USER" ]; then
            user_in_list="${user_in_list},'$(sql_escape_literal "$HOST_DEPLOY_ADMIN_USER")'"
        fi
        mysql_user_sql="SELECT user, host, plugin, account_locked, ssl_type FROM mysql.user WHERE user IN (${user_in_list}) OR user = '' ORDER BY user, host;"
        mysql_user_ok=false
        if host_mysql_query "$META_CONN_MODE" "$META_CONN_HOST" "$META_CONN_PORT" "$META_CONN_USER" "$META_CONN_PASS" "$mysql_user_sql"; then
            mysql_user_ok=true
        elif [ "$HOST_MYSQL_CODE" = "1054" ]; then
            mysql_user_sql="SELECT user, host, plugin, '' AS account_locked, ssl_type FROM mysql.user WHERE user IN (${user_in_list}) OR user = '' ORDER BY user, host;"
            if host_mysql_query "$META_CONN_MODE" "$META_CONN_HOST" "$META_CONN_PORT" "$META_CONN_USER" "$META_CONN_PASS" "$mysql_user_sql"; then
                mysql_user_ok=true
            fi
        fi

        if [ "$mysql_user_ok" = true ]; then
            mysql_user_rows="$HOST_MYSQL_OUT"
            if [ "$HAS_PYTHON" = true ]; then
                py_mysql_user=""
                IFS= read -r -d '' py_mysql_user <<'PY' || true
import sys

rt_user, docker_passed_s, rt_tcp_ok_s, rt_plain_ok_s, rt_curr_user = sys.argv[1:6]
docker_passed = docker_passed_s == "true"
rt_tcp_ok = rt_tcp_ok_s == "true"
rt_live_ok = rt_tcp_ok and rt_plain_ok_s != "false"
curr_host = None
if rt_curr_user and "@" in rt_curr_user:
    curr_host = rt_curr_user.rsplit("@", 1)[1].strip("'\"`")

rows = []
for raw in sys.stdin.read().splitlines():
    if not raw.strip():
        continue
    parts = raw.split("\t")
    while len(parts) < 5:
        parts.append("")
    u, h, plugin, locked, ssl_type = [p.strip() for p in parts[:5]]
    rows.append((u, h, plugin, locked, ssl_type))

rt_rows = [r for r in rows if r[0] == rt_user]
anon_rows = [r for r in rows if r[0] == ""]

for u, h, plugin, locked, ssl_type in rows:
    u_disp = u if u else "(anonymous)"
    print(f"ROW\tuser='{u_disp}' host='{h}' plugin={plugin or 'unknown'} locked={locked or 'unknown'} ssl_type={ssl_type or 'none'}")

if not rt_rows:
    lvl = "WARN" if (docker_passed or rt_tcp_ok) else "FAIL"
    print(f"{lvl}\tdatabase.host.account_missing\tMySQL has NO mysql.user row for ZATCA_DB_USER='{rt_user}'")
else:
    hosts = [r[1] for r in rt_rows]
    for u, h, plugin, locked, ssl_type in rt_rows:
        print(f"GRANT_TARGET\t{u}\t{h}")
        is_inactive_secondary = curr_host is not None and h != curr_host
        if locked.upper() == "Y":
            if docker_passed or (rt_tcp_ok and is_inactive_secondary):
                lvl = "WARN"
                suffix = f" (inactive secondary host row; active login matched '{rt_curr_user}')" if (rt_tcp_ok and is_inactive_secondary) else ""
            else:
                lvl = "FAIL"
                suffix = ""
            print(f"{lvl}\tdatabase.host.account_locked\tMySQL account '{u}'@'{h}' has account_locked=Y{suffix}")
        if ssl_type and ssl_type.upper() not in ("NONE", "NULL"):
            if docker_passed or (rt_live_ok and is_inactive_secondary):
                lvl = "WARN"
                suffix = f" (inactive secondary host row; active plaintext login matched '{rt_curr_user}')" if (rt_live_ok and is_inactive_secondary) else ""
            else:
                lvl = "FAIL"
                suffix = ""
            print(f"{lvl}\tdatabase.host.account_ssl\tMySQL account '{u}'@'{h}' requires ssl_type={ssl_type}, which rejects plaintext TCP from Go zatca-daemon{suffix}")
    narrower = [h for h in hosts if h != "%"]
    if "%" in hosts and narrower:
        print(
            "WARN\tdatabase.host.host_precedence\t"
            f"MySQL has MULTIPLE host rows for '{rt_user}' ({', '.join(hosts)}); MySQL sorts specific hosts BEFORE '%' — a narrower row with a different password/grants shadows '@%' and causes Error 1045"
        )
    elif hosts == ["localhost"]:
        print(
            "WARN\tdatabase.host.localhost_only\t"
            f"MySQL only defines '{rt_user}'@'localhost' (no TCP/Docker host grant); TCP and Docker connections will fail with Error 1045"
        )

if anon_rows:
    anon_hosts = ", ".join(f"''@'{r[1]}'" for r in anon_rows)
    print(
        "WARN\tdatabase.host.anonymous_user\t"
        f"MySQL has anonymous user row(s) ({anon_hosts}); specific host matches before username and can intercept logins intended for '{rt_user}'@'%'"
    )
PY
                mysql_user_analysis="$(
                    printf '%s\n' "$mysql_user_rows" | python3 -c "$py_mysql_user" "$HOST_RUNTIME_USER" "$DOCKER_DB_CHECK_PASSED" "$HOST_RT_TCP_OK" "$HOST_RT_PLAIN_OK" "$HOST_RT_TCP_CURR_USER" 2>/dev/null || true
                )"
                grant_targets=()
                while IFS=$'\t' read -r utag ucol1 ucol2; do
                    case "$utag" in
                        ROW) emit_info "database.host.mysql_user" "$ucol1" ;;
                        WARN)
                            emit_warn "$ucol1" "$ucol2"
                            if [ "$HOST_RT_TCP_OK" != true ] || [ "$DOCKER_DB_RUNTIME_1045" = true ]; then
                                add_next_step "Inspect MySQL account rows above (${ucol1}) and reconcile host grants/precedence for '$(safe_display_value "$HOST_RUNTIME_USER")'"
                            fi
                            ;;
                        FAIL)
                            mark_failure "FAIL" "$ucol1" "$ucol2"
                            add_next_step "Fix MySQL account restriction (${ucol1}) for '$(safe_display_value "$HOST_RUNTIME_USER")'"
                            ;;
                        GRANT_TARGET)
                            grant_targets+=("${ucol1}"$'\t'"${ucol2}")
                            ;;
                    esac
                done <<< "$mysql_user_analysis"

                # When runtime failed (or Docker 1045) and we have an admin connection, inspect redacted SHOW GRANTS FOR 'u'@'h'
                if { [ "$HOST_RT_TCP_OK" != true ] || [ "$DOCKER_DB_RUNTIME_1045" = true ]; } &&
                    [ "$META_CONN_LABEL" != "runtime" ] && [ "${#grant_targets[@]}" -gt 0 ]; then
                    gt_shown=0
                    for gt in "${grant_targets[@]}"; do
                        gt_shown=$((gt_shown + 1))
                        [ "$gt_shown" -le 6 ] || break
                        IFS=$'\t' read -r gt_u gt_h <<< "$gt"
                        esc_gt_u="$(sql_escape_literal "$gt_u")"
                        esc_gt_h="$(sql_escape_literal "$gt_h")"
                        if host_mysql_query "$META_CONN_MODE" "$META_CONN_HOST" "$META_CONN_PORT" "$META_CONN_USER" "$META_CONN_PASS" \
                            "SHOW GRANTS FOR '${esc_gt_u}'@'${esc_gt_h}';" && [ -n "$HOST_MYSQL_OUT" ]; then
                            gt_lines=0
                            while IFS= read -r gline; do
                                [ -n "$gline" ] || continue
                                gt_lines=$((gt_lines + 1))
                                [ "$gt_lines" -le 6 ] || break
                                emit_info "database.host.account_grants" \
                                    "for '$(safe_display_value "$gt_u")'@'$(safe_display_value "$gt_h")': ${gline}"
                            done < <(printf '%s\n' "$HOST_MYSQL_OUT" | redact_stdin)
                        fi
                    done
                fi
            fi
        elif [ "$HOST_MYSQL_CODE" = "1142" ]; then
            emit_info "database.host.mysql_user" \
                "connection (${META_CONN_LABEL}) lacks SELECT on mysql.user (normal for least-privilege runtime accounts)"
        else
            emit_info "database.host.mysql_user" \
                "could not read non-secret mysql.user metadata via ${META_CONN_LABEL} (${HOST_MYSQL_ERR:-unavailable})"
        fi
    fi

    # 8. Evidence-based cross-comparison diagnosis
    if [ "$HOST_RT_SHADOW_OK" = true ]; then
        emit_hint "database.diagnosis" \
            "Duplicate ZATCA_DB_PASSWORD in ${CONFIG_FILE}: earlier line ${HOST_RT_SHADOW_LINE} AUTHENTICATED over host TCP as $(safe_display_value "$HOST_RT_SHADOW_CURR_USER" true), while effective line ${HOST_RT_SHADOW_EFF_LINE} FAILED. Remove the stale override on line ${HOST_RT_SHADOW_EFF_LINE} and recreate zatca-daemon."
    elif [ "$HOST_RT_TCP_OK" = true ] && [ "$HOST_RT_PLAIN_OK" = "false" ]; then
        emit_hint "database.diagnosis" \
            "Credentials for '$(safe_display_value "$HOST_RUNTIME_USER")' are VALID over TLS TCP, but plaintext TCP (${MYSQL_NO_TLS_FLAG}) FAILED (${HOST_RT_PLAIN_CODE:-TLS required}). Go zatca-daemon connects without TLS; inspect require_secure_transport / account ssl_type."
    elif [ "$HOST_RT_TCP_OK" = true ] && [ "$DB_ONLY" != true ] && [ "$DOCKER_DB_RUNTIME_1045" = true ]; then
        emit_hint "database.diagnosis" \
            "Direct host-Bash TCP login SUCCEEDED as $(safe_display_value "$HOST_RT_TCP_CURR_USER" true), while Docker zatca-check returned MySQL 1045 (container_ips=${CONTAINER_IPS_DISPLAY}). Credentials work from 127.0.0.1; check Docker-source host grant matching, host-precedence shadowing, or Compose env/interpolation parity."
    elif [ "$HOST_RT_TCP_OK" = true ] && [ "$DB_ONLY" != true ] && [ "$DOCKER_DB_FAILED" = true ]; then
        emit_hint "database.diagnosis" \
            "Direct host-Bash TCP login SUCCEEDED as $(safe_display_value "$HOST_RT_TCP_CURR_USER" true), while Docker zatca-check failed. Host credentials are valid; check Docker-to-host networking (bind_address/firewall) or tenant schema/grants reported above."
    elif [ "$HOST_RT_TCP_OK" != true ] && [ "$DB_ONLY" != true ] && [ "$DOCKER_DB_CHECK_PASSED" = true ]; then
        emit_hint "database.diagnosis" \
            "Docker zatca-check PASSED while host 127.0.0.1 TCP was denied — account is scoped to Docker subnet host grant(s) rather than 127.0.0.1."
    elif [ "$HOST_RT_TCP_OK" != true ] && [ "$HOST_RT_SOCKET_OK" = true ]; then
        emit_hint "database.diagnosis" \
            "Direct host-Bash TCP (127.0.0.1:${HOST_MYSQL_PORT}) FAILED, while Unix socket (--protocol=SOCKET) SUCCEEDED as $(safe_display_value "$HOST_RT_SOCKET_CURR_USER" true). Credentials work on localhost socket only; add/fix TCP host grants or check bind_address."
    elif [ "$HOST_RT_TCP_OK" != true ] && [ "$HOST_RT_MYCNF_OK" = true ]; then
        emit_hint "database.diagnosis" \
            "Direct host-Bash TCP with --no-defaults and ${CONFIG_FILE} FAILED, while mysql reading ~/.my.cnf SUCCEEDED as $(safe_display_value "$HOST_RT_MYCNF_CURR_USER" true). ~/.my.cnf holds working credentials/options that differ from ${CONFIG_FILE}."
    elif [ "$HOST_RT_TCP_OK" != true ] && [ "$HOST_ONBOARD_SAME_TARGET" = true ] && [ "$HOST_ADMIN_USER" = "$HOST_RUNTIME_USER" ]; then
        emit_hint "database.diagnosis" \
            "ZATCA_DB_USER and ZATCA_ADMIN_DB_USER both use '$(safe_display_value "$HOST_RUNTIME_USER")', and ZATCA_ADMIN_DB_PASSWORD AUTHENTICATED over host TCP while ZATCA_DB_PASSWORD FAILED. Update ZATCA_DB_PASSWORD in ${CONFIG_FILE} to match ZATCA_ADMIN_DB_PASSWORD."
    elif [ "$HOST_RT_TCP_OK" != true ] && [ "$HOST_DEPLOY_ADMIN_OK" = true ] && [ "$HOST_DEPLOY_ADMIN_USER" = "$HOST_RUNTIME_USER" ]; then
        emit_hint "database.diagnosis" \
            "Deployment control-plane account '$(safe_display_value "$HOST_DEPLOY_ADMIN_USER")' from ${HOST_DEPLOY_ADMIN_SOURCE} AUTHENTICATED over host TCP, while ZATCA_DB_PASSWORD for the SAME user '$(safe_display_value "$HOST_RUNTIME_USER")' FAILED. The effective ZATCA_DB_PASSWORD in ${CONFIG_FILE} differs from the working deployment credential."
    elif [ "$HOST_RT_TCP_OK" != true ] && [ "$HOST_DEPLOY_ADMIN_OK" = true ]; then
        emit_hint "database.diagnosis" \
            "Host MySQL is reachable over TCP (verified via ${HOST_DEPLOY_ADMIN_SOURCE} user '$(safe_display_value "$HOST_DEPLOY_ADMIN_USER")'), while ZATCA_DB_USER='$(safe_display_value "$HOST_RUNTIME_USER")' failed (${HOST_RT_TCP_CODE:-error}). Review the mysql.user rows and account grants above for host precedence, account lock, SSL policy, or password mismatch."
    elif [ "$HOST_RT_TCP_OK" != true ]; then
        emit_hint "database.diagnosis" \
            "Direct host-Bash TCP login failed for '$(safe_display_value "$HOST_RUNTIME_USER")' at ${HOST_MYSQL_TCP_HOST}:${HOST_MYSQL_PORT} (${HOST_RT_TCP_CODE:-connection/auth error}); verify MySQL listens on TCP ${HOST_MYSQL_PORT} and check credentials in ${CONFIG_FILE}."
    fi
fi

# =============================================================================
# Stage 5: Direct NATS Connection, Daemon Health, Readiness (/healthz), JetStream (/jsz) & Logs
# =============================================================================
emit_stage "Stage 5/6: Direct NATS Connection, Daemon Health, Readiness & JetStream"

# -----------------------------------------------------------------------------
# Stage 5A: Direct NATS Wire-Protocol Probe Engine (stdlib Python 3, zero deps)
# -----------------------------------------------------------------------------
resolve_direct_nats_target() {
    local raw_url="${NATS_URL:-}"
    local default_port="${ZATCA_NATS_PORT:-4222}"
    if [ "$DAEMON_ENABLED" != true ] && [ -n "${NATS_PORT:-}" ]; then
        default_port="${NATS_PORT}"
    fi

    local scheme="nats"
    local configured_host="127.0.0.1"
    local port="$default_port"
    local target_class="loopback"
    local configured_url_display=""

    if [ -n "$raw_url" ]; then
        if [[ "$raw_url" == tls://* ]]; then
            scheme="tls"
            configured_url_display="$raw_url"
        elif [[ "$raw_url" == nats://* ]]; then
            scheme="nats"
            configured_url_display="$raw_url"
        else
            printf 'INVALID\t\t\t\t\t\n'
            return 0
        fi
        local hostport="${raw_url#*://}"
        hostport="${hostport%%/*}"
        if [[ "$hostport" == *"@"* ]] || [[ "$hostport" == *","* ]] || [[ "$hostport" =~ [[:space:]] ]]; then
            printf 'INVALID\t\t\t\t\t\n'
            return 0
        fi
        if [[ "$hostport" == "["*"]"* ]]; then
            configured_host="${hostport#\[}"
            configured_host="${configured_host%%\]*}"
            local rest="${hostport#*\]}"
            if [[ "$rest" == :* ]]; then
                port="${rest#:}"
            else
                port="4222"
            fi
        elif [[ "$hostport" == *:* ]]; then
            configured_host="${hostport%:*}"
            port="${hostport##*:}"
        else
            configured_host="$hostport"
            port="4222"
        fi
        if [ -z "$configured_host" ] || ! is_valid_port "$port"; then
            printf 'INVALID\t\t\t\t\t\n'
            return 0
        fi
    else
        if ! is_valid_port "$port"; then
            printf 'INVALID\t\t\t\t\t\n'
            return 0
        fi
        configured_url_display="nats://127.0.0.1:${port}"
    fi

    local tcp_host="$configured_host"
    case "${configured_host,,}" in
        host.docker.internal)
            tcp_host="127.0.0.1"
            target_class="host_gateway"
            ;;
        ""|localhost|127.0.0.1|::1)
            tcp_host="127.0.0.1"
            target_class="loopback"
            ;;
        *)
            target_class="custom_host"
            ;;
    esac

    printf '%s\t%s\t%s\t%s\t%s\t%s\n' \
        "$scheme" "$tcp_host" "$port" "$configured_host" "$target_class" "$configured_url_display"
}

run_direct_nats_probe() {
    local mode="$1"
    local scheme="$2"
    local tcp_host="$3"
    local port="$4"
    local tls_server_name="$5"
    local timeout_sec="$6"
    local check_js="$7"
    local shadowed_file="$8"
    local tenant_dbs_csv="$9"
    local transport="${NATS_PROBE_TRANSPORT:-direct}"
    local netns_pid="${NATS_PROBE_NETNS_PID:-}"
    local exec_cid="${NATS_PROBE_EXEC_CID:-}"
    local env_json_file="${NATS_PROBE_ENV_JSON_FILE:-}"

    local -a py_cmd=(python3 -)
    if [ "$transport" = "netns" ] && [[ "$netns_pid" =~ ^[0-9]+$ ]] && [ "$netns_pid" -gt 1 ]; then
        py_cmd=(nsenter -t "$netns_pid" -n -- python3 -)
        transport="direct"
    fi

    NATS_PROBE_USER="${NATS_USER:-}" \
    NATS_PROBE_PASS="${NATS_PASSWORD:-}" \
    NATS_PROBE_CA_FILE="${NATS_TLS_CA_FILE:-}" \
    NATS_PROBE_ENV_JSON_FILE="$env_json_file" \
    NATS_PROBE_TRANSPORT="$transport" \
    NATS_PROBE_EXEC_CID="$exec_cid" \
    "${py_cmd[@]}" "$mode" "$scheme" "$tcp_host" "$port" "$tls_server_name" "$timeout_sec" "$check_js" "$shadowed_file" "$tenant_dbs_csv" "${SECRETS_FILE:-}" <<'PY'
import json
import math
import os
import re
import secrets as py_secrets
import select
import socket
import ssl
import subprocess
import sys
import time

(
    mode,
    scheme,
    tcp_host,
    port_str,
    tls_server_name,
    timeout_str,
    check_js_str,
    shadowed_path,
    tenant_dbs_csv,
    secrets_path,
) = sys.argv[1:11]

port = int(port_str)
timeout_sec = float(timeout_str)
check_js = check_js_str == "1"
transport = os.environ.get("NATS_PROBE_TRANSPORT", "direct").strip() or "direct"
exec_cid = os.environ.get("NATS_PROBE_EXEC_CID", "").strip()
env_json_file = os.environ.get("NATS_PROBE_ENV_JSON_FILE", "").strip()

host_ca_file = os.environ.get("NATS_PROBE_CA_FILE", "").strip()
known_secret_keys = {
    "OTEL_EXPORTER_OTLP_HEADERS",
    "ZATCA_OTEL_EXPORTER_OTLP_HEADERS",
}
secret_key_re = re.compile(
    r"(?:PASS|PASSWORD|PASSWD|SECRET|TOKEN|ENCRYPT_KEY|PRIVATE_KEY|API_KEY|AUTH_KEY|OTLP_HEADERS)",
    re.IGNORECASE,
)

secret_vals = []
if secrets_path and os.path.isfile(secrets_path):
    try:
        with open(secrets_path, "r", encoding="utf-8", errors="replace") as fh:
            secret_vals = [line.rstrip("\n") for line in fh if len(line.rstrip("\n")) >= 4]
    except OSError:
        secret_vals = []

if env_json_file and os.path.isfile(env_json_file):
    container_env = {}
    try:
        items = json.load(open(env_json_file, "r", encoding="utf-8"))
        if isinstance(items, list):
            for item in items:
                if isinstance(item, str) and "=" in item:
                    k, v = item.split("=", 1)
                    container_env[k] = v
                    if (k in known_secret_keys or secret_key_re.search(k)) and len(v.strip()) >= 4 and v.strip() not in secret_vals:
                        secret_vals.append(v.strip())
    except Exception:
        container_env = {}
    user = container_env.get("NATS_USER", "")
    password = container_env.get("NATS_PASSWORD", "")
    ca_file = container_env.get("NATS_TLS_CA_FILE", "").strip()
    if ca_file and not os.path.isfile(ca_file) and host_ca_file and os.path.isfile(host_ca_file):
        ca_file = host_ca_file
    elif not ca_file and host_ca_file and os.path.isfile(host_ca_file):
        ca_file = host_ca_file
else:
    user = os.environ.get("NATS_PROBE_USER", "")
    password = os.environ.get("NATS_PROBE_PASS", "")
    ca_file = host_ca_file

tenant_dbs = [d.strip() for d in tenant_dbs_csv.split(",") if d.strip()]

if len(password) >= 4 and password not in secret_vals:
    secret_vals.append(password)
secret_vals.sort(key=len, reverse=True)


def redact(text):
    if not isinstance(text, str):
        text = str(text)
    for sec in secret_vals:
        if sec and sec in text:
            text = text.replace(sec, "[REDACTED]")
    text = re.sub(r"[\x00-\x1f\x7f]+", " ", text)
    text = re.sub(r"([a-zA-Z][a-zA-Z0-9+.-]*://)([^:@/\s]+):([^@/\s]+)@", r"\1[REDACTED]@", text)
    text = re.sub(
        r'(?i)\b([A-Za-z0-9_.-]*(?:password|passwd|pass|pwd|secret|token|authorization))\s*([:=])\s*("[^"]*"|\'[^\']*\'|[^\s,;}\]]+)',
        lambda m: f"{m.group(1)}{m.group(2)}[REDACTED]",
        text,
    )
    text = text.replace("\t", " ").strip()
    return text[:240]


def emit(*cols):
    cleaned = [str(c).replace("\t", " ").replace("\r", "").replace("\n", " ") for c in cols]
    print("\t".join(cleaned))


class NatsError(Exception):
    def __init__(self, code, detail):
        super().__init__(detail)
        self.code = code
        self.detail = detail


class NatsWireClient:
    def __init__(self, host, port_num, scheme_name, sni_host, timeout_s, ca_path="", transport_mode="direct", container_id=""):
        self.host = host
        self.port = port_num
        self.scheme = scheme_name
        self.sni_host = sni_host or host
        self.timeout = timeout_s
        self.ca_path = ca_path
        self.transport_mode = transport_mode
        self.container_id = container_id
        self.sock = None
        self.proc = None
        self._got_any_data = False
        self._connect_started = 0.0
        self._buf = bytearray()
        self.info = {}
        self.tls_active = False
        self.rtt_ms = 0
        self._sid = 0

    def close(self):
        if self.sock is not None:
            try:
                self.sock.close()
            except OSError:
                pass
            self.sock = None
        if self.proc is not None:
            for stream in (self.proc.stdin, self.proc.stdout, self.proc.stderr):
                if stream is not None:
                    try:
                        stream.close()
                    except OSError:
                        pass
            if self.proc.poll() is None:
                try:
                    self.proc.terminate()
                    self.proc.wait(timeout=0.5)
                except Exception:
                    try:
                        self.proc.kill()
                        self.proc.wait(timeout=0.5)
                    except Exception:
                        pass
            self.proc = None

    def _recv_more(self, deadline):
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            code = "tcp_timeout" if (self.proc is not None and not self._got_any_data) else "timeout"
            raise NatsError(code, f"timed out after {self.timeout:g}s waiting for NATS response")
        if self.proc is not None:
            fd = self.proc.stdout.fileno()
            try:
                rlist, _, _ = select.select([fd], [], [], remaining)
            except (OSError, ValueError) as exc:
                raise NatsError("tcp_error", f"container exec read select failed: {redact(str(exc))}")
            if not rlist:
                code = "tcp_timeout" if not self._got_any_data else "timeout"
                raise NatsError(code, f"timed out after {self.timeout:g}s waiting for NATS response via container")
            try:
                chunk = os.read(fd, 4096)
            except OSError as exc:
                raise NatsError("tcp_error", f"container exec read failed: {redact(str(exc))}")
            if chunk:
                self._got_any_data = True
                self._buf.extend(chunk)
                return
            try:
                self.proc.wait(timeout=1.0)
            except subprocess.TimeoutExpired:
                self.proc.kill()
                try:
                    self.proc.wait(timeout=1.0)
                except Exception:
                    pass
            rc = self.proc.returncode
            stderr_text = ""
            if self.proc.stderr is not None:
                try:
                    stderr_text = self.proc.stderr.read().decode("utf-8", errors="replace").strip()
                except OSError:
                    stderr_text = ""
            low = stderr_text.lower()
            if rc == 127:
                raise NatsError("exec_nc_unavailable", "nc is not installed in container")
            if rc == 2 and ("usage" in low or "invalid option" in low or "unrecognized option" in low):
                raise NatsError("exec_nc_unavailable", f"container nc rejected options: {redact(stderr_text)}")
            if not self._got_any_data:
                if "refused" in low:
                    raise NatsError("connection_refused", f"container TCP connection refused to {redact(self.host)}:{self.port}: {redact(stderr_text)}")
                if any(tok in low for tok in ("bad address", "not known", "temporary failure in name resolution", "could not resolve", "no address associated", "unknown host")):
                    raise NatsError("dns_failed", f"container DNS resolution failed for {redact(self.host)}: {redact(stderr_text)}")
                if "timed out" in low or "timeout" in low:
                    raise NatsError("tcp_timeout", f"container TCP connect timed out to {redact(self.host)}:{self.port}: {redact(stderr_text)}")
                if "no route" in low or "unreachable" in low:
                    raise NatsError("tcp_error", f"container network unreachable to {redact(self.host)}:{self.port}: {redact(stderr_text)}")
                if not stderr_text and rc not in (None, 0):
                    elapsed = time.monotonic() - self._connect_started
                    if elapsed < max(0.5, self.timeout * 0.8):
                        raise NatsError("connection_refused", f"container TCP connect to {redact(self.host)}:{self.port} failed immediately (nc exit {rc})")
                    raise NatsError("tcp_timeout", f"container TCP connect timed out to {redact(self.host)}:{self.port} (nc exit {rc})")
                if stderr_text:
                    raise NatsError("tcp_error", f"container TCP connect failed to {redact(self.host)}:{self.port} (nc exit {rc}): {redact(stderr_text)}")
                raise NatsError("connection_closed", f"container nc closed before NATS INFO banner from {redact(self.host)}:{self.port}")
            raise NatsError("connection_closed", "NATS server closed the connection unexpectedly")

        self.sock.settimeout(remaining)
        try:
            chunk = self.sock.recv(4096)
        except socket.timeout:
            raise NatsError("timeout", f"timed out after {self.timeout:g}s waiting for NATS response")
        except ssl.SSLError as exc:
            raise NatsError("tls_error", f"TLS read failed: {redact(str(exc))}")
        except OSError as exc:
            raise NatsError("tcp_error", f"socket read failed: {redact(str(exc))}")
        if not chunk:
            raise NatsError("connection_closed", "NATS server closed the connection unexpectedly")
        self._got_any_data = True
        self._buf.extend(chunk)

    def _read_line(self, deadline):
        while True:
            idx = self._buf.find(b"\r\n")
            if idx >= 0:
                line = bytes(self._buf[:idx])
                del self._buf[: idx + 2]
                return line
            lf_idx = self._buf.find(b"\n")
            if lf_idx >= 0:
                line = bytes(self._buf[:lf_idx])
                del self._buf[: lf_idx + 1]
                return line
            if len(self._buf) > 65536:
                raise NatsError("protocol_error", "port returned an oversized non-NATS banner")
            self._recv_more(deadline)

    def _read_exact(self, n, deadline):
        while len(self._buf) < n:
            self._recv_more(deadline)
        data = bytes(self._buf[:n])
        del self._buf[:n]
        return data

    def _send(self, payload):
        if self.proc is not None:
            fd = self.proc.stdin.fileno()
            view = memoryview(payload)
            total = 0
            try:
                while total < len(view):
                    written = os.write(fd, view[total:])
                    if written <= 0:
                        raise OSError("short write to container nc")
                    total += written
            except BrokenPipeError:
                raise NatsError("connection_closed", "NATS server closed the connection during write")
            except OSError as exc:
                raise NatsError("tcp_error", f"container exec write failed: {redact(str(exc))}")
            return
        try:
            self.sock.sendall(payload)
        except socket.timeout:
            raise NatsError("timeout", f"timed out after {self.timeout:g}s sending to NATS")
        except ssl.SSLError as exc:
            raise NatsError("tls_error", f"TLS write failed: {redact(str(exc))}")
        except OSError as exc:
            raise NatsError("tcp_error", f"socket write failed: {redact(str(exc))}")

    def _classify_server_err(self, raw_msg):
        clean = redact(raw_msg.strip().strip("'\""))
        lower = clean.lower()
        if "authorization violation" in lower or "authentication" in lower or "user" in lower and "password" in lower:
            return NatsError("auth_failed", clean or "Authorization Violation")
        if "permissions violation" in lower:
            return NatsError("permission_denied", clean or "Permissions Violation")
        if "secure connection" in lower or "tls" in lower:
            return NatsError("tls_required", clean or "TLS Required")
        return NatsError("nats_error", clean or "NATS server returned -ERR")

    def _read_op(self, deadline):
        while True:
            raw_line = self._read_line(deadline)
            text = raw_line.decode("utf-8", errors="replace").strip()
            if not text:
                continue
            parts = text.split()
            op = parts[0].upper()
            if op == "PING":
                self._send(b"PONG\r\n")
                continue
            if op == "PONG":
                return ("PONG", None)
            if op == "+OK":
                return ("+OK", None)
            if op == "-ERR":
                rest = text[4:].strip()
                return ("-ERR", rest)
            if op == "INFO":
                return ("INFO", text[4:].strip())
            if op == "MSG":
                # MSG <subject> <sid> [reply-to] <#bytes>
                if len(parts) not in (4, 5):
                    raise NatsError("protocol_error", "malformed MSG frame from NATS server")
                subject = parts[1]
                sid = parts[2]
                reply_to = parts[3] if len(parts) == 5 else ""
                try:
                    nbytes = int(parts[-1])
                except ValueError:
                    raise NatsError("protocol_error", "invalid MSG byte count from NATS server")
                if nbytes < 0 or nbytes > 16 * 1024 * 1024:
                    raise NatsError("protocol_error", "out-of-range MSG byte count from NATS server")
                body = self._read_exact(nbytes, deadline)
                crlf = self._read_exact(2, deadline)
                if crlf != b"\r\n":
                    raise NatsError("protocol_error", "malformed MSG frame terminator")
                return ("MSG", subject, sid, reply_to, "", body)
            if op == "HMSG":
                # HMSG <subject> <sid> [reply-to] <#hdr-bytes> <#total-bytes>
                if len(parts) not in (5, 6):
                    raise NatsError("protocol_error", "malformed HMSG frame from NATS server")
                subject = parts[1]
                sid = parts[2]
                reply_to = parts[3] if len(parts) == 6 else ""
                try:
                    hdr_bytes = int(parts[-2])
                    total_bytes = int(parts[-1])
                except ValueError:
                    raise NatsError("protocol_error", "invalid HMSG byte counts from NATS server")
                if hdr_bytes < 0 or total_bytes < hdr_bytes or total_bytes > 16 * 1024 * 1024:
                    raise NatsError("protocol_error", "out-of-range HMSG byte counts from NATS server")
                raw_frame = self._read_exact(total_bytes, deadline)
                crlf = self._read_exact(2, deadline)
                if crlf != b"\r\n":
                    raise NatsError("protocol_error", "malformed HMSG frame terminator")
                hdr_text = raw_frame[:hdr_bytes].decode("utf-8", errors="replace")
                body = raw_frame[hdr_bytes:]
                status_line = hdr_text.splitlines()[0].strip() if hdr_text else ""
                return ("HMSG", subject, sid, reply_to, status_line, body)
            raise NatsError("protocol_error", f"unexpected NATS protocol frame ({redact(op)})")

    def connect(self, auth_user, auth_pass):
        self._connect_started = time.monotonic()
        deadline = self._connect_started + self.timeout
        if self.transport_mode == "exec_nc":
            if self.scheme == "tls":
                raise NatsError("exec_nc_unavailable", "exec_nc transport does not support TLS")
            if not self.container_id:
                raise NatsError("exec_nc_unavailable", "missing container ID for exec_nc transport")
            nc_timeout = str(max(1, int(math.ceil(self.timeout))))
            cmd = [
                "docker", "exec", "-i", self.container_id,
                "sh", "-c",
                'command -v nc >/dev/null 2>&1 || exit 127; exec nc -w "$3" "$1" "$2"',
                "_", self.host, str(self.port), nc_timeout,
            ]
            try:
                self.proc = subprocess.Popen(
                    cmd,
                    stdin=subprocess.PIPE,
                    stdout=subprocess.PIPE,
                    stderr=subprocess.PIPE,
                    bufsize=0,
                )
            except OSError as exc:
                raise NatsError("exec_nc_unavailable", f"could not spawn docker exec nc: {redact(str(exc))}")
        else:
            try:
                self.sock = socket.create_connection((self.host, self.port), timeout=self.timeout)
            except socket.gaierror as exc:
                raise NatsError("dns_failed", f"DNS resolution failed for {redact(self.host)}: {redact(str(exc))}")
            except ConnectionRefusedError:
                raise NatsError("connection_refused", f"TCP connection refused at {redact(self.host)}:{self.port}")
            except socket.timeout:
                raise NatsError("tcp_timeout", f"TCP connect timed out after {self.timeout:g}s to {redact(self.host)}:{self.port}")
            except OSError as exc:
                raise NatsError("tcp_error", f"TCP connect failed to {redact(self.host)}:{self.port}: {redact(str(exc))}")

        raw_banner = self._read_line(deadline).decode("utf-8", errors="replace")
        if not raw_banner.startswith("INFO "):
            preview = redact(raw_banner[:40])
            raise NatsError(
                "protocol_error",
                f"port {self.port} did not return a NATS INFO banner (got '{preview}')",
            )
        try:
            info = json.loads(raw_banner[5:].strip())
            if not isinstance(info, dict):
                raise ValueError("INFO not dict")
        except Exception:
            raise NatsError("protocol_error", "NATS INFO banner contained invalid JSON")
        self.info = info

        server_tls_required = bool(info.get("tls_required", False))
        server_tls_available = bool(info.get("tls_available", False))
        if self.scheme == "nats" and server_tls_required:
            raise NatsError(
                "tls_required",
                "NATS server requires TLS (tls_required=true), but NATS_URL uses plaintext nats://",
            )
        if self.scheme == "tls":
            if not server_tls_required and not server_tls_available:
                raise NatsError(
                    "tls_not_supported",
                    "NATS_URL specifies tls://, but server INFO does not advertise TLS support",
                )
            self.sock.settimeout(max(0.1, deadline - time.monotonic()))
            try:
                ctx = ssl.create_default_context(cafile=self.ca_path if self.ca_path else None)
                self.sock = ctx.wrap_socket(self.sock, server_hostname=self.sni_host)
            except ssl.SSLError as exc:
                raise NatsError("tls_error", f"TLS handshake failed: {redact(str(exc))}")
            except socket.timeout:
                raise NatsError("timeout", "TLS handshake timed out")
            except OSError as exc:
                raise NatsError("tls_error", f"TLS setup/wrap failed: {redact(str(exc))}")
            self.tls_active = True

        connect_obj = {
            "verbose": False,
            "pedantic": False,
            "tls_required": self.tls_active,
            "lang": "python",
            "version": "1.0.0",
            "protocol": 1,
            "echo": False,
            "headers": True,
            "no_responders": True,
        }
        if auth_user:
            connect_obj["user"] = auth_user
        if auth_pass:
            connect_obj["pass"] = auth_pass

        t0 = time.monotonic()
        wire = f"CONNECT {json.dumps(connect_obj, separators=(',', ':'))}\r\nPING\r\n".encode("utf-8")
        self._send(wire)

        while True:
            frame = self._read_op(deadline)
            kind = frame[0]
            if kind == "PONG":
                self.rtt_ms = max(0, int(round((time.monotonic() - t0) * 1000)))
                return
            if kind == "-ERR":
                raise self._classify_server_err(frame[1])

    def request(self, subject, payload_bytes):
        self._sid += 1
        sid = str(self._sid)
        inbox = f"_INBOX.verify.{py_secrets.token_hex(8)}.{sid}"
        deadline = time.monotonic() + self.timeout
        cmd = (
            f"SUB {inbox} {sid}\r\n"
            f"UNSUB {sid} 1\r\n"
            f"PUB {subject} {inbox} {len(payload_bytes)}\r\n"
        ).encode("utf-8") + payload_bytes + b"\r\n"
        self._send(cmd)

        while True:
            frame = self._read_op(deadline)
            kind = frame[0]
            if kind == "-ERR":
                raise self._classify_server_err(frame[1])
            if kind in ("MSG", "HMSG"):
                _, _subj, frame_sid, _reply, status_line, body = frame
                if frame_sid != sid:
                    continue
                if kind == "HMSG" and re.match(r"^NATS/1\.0\s+503\b", status_line):
                    return ("no_responders", status_line, body)
                return ("reply", status_line, body)


def probe_onboarding(client, db_name):
    subject = f"control.zatca.onboard.{db_name}.0"
    # Side-effect-free validation probe: DecodeOnboardRequest rejects empty
    # tenant_key/otp and zero branch_id synchronously before DB/Fatoora/alerts.
    payload = json.dumps(
        {"db_name": db_name, "tenant_key": "", "branch_id": 0, "otp": ""},
        separators=(",", ":"),
    ).encode("utf-8")
    try:
        status, status_line, body = client.request(subject, payload)
    except NatsError as exc:
        emit("ONBOARD", db_name, "FAIL", exc.code, redact(exc.detail))
        return
    if status == "no_responders":
        emit("ONBOARD", db_name, "NO_RESPONDER", "no_responders", redact(status_line or "NATS/1.0 503"))
        return
    try:
        resp = json.loads(body.decode("utf-8", errors="replace"))
    except Exception:
        emit("ONBOARD", db_name, "FAIL", "invalid_response", "responder returned non-JSON payload")
        return
    if not isinstance(resp, dict) or not isinstance(resp.get("accepted"), bool):
        emit("ONBOARD", db_name, "FAIL", "invalid_response", "responder JSON missing boolean 'accepted' field")
        return
    if resp["accepted"] is True:
        emit(
            "ONBOARD",
            db_name,
            "UNEXPECTED_ACCEPT",
            "unexpected_accept",
            "empty-payload validation probe was unexpectedly accepted",
        )
        return
    err_msg = redact(str(resp.get("error", "rejected empty probe")))
    emit("ONBOARD", db_name, "OK", "responder_available", err_msg)


client = NatsWireClient(tcp_host, port, scheme, tls_server_name, timeout_sec, ca_file, transport, exec_cid)
try:
    client.connect(user, password)
except NatsError as exc:
    client.close()
    emit("CONN", "FAIL", exc.code, redact(exc.detail))
    if mode == "full" and exc.code == "auth_failed" and shadowed_path and os.path.isfile(shadowed_path):
        try:
            candidates = json.load(open(shadowed_path, "r", encoding="utf-8"))
        except Exception:
            candidates = []
        for item in candidates:
            sh_pass = item.get("value", "")
            sh_line = item.get("line", "")
            sh_eff = item.get("effective_line", "")
            if not sh_pass:
                continue
            if len(sh_pass) >= 4 and sh_pass not in secret_vals:
                secret_vals.append(sh_pass)
                secret_vals.sort(key=len, reverse=True)
            sh_client = NatsWireClient(tcp_host, port, scheme, tls_server_name, timeout_sec, ca_file)
            try:
                sh_client.connect(user, sh_pass)
                emit("SHADOW", "OK", str(sh_line), str(sh_eff))
                break
            except NatsError as sh_exc:
                emit("SHADOW", "FAIL", str(sh_line), sh_exc.code)
            finally:
                sh_client.close()
    raise SystemExit(0)

try:
    ver = redact(str(client.info.get("version", "unknown")))
    js_adv = "true" if client.info.get("jetstream") is True else "false"
    auth_req = "true" if client.info.get("auth_required") is True else "false"
    tls_str = "true" if client.tls_active else "false"
    emit("CONN", "OK", ver, str(client.rtt_ms), tls_str, js_adv, auth_req)

    if check_js:
        if client.info.get("jetstream") is False:
            emit("JS", "FAIL", "jetstream_disabled", "server INFO reports jetstream=false")
        else:
            try:
                js_status, js_status_line, js_body = client.request("$JS.API.STREAM.INFO.ZATCA", b"")
                if js_status == "no_responders":
                    emit(
                        "JS",
                        "FAIL",
                        "jetstream_disabled",
                        f"$JS.API.STREAM.INFO.ZATCA returned no responders ({redact(js_status_line or '503')})",
                    )
                else:
                    try:
                        js_doc = json.loads(js_body.decode("utf-8", errors="replace"))
                    except Exception:
                        emit("JS", "FAIL", "jetstream_invalid_json", "$JS.API.STREAM.INFO.ZATCA returned invalid JSON")
                        js_doc = None
                    if isinstance(js_doc, dict):
                        js_err = js_doc.get("error")
                        if isinstance(js_err, dict):
                            err_code = js_err.get("err_code")
                            http_code = js_err.get("code")
                            desc = redact(str(js_err.get("description", "JetStream API error")))
                            if err_code == 10059 or http_code == 404:
                                emit("JS", "FAIL", "stream_missing", f"stream ZATCA not found ({desc})")
                            else:
                                emit("JS", "FAIL", "jetstream_error", f"code={http_code} err_code={err_code} {desc}")
                        else:
                            cfg = js_doc.get("config") if isinstance(js_doc.get("config"), dict) else {}
                            state = js_doc.get("state") if isinstance(js_doc.get("state"), dict) else {}
                            stream_name = str(cfg.get("name", ""))
                            if stream_name and stream_name != "ZATCA":
                                emit("JS", "FAIL", "stream_mismatch", f"unexpected stream name '{redact(stream_name)}'")
                            else:
                                msgs = state.get("messages", 0)
                                consumers = state.get("consumer_count", 0)
                                subjects = cfg.get("subjects", [])
                                subj_disp = ",".join(redact(str(s)) for s in subjects[:6]) if isinstance(subjects, list) else ""
                                emit("JS", "OK", str(msgs), str(consumers), subj_disp)
                    elif js_doc is not None:
                        emit("JS", "FAIL", "jetstream_invalid_json", "$JS.API.STREAM.INFO.ZATCA response is not a JSON object")
            except NatsError as js_exc:
                emit("JS", "FAIL", js_exc.code, redact(js_exc.detail))

    for db_name in tenant_dbs:
        probe_onboarding(client, db_name)
finally:
    client.close()
PY
}

NATS_CONNECTION_OK=false
NATS_LAST_ERR_CODE=""
DEPLOYED_NATS_VERIFIED=false
DEPLOYED_APP_NATS_VERIFIED_COUNT=0
NATS_RESOLVED_SCHEME=""
NATS_RESOLVED_TCP_HOST=""
NATS_RESOLVED_PORT=""
NATS_RESOLVED_CONFIG_HOST=""
NATS_RESOLVED_CLASS=""
NATS_RESOLVED_URL_DISPLAY=""
NATS_PROBE_TIMEOUT="${ZATCA_NATS_VERIFY_TIMEOUT:-5}"
if ! [[ "$NATS_PROBE_TIMEOUT" =~ ^[0-9]+$ ]] || [ "$NATS_PROBE_TIMEOUT" -lt 1 ] || [ "$NATS_PROBE_TIMEOUT" -gt 30 ]; then
    NATS_PROBE_TIMEOUT=5
fi

if [ "$DB_ONLY" = true ]; then
    emit_info "nats.connection" "skipped direct NATS connection verification (--db-only mode)"
elif [ "$NATS_ONLY" != true ] && [ "$DAEMON_ENABLED" != true ]; then
    emit_info "nats.connection" "skipped direct NATS connection verification because ZATCA_DAEMON_ENABLED is disabled"
elif [ "$HAS_PYTHON" != true ]; then
    mark_failure "NOT VERIFIED" "nats.connection" "Python 3 is unavailable; cannot run direct NATS wire-protocol verification"
elif [ "$NATS_ONLY" = true ] && [ "$CONFIG_BLOCKED" = true ]; then
    mark_failure "NOT VERIFIED" "nats.connection" "skipped direct NATS connection probe because Stage 1 NATS configuration validation failed"
elif [ "$NATS_ONLY" != true ] && [ "$CONFIG_BLOCKED" = true ]; then
    emit_info "nats.connection" "skipped direct NATS connection probe because Stage 1 configuration validation failed (use --nats-only to test NATS independently)"
elif [ -z "${NATS_USER:-}" ] || [ -z "${NATS_PASSWORD:-}" ]; then
    mark_failure "NOT VERIFIED" "nats.connection" "skipped direct NATS connection probe because NATS_USER or NATS_PASSWORD is missing"
else
    nats_target_line="$(resolve_direct_nats_target)"
    IFS=$'\t' read -r NATS_RESOLVED_SCHEME NATS_RESOLVED_TCP_HOST NATS_RESOLVED_PORT NATS_RESOLVED_CONFIG_HOST NATS_RESOLVED_CLASS NATS_RESOLVED_URL_DISPLAY <<< "$nats_target_line"
    if [ "$NATS_RESOLVED_SCHEME" = "INVALID" ] || [ -z "$NATS_RESOLVED_TCP_HOST" ] || ! is_valid_port "$NATS_RESOLVED_PORT"; then
        mark_failure "FAIL" "nats.connection" "cannot resolve a valid direct NATS host/port from NATS_URL / ZATCA_NATS_PORT"
        add_next_step "Fix NATS_URL or ZATCA_NATS_PORT in ${CONFIG_FILE} so it points to a valid NATS host and TCP port"
    else
        emit_info "nats.target" \
            "mode=direct_nats_tcp class=${NATS_RESOLVED_CLASS} scheme=${NATS_RESOLVED_SCHEME} host=$(safe_display_value "$NATS_RESOLVED_TCP_HOST") port=${NATS_RESOLVED_PORT} configured_host=$(safe_display_value "$NATS_RESOLVED_CONFIG_HOST") user=$(safe_display_value "${NATS_USER:-}")"

        tenant_dbs_csv=""
        if [ "${#ARG_TENANT_DBS[@]}" -gt 0 ]; then
            tenant_dbs_csv="$(IFS=,; printf '%s' "${ARG_TENANT_DBS[*]}")"
        fi

        nats_probe_output="$(
            run_direct_nats_probe \
                "full" \
                "$NATS_RESOLVED_SCHEME" \
                "$NATS_RESOLVED_TCP_HOST" \
                "$NATS_RESOLVED_PORT" \
                "$NATS_RESOLVED_CONFIG_HOST" \
                "$NATS_PROBE_TIMEOUT" \
                "1" \
                "${SHADOWED_NATS_PASSWORDS_FILE:-}" \
                "$tenant_dbs_csv" 2>/dev/null || true
        )"

        if [ -z "$nats_probe_output" ]; then
            mark_failure "NOT VERIFIED" "nats.connection" "direct NATS wire probe produced no output"
        else
            while IFS=$'\t' read -r ntag nf1 nf2 nf3 nf4 nf5 nf6; do
                case "$ntag" in
                    CONN)
                        if [ "$nf1" = "OK" ]; then
                            NATS_CONNECTION_OK=true
                            emit_pass "nats.connection" \
                                "direct NATS connection, auth, and PING/PONG succeeded (server=${nf2} rtt=${nf3}ms tls=${nf4} jetstream=${nf5} auth_required=${nf6})"
                        else
                            nats_err_code="$nf2"
                            nats_err_detail="$nf3"
                            NATS_LAST_ERR_CODE="$nats_err_code"
                            mark_failure "FAIL" "nats.connection" \
                                "direct NATS connection failed (${nats_err_code}: ${nats_err_detail})"
                            case "$nats_err_code" in
                                connection_refused)
                                    emit_hint "nats.connection" \
                                        "Nothing accepted TCP connections on ${NATS_RESOLVED_TCP_HOST}:${NATS_RESOLVED_PORT}. Confirm zatca-daemon (embedded NATS) is running and publishing host port ${NATS_RESOLVED_PORT}."
                                    add_next_step "Start or verify the NATS listener on ${NATS_RESOLVED_TCP_HOST}:${NATS_RESOLVED_PORT} (e.g. bash scripts/setup-zatca-daemon.sh --config ${CONFIG_FILE})"
                                    ;;
                                auth_failed)
                                    emit_hint "nats.connection" \
                                        "NATS rejected NATS_USER/NATS_PASSWORD from ${CONFIG_FILE}. Verify NATS credentials match the running NATS server / zatca-daemon container."
                                    add_next_step "Verify NATS_USER and NATS_PASSWORD in ${CONFIG_FILE} match the running NATS server (recreate zatca-daemon if rotated)"
                                    ;;
                                tls_required)
                                    emit_hint "nats.connection" \
                                        "The NATS server requires TLS, while the configured target used plaintext nats://."
                                    add_next_step "Update NATS_URL in ${CONFIG_FILE} to use tls:// and ensure TLS certificates are trusted"
                                    ;;
                                tls_not_supported|tls_error)
                                    emit_hint "nats.connection" \
                                        "TLS negotiation with NATS failed (${nats_err_code}). Verify server TLS configuration and NATS_TLS_CA_FILE / scheme."
                                    add_next_step "Verify TLS configuration between ${CONFIG_FILE} (NATS_URL) and the NATS server"
                                    ;;
                                protocol_error)
                                    emit_hint "nats.connection" \
                                        "Port ${NATS_RESOLVED_PORT} responded, but not with the NATS wire protocol. Check for another service occupying ZATCA_NATS_PORT."
                                    add_next_step "Check which process listens on ${NATS_RESOLVED_TCP_HOST}:${NATS_RESOLVED_PORT} and align ZATCA_NATS_PORT / NATS_URL in ${CONFIG_FILE}"
                                    ;;
                                dns_failed)
                                    add_next_step "Verify DNS resolution for NATS host $(safe_display_value "$NATS_RESOLVED_CONFIG_HOST") from this host"
                                    ;;
                                timeout|tcp_timeout)
                                    add_next_step "Check host firewall and network reachability to NATS at ${NATS_RESOLVED_TCP_HOST}:${NATS_RESOLVED_PORT}"
                                    ;;
                                *)
                                    add_next_step "Inspect NATS server logs and connectivity to ${NATS_RESOLVED_TCP_HOST}:${NATS_RESOLVED_PORT}"
                                    ;;
                            esac
                        fi
                        ;;
                    SHADOW)
                        if [ "$nf1" = "OK" ]; then
                            emit_warn "nats.connection.shadowed_password" \
                                "EARLIER shadowed NATS_PASSWORD on line ${nf2} of ${CONFIG_FILE} AUTHENTICATED to NATS, whereas effective line ${nf3} FAILED — duplicate definition in ${CONFIG_FILE} is overriding the working password (values withheld)"
                            add_next_step "Remove the stale duplicate NATS_PASSWORD on line ${nf3} of ${CONFIG_FILE} (earlier line ${nf2} authenticated to NATS), then recreate zatca-daemon"
                        else
                            emit_info "nats.connection.shadowed_password" \
                                "shadowed NATS_PASSWORD on line ${nf2} of ${CONFIG_FILE} also failed NATS authentication (${nf3})"
                        fi
                        ;;
                    JS)
                        if [ "$nf1" = "OK" ]; then
                            emit_pass "nats.jetstream" \
                                "direct NATS JetStream query confirmed stream=ZATCA (messages=${nf2} consumers=${nf3} subjects=${nf4:-none})"
                        elif [ "$nf2" = "stream_missing" ] && [ "$NATS_ONLY" = true ] && [ "$DAEMON_ENABLED" != true ]; then
                            emit_warn "nats.jetstream" \
                                "JetStream is reachable directly over NATS, but stream 'ZATCA' does not exist yet (ZATCA_DAEMON_ENABLED is disabled)"
                        else
                            mark_failure "FAIL" "nats.jetstream" \
                                "direct NATS JetStream stream 'ZATCA' check failed (${nf2}: ${nf3})"
                            case "$nf2" in
                                jetstream_disabled)
                                    add_next_step "Ensure NATS JetStream is enabled on the target NATS server (embedded in zatca-daemon)"
                                    ;;
                                stream_missing)
                                    add_next_step "Inspect zatca-daemon startup logs to confirm embedded JetStream initialized the ZATCA stream"
                                    ;;
                                permission_denied)
                                    add_next_step "Verify NATS_USER permissions allow read-only JetStream API queries (\$JS.API.STREAM.INFO.ZATCA)"
                                    ;;
                                *)
                                    add_next_step "Verify JetStream health and stream ZATCA on NATS at ${NATS_RESOLVED_TCP_HOST}:${NATS_RESOLVED_PORT}"
                                    ;;
                            esac
                        fi
                        ;;
                    ONBOARD)
                        ob_db="$nf1"
                        ob_status="$nf2"
                        ob_code="$nf3"
                        ob_detail="$nf4"
                        case "$ob_status" in
                            OK)
                                emit_pass "nats.onboard.${ob_db}" \
                                    "live ZATCA onboarding responder active on control.zatca.onboard.${ob_db}.* (side-effect-free validation probe rejected empty payload as expected)"
                                ;;
                            NO_RESPONDER)
                                mark_failure "FAIL" "nats.onboard.${ob_db}" \
                                    "no active ZATCA onboarding responder subscribed on control.zatca.onboard.${ob_db}.* (NATS 503 No Responders)"
                                emit_hint "nats.onboard.${ob_db}" \
                                    "Backend onboarding requests for DBNAME=${ob_db} will receive 503 until zatca-daemon subscribes to control.zatca.onboard.${ob_db}.*. Confirm the tenant is registered/enabled in zatca_master, matches TENANT_DB_PREFIX, and zatca-daemon is connected to this NATS server."
                                add_next_step "Verify tenant DB '${ob_db}' is enabled in zatca_master and within TENANT_DB_PREFIX, then check zatca-daemon logs"
                                ;;
                            UNEXPECTED_ACCEPT)
                                mark_failure "FAIL" "nats.onboard.${ob_db}" \
                                    "SAFETY FAIL: side-effect-free empty onboarding probe on control.zatca.onboard.${ob_db}.0 was unexpectedly accepted (${ob_detail})"
                                ;;
                            *)
                                mark_failure "FAIL" "nats.onboard.${ob_db}" \
                                    "onboarding responder probe on control.zatca.onboard.${ob_db}.0 failed (${ob_code}: ${ob_detail})"
                                ;;
                        esac
                        ;;
                esac
            done <<< "$nats_probe_output"

            if [ "$NATS_CONNECTION_OK" != true ] && [ "${#ARG_TENANT_DBS[@]}" -gt 0 ]; then
                for ob_db in "${ARG_TENANT_DBS[@]}"; do
                    mark_failure "NOT VERIFIED" "nats.onboard.${ob_db}" \
                        "skipped onboarding responder probe for ${ob_db} because direct NATS connection failed"
                done
            fi
        fi
    fi
fi

# -----------------------------------------------------------------------------
# Stage 5A-2: Deployed NATS Server Container Inspection (Docker, when reachable)
# -----------------------------------------------------------------------------
if [ "$DB_ONLY" != true ] && { [ "$NATS_ONLY" = true ] || [ "$DAEMON_ENABLED" = true ]; } &&
    [ "$HAS_PYTHON" = true ] && [ -n "$NATS_RESOLVED_PORT" ]; then
    if [ "$NATS_RESOLVED_CLASS" != "host_gateway" ] && [ "$NATS_RESOLVED_CLASS" != "loopback" ]; then
        emit_info "nats.deployed_server" "remote NATS target ($(safe_display_value "$NATS_RESOLVED_CONFIG_HOST")); skipping local Docker NATS container inspection"
    elif [ "$DOCKER_DAEMON_REACHABLE" != true ]; then
        emit_info "nats.deployed_server" "Docker daemon is not reachable; skipping deployed NATS container inspection"
    else
        deployed_nats_container="${NATS_CONTAINER_NAME:-nats}"
        if [ "$DAEMON_ENABLED" = true ]; then
            deployed_nats_container="${ZATCA_DAEMON_CONTAINER:-zatca-daemon}"
        fi
        nats_c_running="$(docker inspect --format '{{.State.Running}}' "$deployed_nats_container" 2>/dev/null || true)"
        if [ -z "$nats_c_running" ]; then
            if [ "$NATS_CONNECTION_OK" = true ]; then
                emit_info "nats.deployed_server" "no local Docker container named '${deployed_nats_container}' found (NATS listener on port ${NATS_RESOLVED_PORT} may be host-native or differently named)"
            else
                emit_info "nats.deployed_server" "deployed NATS container '${deployed_nats_container}' was not found on this host"
            fi
        elif [ "$nats_c_running" != "true" ]; then
            mark_failure "FAIL" "nats.deployed_server" \
                "deployed NATS container '${deployed_nats_container}' exists but is not running (State.Running=${nats_c_running})"
            if [ "$NATS_ONLY" = true ]; then
                if [ "$DAEMON_ENABLED" = true ]; then
                    add_next_step "Start or recreate deployed ZATCA/NATS container '${deployed_nats_container}': bash scripts/setup-zatca-daemon.sh --config ${CONFIG_FILE} --recreate"
                else
                    add_next_step "Start deployed NATS container '${deployed_nats_container}'"
                fi
            fi
        else
            nats_c_ports="$(docker inspect --format '{{json .NetworkSettings.Ports}}' "$deployed_nats_container" 2>/dev/null || true)"
            nats_c_netmode="$(docker inspect --format '{{.HostConfig.NetworkMode}}' "$deployed_nats_container" 2>/dev/null || true)"
            nats_c_env="$(docker inspect --format '{{json .Config.Env}}' "$deployed_nats_container" 2>/dev/null || true)"
            if [ -n "$nats_c_env" ]; then
                append_running_env_secrets "$nats_c_env"
            fi

            py_nats_srv_audit=""
            IFS= read -r -d '' py_nats_srv_audit <<'PY' || true
import json
import os
import sys

cname, expected_port_str, netmode, daemon_enabled_str = sys.argv[1:5]
daemon_enabled = daemon_enabled_str == "true"
raw_parts = sys.stdin.read().split("\0", 1)
ports_raw = raw_parts[0] if len(raw_parts) > 0 else ""
env_raw = raw_parts[1] if len(raw_parts) > 1 else ""

def emit(*cols):
    print("\t".join(str(c).replace("\t", " ").replace("\r", "").replace("\n", " ") for c in cols))

# 1. Port binding reachability check
if netmode.strip() == "host":
    emit("PORT", "PASS", f"deployed container '{cname}' uses network_mode=host (NATS port {expected_port_str} exposed on host network)")
else:
    ports = None
    try:
        ports = json.loads(ports_raw) if ports_raw.strip() else None
    except Exception:
        ports = None
    if not isinstance(ports, dict):
        emit("PORT", "INFO", f"could not inspect published ports for deployed container '{cname}'")
    else:
        bindings = ports.get("4222/tcp")
        if not isinstance(bindings, list) or not bindings:
            emit(
                "PORT",
                "FAIL",
                f"deployed container '{cname}' does not publish 4222/tcp to the host; Dokku backend containers cannot reach NATS via host.docker.internal:{expected_port_str}",
                "unpublished",
            )
        else:
            matching = []
            other = []
            for entry in bindings:
                if not isinstance(entry, dict):
                    continue
                hip = str(entry.get("HostIp", "")).strip()
                hport = str(entry.get("HostPort", "")).strip()
                disp = f"{hip or '0.0.0.0'}:{hport}" if hport else (hip or "unbound")
                if hport == expected_port_str:
                    matching.append((hip, disp))
                else:
                    other.append(disp)
            if not matching:
                binds_str = ", ".join(other) if other else "none"
                emit(
                    "PORT",
                    "FAIL",
                    f"deployed container '{cname}' publishes 4222/tcp on {binds_str}, not expected host port {expected_port_str}",
                    "port_mismatch",
                )
            else:
                loopback_ips = {"127.0.0.1", "::1", "localhost"}
                reachable = [disp for hip, disp in matching if hip.lower() not in loopback_ips]
                all_disp = ", ".join(disp for _, disp in matching)
                if not reachable:
                    emit(
                        "PORT",
                        "FAIL",
                        f"deployed container '{cname}' binds NATS port {expected_port_str} to loopback only ({all_disp}); host checks pass on 127.0.0.1, but Dokku backend containers cannot reach it via host.docker.internal:{expected_port_str}",
                        "loopback_only",
                    )
                else:
                    emit(
                        "PORT",
                        "PASS",
                        f"deployed container '{cname}' publishes 4222/tcp as {all_disp} (reachable by host and Dokku containers)",
                    )

# 2. Live container NATS credential parity check
env_items = None
try:
    env_items = json.loads(env_raw) if env_raw.strip() else None
except Exception:
    env_items = None

if not isinstance(env_items, list):
    emit("ENV", "INFO", f"could not inspect live environment of deployed container '{cname}'")
else:
    c_env = {}
    for item in env_items:
        if isinstance(item, str) and "=" in item:
            k, v = item.split("=", 1)
            c_env[k] = v
    has_nats_env = ("NATS_USER" in c_env) or ("NATS_PASSWORD" in c_env)
    if daemon_enabled or has_nats_env:
        exp_user = os.environ.get("NATS_USER", "")
        exp_pass = os.environ.get("NATS_PASSWORD", "")
        diffs = []
        if exp_user and c_env.get("NATS_USER", "") != exp_user:
            diffs.append("NATS_USER differs from selected config")
        if exp_pass and c_env.get("NATS_PASSWORD", "") != exp_pass:
            diffs.append("NATS_PASSWORD differs from selected config (value withheld)")
        if diffs:
            emit(
                "ENV",
                "FAIL",
                f"deployed container '{cname}' live NATS credentials differ from selected config ({'; '.join(diffs)})",
                "creds_drifted",
            )
        else:
            emit(
                "ENV",
                "PASS",
                f"deployed container '{cname}' live NATS_USER and NATS_PASSWORD match selected config",
            )
    else:
        emit(
            "ENV",
            "INFO",
            f"deployed container '{cname}' does not expose NATS_USER/NATS_PASSWORD in container env (standalone config/flags)",
        )
PY
            nats_srv_audit_out="$(
                printf '%s\0%s' "$nats_c_ports" "$nats_c_env" | \
                    python3 -c "$py_nats_srv_audit" "$deployed_nats_container" "$NATS_RESOLVED_PORT" "${nats_c_netmode:-}" "$DAEMON_ENABLED" 2>/dev/null || true
            )"
            deployed_server_ok=true
            deployed_server_creds_drifted=false
            while IFS=$'\t' read -r stag sstatus smsg sreason; do
                case "$stag" in
                    PORT)
                        case "$sstatus" in
                            PASS) emit_pass "nats.deployed_server.ports" "$smsg" ;;
                            INFO) emit_info "nats.deployed_server.ports" "$smsg" ;;
                            FAIL)
                                deployed_server_ok=false
                                mark_failure "FAIL" "nats.deployed_server.ports" "$smsg"
                                case "$sreason" in
                                    loopback_only)
                                        add_next_step "Bind NATS port ${NATS_RESOLVED_PORT} on a container-reachable interface (e.g. 0.0.0.0 or Docker bridge IP, restricted by host firewall) and recreate '${deployed_nats_container}'"
                                        ;;
                                    unpublished|port_mismatch)
                                        if [ "$NATS_ONLY" = true ] && [ "$DAEMON_ENABLED" = true ]; then
                                            add_next_step "Recreate '${deployed_nats_container}' so host port ${NATS_RESOLVED_PORT} publishes 4222/tcp: bash scripts/setup-zatca-daemon.sh --config ${CONFIG_FILE} --recreate"
                                        elif [ "$DAEMON_ENABLED" != true ]; then
                                            add_next_step "Publish container port 4222/tcp on host port ${NATS_RESOLVED_PORT} for '${deployed_nats_container}'"
                                        fi
                                        ;;
                                esac
                                ;;
                        esac
                        ;;
                    ENV)
                        case "$sstatus" in
                            PASS) emit_pass "nats.deployed_server.env" "$smsg" ;;
                            INFO) emit_info "nats.deployed_server.env" "$smsg" ;;
                            FAIL)
                                deployed_server_ok=false
                                [ "$sreason" = "creds_drifted" ] && deployed_server_creds_drifted=true
                                mark_failure "FAIL" "nats.deployed_server.env" "$smsg"
                                if [ "$NATS_ONLY" = true ] && [ "$DAEMON_ENABLED" = true ]; then
                                    add_next_step "Recreate '${deployed_nats_container}' so embedded NATS loads updated credentials from ${CONFIG_FILE}: bash scripts/setup-zatca-daemon.sh --config ${CONFIG_FILE} --recreate"
                                elif [ "$DAEMON_ENABLED" != true ]; then
                                    add_next_step "Restart/recreate '${deployed_nats_container}' or align NATS_USER/NATS_PASSWORD in ${CONFIG_FILE}"
                                fi
                                ;;
                        esac
                        ;;
                esac
            done <<< "$nats_srv_audit_out"

            if [ "$deployed_server_ok" = true ]; then
                DEPLOYED_NATS_VERIFIED=true
            fi

            # If Stage 5A failed auth_failed AND deployed container has drifted creds, prove live server uses container's stale creds
            if [ "$NATS_CONNECTION_OK" != true ] && [ "$NATS_LAST_ERR_CODE" = "auth_failed" ] &&
                [ "$deployed_server_creds_drifted" = true ] && [ -n "$nats_c_env" ]; then
                if [ -z "$DEPLOYED_ENV_JSON_FILE" ]; then
                    DEPLOYED_ENV_JSON_FILE="$(mktemp 2>/dev/null || true)"
                    [ -z "$DEPLOYED_ENV_JSON_FILE" ] || chmod 600 "$DEPLOYED_ENV_JSON_FILE" 2>/dev/null || true
                fi
                if [ -n "$DEPLOYED_ENV_JSON_FILE" ]; then
                    printf '%s' "$nats_c_env" > "$DEPLOYED_ENV_JSON_FILE"
                    stale_probe_out="$(
                        NATS_PROBE_ENV_JSON_FILE="$DEPLOYED_ENV_JSON_FILE" \
                        run_direct_nats_probe \
                            "deployed_server" \
                            "$NATS_RESOLVED_SCHEME" \
                            "$NATS_RESOLVED_TCP_HOST" \
                            "$NATS_RESOLVED_PORT" \
                            "$NATS_RESOLVED_CONFIG_HOST" \
                            "$NATS_PROBE_TIMEOUT" \
                            "0" \
                            "" \
                            "" 2>/dev/null || true
                    )"
                    if printf '%s\n' "$stale_probe_out" | grep -q '^CONN	OK	'; then
                        emit_warn "nats.deployed_server.stale_creds" \
                            "PROVED: live NATS server accepted the STALE NATS_USER/NATS_PASSWORD from running container '${deployed_nats_container}' while rejecting ${CONFIG_FILE} (values withheld) — recreate the container to apply updated credentials"
                    fi
                fi
            fi
        fi
    fi
fi

# -----------------------------------------------------------------------------
# Stage 5B: Live Daemon Monitor Health (/healthz), JetStream (/jsz) & Logs
# -----------------------------------------------------------------------------
health_output=""
health_exit_status=125
health_probe_started=false
if [ "$DB_ONLY" = true ]; then
    emit_info "daemon.health" "skipped live /healthz, /jsz, and container log checks (--db-only mode)"
elif [ "$NATS_ONLY" = true ]; then
    emit_info "daemon.health" "skipped live /healthz, /jsz, and container log checks (--nats-only mode)"
else
    MONITOR_HOST="${ZATCA_NATS_MONITOR_HOST:-127.0.0.1}"
    MONITOR_PORT="${ZATCA_NATS_MONITOR_PORT:-8222}"
    monitor_target_class="custom_host_redacted"
    case "${MONITOR_HOST,,}" in
        localhost|127.0.0.1|::1) monitor_target_class="loopback" ;;
    esac

    safe_monitor_port="unavailable"
    if is_valid_port "$MONITOR_PORT"; then
        safe_monitor_port="$MONITOR_PORT"
    fi
    monitor_context="class=${monitor_target_class} port=${safe_monitor_port}"
    emit_info "daemon.monitor.target" "${monitor_context} endpoints=/healthz,/jsz"
    emit_info "daemon.monitor.details" \
        "host=$(safe_display_value "$MONITOR_HOST") port=${safe_monitor_port} compose_bind=${COMPOSE_MONITOR_BIND_DISPLAY} running_bind=${RUNNING_MONITOR_BIND_DISPLAY}"

    if [ "$DAEMON_ENABLED" != true ]; then
        emit_info "daemon.health" "skipped live monitor probe because ZATCA_DAEMON_ENABLED is disabled"
    elif [ -z "${ZATCA_MONITOR_PASSWORD:-}" ]; then
        mark_failure "NOT VERIFIED" "daemon.health" "skipped live monitor probe because ZATCA_MONITOR_PASSWORD is missing"
    elif [ ! -f "$HEALTH_SCRIPT" ]; then
        mark_failure "NOT VERIFIED" "daemon.health" "daemon health checker is unavailable"
    elif HEALTH_DIAGNOSTIC_FILE="$(mktemp 2>/dev/null)"; then
        chmod 600 "$HEALTH_DIAGNOSTIC_FILE" 2>/dev/null || true
        health_probe_started=true
        if health_output="$(bash "$HEALTH_SCRIPT" --config "$CONFIG_FILE" --json 2>"$HEALTH_DIAGNOSTIC_FILE")"; then
            health_exit_status=0
        else
            health_exit_status=$?
        fi
    else
        mark_failure "NOT VERIFIED" "daemon.health" \
            "private diagnostic capture could not be created; health check was not started"
    fi
fi

HEALTH_FAILED=false
if [ "$health_probe_started" = true ]; then
    if [ -n "$health_output" ]; then
        if [ "$HAS_PYTHON" = true ] && health_result="$(
            printf '%s' "$health_output" |
                HEALTH_EXIT_STATUS="$health_exit_status" python3 -c '
import json
import os
import sys

try:
    health = json.load(sys.stdin)
except (TypeError, ValueError):
    raise SystemExit(2)
if not isinstance(health, dict):
    raise SystemExit(2)
status = health.get("status")
limits_ok = health.get("limits_ok")
if (
    not isinstance(status, str)
    or status not in {"healthy", "backlog_exceeded", "disabled"}
    or type(limits_ok) is not bool
):
    raise SystemExit(2)
stream = health.get("stream", "")
msgs = health.get("stream_messages", 0)
consumers = health.get("consumer_count", 0)
pending = health.get("pending", 0)
ack_pending = health.get("ack_pending", 0)
redelivered = health.get("redelivered", 0)
max_pending = health.get("max_pending", 0)
max_ack_pending = health.get("max_ack_pending", 0)
signal = health.get("reconciliation_signal", "none")
if status == "healthy":
    if stream != "ZATCA":
        raise SystemExit(2)
    for val in (msgs, consumers, pending, ack_pending, redelivered):
        if type(val) is not int or val < 0:
            raise SystemExit(2)
if not isinstance(signal, str) or signal not in {"none", "redeliveries_observed"}:
    signal = "none"
print("%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s" % (
    status,
    "true" if limits_ok else "false",
    os.environ["HEALTH_EXIT_STATUS"],
    msgs,
    consumers,
    pending,
    max_pending,
    ack_pending,
    max_ack_pending,
    redelivered,
    signal,
))
' 2>/dev/null
        )"; then
            IFS=$'\t' read -r health_status limits_ok health_exit_status \
                js_msgs js_consumers js_pending js_max_pending js_ack_pending js_max_ack_pending js_redelivered js_signal <<< "$health_result"
            case "$health_status:$limits_ok:$health_exit_status" in
                healthy:true:0)
                    emit_pass "daemon.health" "authenticated /healthz readiness and JetStream backlog are healthy"
                    emit_info "daemon.jetstream" \
                        "stream=ZATCA messages=${js_msgs} consumers=${js_consumers} pending=${js_pending}/${js_max_pending} ack_pending=${js_ack_pending}/${js_max_ack_pending} redelivered=${js_redelivered} reconciliation=${js_signal}"
                    if [ "$js_consumers" = "0" ]; then
                        emit_warn "daemon.jetstream.consumers" "ZATCA stream currently has 0 active consumers (normal only if no active ZATCA branches are enabled yet)"
                    fi
                    if [ "$js_redelivered" != "0" ]; then
                        emit_warn "daemon.jetstream.redeliveries" "${js_redelivered} redelivered message(s) observed in JetStream; inspect daemon logs for submission retries"
                    fi
                    ;;
                backlog_exceeded:false:*)
                    HEALTH_FAILED=true
                    mark_failure "FAIL" "daemon.health" \
                        "/jsz JetStream backlog exceeds configured thresholds (${monitor_context}; pending=${js_pending}/${js_max_pending} ack_pending=${js_ack_pending}/${js_max_ack_pending} redelivered=${js_redelivered})"
                    add_next_step "Inspect ZATCA daemon logs and worker throughput; JetStream backlog exceeded configured thresholds (pending=${js_pending}/${js_max_pending}, ack_pending=${js_ack_pending}/${js_max_ack_pending})"
                    ;;
                disabled:*)
                    HEALTH_FAILED=true
                    mark_failure "FAIL" "daemon.health" \
                        "health checker reports disabled; /healthz and /jsz were not verified (${monitor_context})"
                    ;;
                *)
                    HEALTH_FAILED=true
                    mark_failure "NOT VERIFIED" "daemon.health" "daemon health evidence is not healthy or exit status is inconsistent"
                    ;;
            esac
        else
            HEALTH_FAILED=true
            mark_failure "NOT VERIFIED" "daemon.health" \
                "health checker did not provide a valid /healthz and /jsz report (${monitor_context})"
        fi
    else
        HEALTH_FAILED=true
        health_http_status="$(
            grep -Eo 'returned error: [0-9]{3}' "$HEALTH_DIAGNOSTIC_FILE" |
                tail -n 1 | grep -Eo '[0-9]{3}$' || true
        )"
        health_curl_code="$(
            grep -Eo 'curl: \([0-9]+\)' "$HEALTH_DIAGNOSTIC_FILE" |
                tail -n 1 | tr -cd '0-9' || true
        )"
        case "$health_curl_code" in
            [0-9]|[0-9][0-9]|[0-9][0-9][0-9]) ;;
            *) health_curl_code="" ;;
        esac
        health_curl_category=""
        case "$health_curl_code" in
            6) health_curl_category="name resolution failure" ;;
            7) health_curl_category="connection failure" ;;
            28) health_curl_category="timeout" ;;
            56) health_curl_category="response receive failure" ;;
            "") ;;
            *) health_curl_category="transport failure" ;;
        esac
        if grep -Fq 'daemon readiness check failed' "$HEALTH_DIAGNOSTIC_FILE"; then
            if [ "$health_http_status" = 401 ] || [ "$health_http_status" = 403 ]; then
                health_failure_detail="/healthz rejected monitor authentication (HTTP ${health_http_status})"
                add_next_step "Verify ZATCA_MONITOR_PASSWORD in ${CONFIG_FILE} matches the running container's MONITOR_PASS (recreate daemon if changed)"
            elif [ -n "$health_http_status" ]; then
                health_failure_detail="/healthz returned HTTP ${health_http_status}; daemon readiness failed"
                add_next_step "Review daemon.readiness details and container logs below to resolve why /healthz returned HTTP ${health_http_status}"
            elif [ "$health_curl_code" = 56 ]; then
                health_failure_detail="/healthz response receive failure (curl error 56); no complete HTTP response was obtained"
            elif [ -n "$health_curl_code" ]; then
                health_failure_detail="/healthz request failed before an HTTP response (${health_curl_category}; curl error ${health_curl_code})"
                add_next_step "Check that ${CONTAINER} is running and publishing 127.0.0.1:${safe_monitor_port}:8222"
            else
                health_failure_detail="/healthz readiness request failed"
            fi
        elif grep -Fq 'daemon JetStream monitor check failed' "$HEALTH_DIAGNOSTIC_FILE"; then
            if [ "$health_http_status" = 401 ] || [ "$health_http_status" = 403 ]; then
                health_failure_detail="/jsz rejected monitor authentication (HTTP ${health_http_status})"
                add_next_step "Verify ZATCA_MONITOR_PASSWORD in ${CONFIG_FILE} matches the running container's MONITOR_PASS"
            elif [ -n "$health_http_status" ]; then
                health_failure_detail="/jsz returned HTTP ${health_http_status}"
            elif [ "$health_curl_code" = 56 ]; then
                health_failure_detail="/jsz response receive failure (curl error 56); no complete HTTP response was obtained"
            elif [ -n "$health_curl_code" ]; then
                health_failure_detail="/jsz request failed before an HTTP response (${health_curl_category}; curl error ${health_curl_code})"
            else
                health_failure_detail="/jsz monitor request failed"
            fi
        elif grep -Fq 'missing ZATCA stream' "$HEALTH_DIAGNOSTIC_FILE"; then
            health_failure_detail="JetStream monitor response does not contain the ZATCA stream"
            add_next_step "Inspect daemon startup logs to confirm embedded JetStream initialized the ZATCA stream"
        elif grep -Fq 'invalid JetStream health JSON' "$HEALTH_DIAGNOSTIC_FILE"; then
            health_failure_detail="/jsz returned invalid JSON"
        else
            health_failure_detail="health checker exited with status ${health_exit_status} without a valid health report"
        fi
        health_failure_detail="${health_failure_detail} (${monitor_context})"
        mark_failure "NOT VERIFIED" "daemon.health" "$health_failure_detail"

        if [ "$health_curl_code" = 56 ] && [ -z "$health_http_status" ]; then
            if [ "$COMPOSE_MONITOR_BIND_BAD" = true ] || [ "$RUNNING_MONITOR_BIND_BAD" = true ]; then
                emit_hint "daemon.health" \
                    "curl error 56 correlates directly with NATS_MONITOR_HOST being unset or loopback inside the container (Stage 3). Ensure dashboard/docker-compose.zatca.yml sets NATS_MONITOR_HOST: \"0.0.0.0\" and recreate ${CONTAINER} (host mapping remains 127.0.0.1-only)."
            else
                emit_hint "daemon.health" \
                    "curl error 56 indicates a response receive failure; no complete HTTP response was obtained. If it persists after database access and configured/running image alignment are verified, inspect the daemon container logs and state. This does not establish a connection reset or identify the cause."
            fi
        fi

        # Extract allow-listed, strictly redacted readiness fields when /healthz returned HTTP 503
        if [ "$health_http_status" = 503 ] && [ "$HAS_PYTHON" = true ] && [ -s "$HEALTH_DIAGNOSTIC_FILE" ]; then
            readiness_lines="$(
                python3 - "$HEALTH_DIAGNOSTIC_FILE" "$SECRETS_FILE" <<'PY' 2>/dev/null || true
import json
import os
import re
import sys

diag_path, secrets_path = sys.argv[1:3]
secrets = []
if secrets_path and os.path.isfile(secrets_path):
    try:
        with open(secrets_path, "r", encoding="utf-8", errors="replace") as fh:
            secrets = [line.rstrip("\n") for line in fh if len(line.rstrip("\n")) >= 4]
    except OSError:
        secrets = []
secrets.sort(key=len, reverse=True)

def redact(s):
    if not isinstance(s, str):
        return ""
    for sec in secrets:
        if sec in s:
            s = s.replace(sec, "[REDACTED]")
    s = re.sub(r"[\x00-\x1f\x7f]", " ", s)
    _sql_str = r"(?:'(?:\\.|''|[^'\\])*'|\"(?:\\.|\"\"|[^\"\\])*\")"
    s = re.sub(r"([a-zA-Z][a-zA-Z0-9+.-]*://)([^:@/\s]+):([^@/\s]+)@", r"\1[REDACTED]@", s)
    s = re.sub(r"([A-Za-z0-9._-]+):([^@\s]+)@tcp\(", r"\1:[REDACTED]@tcp(", s)
    s = re.sub(
        rf"(?i)\bIDENTIFIED\s+BY\s+(?:PASSWORD\s+)?{_sql_str}",
        "IDENTIFIED BY '[REDACTED]'",
        s,
    )
    s = re.sub(
        rf"(?i)\bIDENTIFIED\s+WITH\s+\S+\s+(?:AS|BY)\s+{_sql_str}",
        "IDENTIFIED WITH [REDACTED]",
        s,
    )
    s = re.sub(
        rf"(?i)\bIDENTIFIED\s+VIA\s+(?:{_sql_str}|[^\n;])+",
        lambda m: re.sub(
            rf"(?i)\bUSING\s+(?:PASSWORD\s+)?{_sql_str}",
            "USING '[REDACTED]'",
            m.group(0),
        ),
        s,
    )
    def _redact_kv(match):
        prefix_start = max(0, match.start() - 6)
        before = s[prefix_start:match.start()].lower()
        if (
            before == "using "
            and match.group(1).lower() == "password"
            and match.group(2) == ":"
            and re.fullmatch(r"(?i)(?:YES|NO)\)?", match.group(3))
        ):
            return match.group(0)
        return f"{match.group(1)}{match.group(2)}[REDACTED]"
    s = re.sub(
        r'(?i)\b([A-Za-z0-9_.-]*(?:password|passwd|pass|pwd|secret|token|encrypt_key|monitor_pass|api_key|authorization))\s*([:=])\s*("[^"]*"|\'[^\']*\'|[^\s,;}\]]+)',
        _redact_kv,
        s,
    )
    return s.strip()[:240]

try:
    raw = open(diag_path, "r", encoding="utf-8", errors="replace").read()
except OSError:
    raise SystemExit(0)

# Locate the JSON object embedded in health-zatca-daemon.sh failure output
start = raw.find("{")
end = raw.rfind("}")
if start < 0 or end <= start:
    raise SystemExit(0)
try:
    payload = json.loads(raw[start:end + 1])
except Exception:
    raise SystemExit(0)
if not isinstance(payload, dict):
    raise SystemExit(0)

summary = []
for field in ("status", "ready", "active_workers"):
    val = payload.get(field)
    if isinstance(val, (str, bool, int)):
        summary.append(f"{field}={redact(str(val)) if isinstance(val, str) else str(val).lower() if isinstance(val, bool) else val}")
for err_field in ("global_error", "error"):
    val = payload.get(err_field)
    if isinstance(val, str) and val.strip():
        summary.append(f"{err_field}={redact(val)}")
if summary:
    print("SUMMARY\t" + " ".join(summary))

tenants = payload.get("tenants")
if isinstance(tenants, list):
    for t in tenants[:20]:
        if not isinstance(t, dict):
            continue
        t_parts = []
        for field in ("tenant", "database", "status", "ready", "branch_discovery", "expected_branches", "active_workers", "error"):
            val = t.get(field)
            if val is None or val == "":
                continue
            if isinstance(val, bool):
                t_parts.append(f"{field}={'true' if val else 'false'}")
            elif isinstance(val, int):
                t_parts.append(f"{field}={val}")
            elif isinstance(val, str):
                t_parts.append(f"{field}={redact(val)}")
        if t_parts:
            print("TENANT\t" + " ".join(t_parts))
PY
            )"
            while IFS=$'\t' read -r rtag rmsg; do
                case "$rtag" in
                    SUMMARY) emit_info "daemon.readiness" "$rmsg" ;;
                    TENANT) emit_info "daemon.readiness.tenant" "$rmsg" ;;
                esac
            done <<< "$readiness_lines"
        fi
    fi
fi

# Bounded, secret-redacted daemon container logs on health failure (or --verbose when unhealthy)
if [ "$HEALTH_FAILED" = true ] && [ "$CONTAINER_EXISTS" = true ] && [ "$HAS_DOCKER" = true ]; then
    log_tail=15
    [ "$VERBOSE" = true ] && log_tail=40
    LOGS_CAPTURE_FILE="$(mktemp 2>/dev/null || true)"
    if [ -n "$LOGS_CAPTURE_FILE" ]; then
        chmod 600 "$LOGS_CAPTURE_FILE" 2>/dev/null || true
        if docker logs --tail "$log_tail" "$CONTAINER" >"$LOGS_CAPTURE_FILE" 2>&1 && [ -s "$LOGS_CAPTURE_FILE" ]; then
            emit_info "daemon.logs.header" "last ${log_tail} redacted log line(s) from ${CONTAINER}:"
            while IFS= read -r log_line; do
                [ -n "$log_line" ] && emit_info "daemon.logs" "$log_line"
            done < <(redact_stdin < "$LOGS_CAPTURE_FILE")
        fi
    fi
fi

# =============================================================================
# Stage 6: Tenant Backend Wiring & Deployed Containers (Dokku, when running)
# =============================================================================
emit_stage "Stage 6/6: Tenant Backend Wiring & Deployed Containers (Dokku)"

DOKKU_CONTAINER="${DOKKU_CONTAINER:-dokku}"
if [ "$DB_ONLY" = true ]; then
    emit_info "tenants.dokku" "skipped Dokku tenant wiring checks (--db-only mode)"
elif [ "$HAS_DOCKER" != true ]; then
    if [ "${#ARG_TENANTS[@]}" -gt 0 ]; then
        mark_failure "FAIL" "tenants.dokku" "Docker is unavailable; cannot verify requested --tenant app(s)"
    else
        emit_info "tenants.dokku" "Docker is unavailable; skipping tenant backend wiring and deployed container checks"
    fi
elif [ "$DOCKER_DAEMON_REACHABLE" != true ]; then
    if [ "${#ARG_TENANTS[@]}" -gt 0 ]; then
        mark_failure "FAIL" "tenants.dokku" "Docker daemon is not reachable; cannot verify requested --tenant app(s)"
    else
        emit_info "tenants.dokku" "Docker daemon is not reachable; skipping tenant backend wiring and deployed container checks"
    fi
elif [ -z "$RUNNING_CONTAINER_NAMES" ] || ! printf '%s\n' "$RUNNING_CONTAINER_NAMES" | grep -qxF "$DOKKU_CONTAINER"; then
    if [ "${#ARG_TENANTS[@]}" -gt 0 ]; then
        mark_failure "FAIL" "tenants.dokku" "Dokku container '${DOKKU_CONTAINER}' is not running; cannot verify requested --tenant app(s)"
    else
        emit_info "tenants.dokku" "Dokku container '${DOKKU_CONTAINER}' is not running; skipping tenant backend wiring and deployed container checks"
    fi
else
    backend_apps="$(
        docker exec "$DOKKU_CONTAINER" dokku apps:list 2>/dev/null |
            awk '/-backend$/ {print $1}' || true
    )"
    if [ "${#ARG_TENANTS[@]}" -gt 0 ]; then
        filtered_backend_apps=""
        for req_t in "${ARG_TENANTS[@]}"; do
            req_app="${req_t%-backend}-backend"
            if printf '%s\n' "$backend_apps" | grep -qxF "$req_app"; then
                if ! printf '%s\n' "$filtered_backend_apps" | grep -qxF "$req_app"; then
                    filtered_backend_apps="${filtered_backend_apps}${filtered_backend_apps:+$'\n'}${req_app}"
                fi
            else
                mark_failure "FAIL" "tenants.wiring.${req_app}" "requested Dokku backend app '${req_app}' was not found"
            fi
        done
        backend_apps="$filtered_backend_apps"
    fi
    if [ -z "$backend_apps" ]; then
        [ "${#ARG_TENANTS[@]}" -gt 0 ] || emit_info "tenants.dokku" "Dokku is running, but no *-backend tenant apps were found"
    else
        stage6_default_nats_port="${ZATCA_NATS_PORT:-4222}"
        if [ "$DAEMON_ENABLED" != true ]; then
            stage6_default_nats_port="${NATS_PORT:-${ZATCA_NATS_PORT:-4222}}"
        fi
        expected_nats_url="${NATS_URL:-nats://host.docker.internal:${stage6_default_nats_port}}"
        expected_app_mysql_host="${MYSQL_HOST:-host.docker.internal}"
        case "${expected_app_mysql_host,,}" in
            ""|localhost|127.0.0.1|::1|"[::1]") expected_app_mysql_host="host.docker.internal" ;;
        esac
        expected_mysql_port="${MYSQL_PORT:-3306}"
        is_valid_port "$expected_mysql_port" || expected_mysql_port="3306"
        HAS_NSENTER=false
        command -v nsenter >/dev/null 2>&1 && HAS_NSENTER=true

        py_stage6_audit=""
        py_stage6_deployed_audit=""
        if [ "$HAS_PYTHON" = true ]; then
            IFS= read -r -d '' py_stage6_audit <<'PY' || true
import os
import re
import sys

app_name, exp_db_host, exp_db_port, secrets_path, nats_only_str = sys.argv[1:6]
nats_only = nats_only_str == "true"
stdin_parts = sys.stdin.read().split("\0", 2)
exp_url = stdin_parts[0] if len(stdin_parts) > 0 else ""
cfg_text = stdin_parts[1] if len(stdin_parts) > 1 else ""
opts_text = stdin_parts[2] if len(stdin_parts) > 2 else ""
secrets = []
if secrets_path and os.path.isfile(secrets_path):
    try:
        with open(secrets_path, "r", encoding="utf-8", errors="replace") as fh:
            secrets = [line.rstrip("\n") for line in fh if len(line.rstrip("\n")) >= 4]
    except OSError:
        secrets = []

def safe_disp(v):
    if not v:
        return "(empty)"
    if "@" in v or any(ord(c) < 32 or ord(c) == 127 for c in v):
        return "[REDACTED]"
    for s in secrets:
        if s in v:
            return "[REDACTED]"
    return v[:128]

cfg = {}
for line in cfg_text.splitlines():
    m = re.match(r"^\s*([A-Za-z_][A-Za-z0-9_]*):\s*(.*)$", line)
    if m:
        cfg[m.group(1)] = m.group(2).strip()

issues = []
if "host.docker.internal:host-gateway" not in opts_text:
    issues.append("missing host.docker.internal:host-gateway docker option")

app_url = cfg.get("NATS_URL", "")
if not app_url:
    issues.append("NATS_URL is unset")
elif app_url != exp_url:
    issues.append(f"NATS_URL={safe_disp(app_url)} differs from expected {safe_disp(exp_url)}")

exp_user = os.environ.get("NATS_USER", "")
exp_pass = os.environ.get("NATS_PASSWORD", "")
if exp_user:
    if cfg.get("NATS_USER", "") != exp_user:
        issues.append("NATS_USER does not match selected config")
if exp_pass:
    if cfg.get("NATS_PASSWORD", "") != exp_pass:
        issues.append("NATS_PASSWORD does not match selected config (value withheld)")

if not nats_only:
    exp_host_port = f"{exp_db_host}:{exp_db_port}"
    app_host = cfg.get("HOST", "")
    if app_host and exp_db_host and app_host not in (exp_host_port, exp_db_host):
        issues.append(f"HOST={safe_disp(app_host)} differs from expected {safe_disp(exp_host_port)}")

    app_db_host = cfg.get("DB_HOST", "")
    if app_db_host and exp_db_host and app_db_host != exp_db_host:
        issues.append(f"DB_HOST={safe_disp(app_db_host)} differs from expected {safe_disp(exp_db_host)}")

    app_db_port = cfg.get("DB_PORT", "")
    if app_db_port and exp_db_port and app_db_port != exp_db_port:
        issues.append(f"DB_PORT={safe_disp(app_db_port)} differs from expected {safe_disp(exp_db_port)}")

app_db_name = cfg.get("DBNAME", "").strip()
if not re.fullmatch(r"[A-Za-z0-9_]{1,64}", app_db_name):
    app_db_name = ""

if issues:
    print("WARN\t" + "; ".join(issues) + "\t" + app_db_name)
else:
    if nats_only:
        print("PASS\thost-gateway, NATS_URL, NATS_USER, and NATS_PASSWORD align with selected config\t" + app_db_name)
    else:
        print("PASS\thost-gateway, NATS_URL, NATS_USER, NATS_PASSWORD, and DB host/port align with selected config\t" + app_db_name)
PY

            IFS= read -r -d '' py_stage6_deployed_audit <<'PY' || true
import json
import os
import re
import sys

app_name, cname, fallback_db, effective_prefix, secrets_path, fallback_gw = sys.argv[1:7]
stdin_parts = sys.stdin.read().split("\0", 3)
exp_url = stdin_parts[0] if len(stdin_parts) > 0 else ""
env_raw = stdin_parts[1] if len(stdin_parts) > 1 else ""
extra_hosts_raw = stdin_parts[2] if len(stdin_parts) > 2 else ""
etc_hosts_text = stdin_parts[3] if len(stdin_parts) > 3 else ""

secrets = []
if secrets_path and os.path.isfile(secrets_path):
    try:
        with open(secrets_path, "r", encoding="utf-8", errors="replace") as fh:
            secrets = [line.rstrip("\n") for line in fh if len(line.rstrip("\n")) >= 4]
    except OSError:
        secrets = []

def safe_disp(v):
    if not v:
        return "(empty)"
    if "@" in v or any(ord(c) < 32 or ord(c) == 127 for c in v):
        return "[REDACTED]"
    for s in secrets:
        if s in v:
            return "[REDACTED]"
    return v[:128]

def clean_sep(v):
    return str(v).replace("\x1f", " ").replace("\t", " ").replace("\r", "").replace("\n", " ")

c_env = {}
try:
    items = json.loads(env_raw) if env_raw.strip() else []
    if isinstance(items, list):
        for item in items:
            if isinstance(item, str) and "=" in item:
                k, v = item.split("=", 1)
                c_env[k] = v
except Exception:
    pass

live_db_name = c_env.get("DBNAME", "").strip()
if not re.fullmatch(r"[A-Za-z0-9_]{1,64}", live_db_name):
    live_db_name = fallback_db

if effective_prefix and live_db_name and not live_db_name.startswith(effective_prefix):
    print(f"OUT_OF_SCOPE\x1f{clean_sep(live_db_name)}")
    raise SystemExit(0)

extra_hosts = []
try:
    eh = json.loads(extra_hosts_raw) if extra_hosts_raw.strip() else []
    if isinstance(eh, list):
        extra_hosts = [str(x) for x in eh if isinstance(x, str)]
except Exception:
    pass

etc_hosts_readable = bool(etc_hosts_text.strip())
etc_hosts_map = {}
if etc_hosts_readable:
    for line in etc_hosts_text.splitlines():
        body = line.split("#", 1)[0].strip()
        if not body:
            continue
        toks = body.split()
        if len(toks) >= 2:
            ip = toks[0]
            for name in toks[1:]:
                etc_hosts_map.setdefault(name.lower(), ip)

live_url = c_env.get("NATS_URL", "").strip()
live_scheme = ""
live_host = ""
live_port = ""
url_valid = False

if live_url:
    if live_url.startswith("nats://") or live_url.startswith("tls://"):
        live_scheme = live_url.split("://", 1)[0]
        hostport = live_url.split("://", 1)[1].split("/", 1)[0]
        if "@" not in hostport and "," not in hostport and not re.search(r"\s", hostport):
            if hostport.startswith("[") and "]" in hostport:
                live_host = hostport[1:hostport.index("]")]
                rest = hostport[hostport.index("]") + 1:]
                live_port = rest[1:] if rest.startswith(":") else "4222"
            elif ":" in hostport:
                live_host, live_port = hostport.rsplit(":", 1)
            else:
                live_host, live_port = hostport, "4222"
            if live_host and re.fullmatch(r"[0-9]{1,5}", live_port) and 1 <= int(live_port) <= 65535:
                url_valid = True

issues = []
if not live_url:
    issues.append("live container NATS_URL is unset")
elif not url_valid:
    issues.append(f"live container NATS_URL is invalid ({safe_disp(live_url)})")
elif exp_url and live_url != exp_url:
    issues.append(f"live container NATS_URL={safe_disp(live_url)} differs from expected {safe_disp(exp_url)}")

exp_user = os.environ.get("NATS_USER", "")
exp_pass = os.environ.get("NATS_PASSWORD", "")
if exp_user and c_env.get("NATS_USER", "") != exp_user:
    issues.append("live container NATS_USER differs from selected config")
if exp_pass and c_env.get("NATS_PASSWORD", "") != exp_pass:
    issues.append("live container NATS_PASSWORD differs from selected config (value withheld)")

host_mapping_missing = "0"
resolved_ip = ""
host_mapping_desc = "direct"

if url_valid and live_host.lower() == "host.docker.internal":
    if etc_hosts_readable:
        if "host.docker.internal" in etc_hosts_map:
            resolved_ip = etc_hosts_map["host.docker.internal"]
            host_mapping_desc = f"host.docker.internal->{resolved_ip}"
        else:
            host_mapping_missing = "1"
            issues.append("running container /etc/hosts is missing host.docker.internal mapping")
    else:
        eh_match = [e for e in extra_hosts if e.lower().startswith("host.docker.internal:")]
        if eh_match:
            val = eh_match[0].split(":", 1)[1].strip()
            if val and val != "host-gateway":
                resolved_ip = val
                host_mapping_desc = f"ExtraHosts->{resolved_ip}"
            elif fallback_gw:
                resolved_ip = fallback_gw
                host_mapping_desc = f"host-gateway->{resolved_ip}"
            else:
                host_mapping_desc = "ExtraHosts=host-gateway"
        else:
            host_mapping_missing = "1"
            issues.append("running container HostConfig.ExtraHosts is missing host.docker.internal")
elif url_valid and live_host.lower() in etc_hosts_map:
    resolved_ip = etc_hosts_map[live_host.lower()]
    host_mapping_desc = f"{live_host}->{resolved_ip}"

status = "FAIL" if issues else "PASS"
msg = "; ".join(issues) if issues else (
    f"live NATS_URL, NATS_USER, NATS_PASSWORD, and host mapping ({host_mapping_desc}) align with selected config"
)
print("\x1f".join(clean_sep(x) for x in (
    "AUDIT",
    status,
    msg,
    live_db_name,
    "1" if url_valid else "0",
    live_scheme,
    live_host,
    live_port,
    resolved_ip,
    host_mapping_missing,
)))
PY
        fi
        while IFS= read -r app_name; do
            [ -n "$app_name" ] || continue
            app_cfg="$(docker exec "$DOKKU_CONTAINER" dokku config "$app_name" 2>/dev/null || true)"
            app_opts="$(docker exec "$DOKKU_CONTAINER" dokku docker-options:report "$app_name" 2>/dev/null || true)"
            if [ "$HAS_PYTHON" = true ]; then
                tenant_audit="$(
                    printf '%s\0%s\0%s' "$expected_nats_url" "$app_cfg" "$app_opts" | \
                        python3 -c "$py_stage6_audit" "$app_name" "$expected_app_mysql_host" "$expected_mysql_port" "$SECRETS_FILE" "$NATS_ONLY" 2>/dev/null || true
                )"
                app_db_name=""
                if [ -n "$tenant_audit" ]; then
                    IFS=$'\t' read -r tstatus tmsg app_db_name <<< "$tenant_audit"
                    if [ "$tstatus" = "PASS" ]; then
                        emit_pass "tenants.wiring.${app_name}" "$tmsg"
                    else
                        emit_warn "tenants.wiring.${app_name}" "$tmsg"
                        tenant_short="${app_name%-backend}"
                        if [[ "$tmsg" == *NATS_* || "$tmsg" == *host-gateway* ]]; then
                            add_next_step "Sync backend NATS/host-gateway wiring and restart affected running containers: bash scripts/deployctl.sh --config ${CONFIG_FILE} nats sync"
                        fi
                        if [[ "$tmsg" == *HOST=* || "$tmsg" == *DB_HOST=* || "$tmsg" == *DB_PORT=* ]]; then
                            add_next_step "Sync tenant '${tenant_short}' DB wiring: bash scripts/deployctl.sh --config ${CONFIG_FILE} tenant update ${tenant_short} --restart"
                        fi
                    fi
                fi

                # Discover actual running deployed container for this Dokku app
                app_cid="$(docker ps -q --filter "label=com.dokku.app-name=${app_name}" --filter "label=com.dokku.process-type=web" 2>/dev/null | head -n 1 || true)"
                if [ -z "$app_cid" ]; then
                    app_cid="$(docker ps -q --filter "label=com.dokku.app-name=${app_name}" 2>/dev/null | head -n 1 || true)"
                fi
                if [ -z "$app_cid" ]; then
                    app_cid="$(docker ps --filter "name=^${app_name}\\.web\\." --format '{{.ID}}' 2>/dev/null | head -n 1 || true)"
                fi

                if [ -z "$app_cid" ]; then
                    if [ -n "$EFFECTIVE_TENANT_DB_PREFIX" ] && [ -n "${app_db_name:-}" ] && [[ "$app_db_name" != "${EFFECTIVE_TENANT_DB_PREFIX}"* ]]; then
                        emit_info "tenants.onboard.${app_name}" "skipped onboarding responder probe for DBNAME=${app_db_name} (outside active TENANT_DB_PREFIX=${EFFECTIVE_TENANT_DB_PREFIX})"
                    else
                        emit_warn "tenants.deployed.${app_name}" "no running container found for Dokku app '${app_name}'; cannot verify live deployed container env or container-to-NATS path"
                        if [ -n "${app_db_name:-}" ] && [ "$NATS_CONNECTION_OK" = true ]; then
                            already_probed=false
                            if [ "${#ARG_TENANT_DBS[@]}" -gt 0 ]; then
                                for explicit_db in "${ARG_TENANT_DBS[@]}"; do
                                    if [ "$explicit_db" = "$app_db_name" ]; then
                                        already_probed=true
                                        break
                                    fi
                                done
                            fi
                            if [ "$already_probed" = true ]; then
                                emit_info "tenants.onboard.${app_name}" "DBNAME=${app_db_name} onboarding responder already checked in Stage 5 (--tenant-db)"
                            else
                                tenant_ob_out="$(
                                    run_direct_nats_probe \
                                        "onboard" \
                                        "$NATS_RESOLVED_SCHEME" \
                                        "$NATS_RESOLVED_TCP_HOST" \
                                        "$NATS_RESOLVED_PORT" \
                                        "$NATS_RESOLVED_CONFIG_HOST" \
                                        "$NATS_PROBE_TIMEOUT" \
                                        "0" \
                                        "" \
                                        "$app_db_name" 2>/dev/null || true
                                )"
                                while IFS=$'\t' read -r ob_tag ob_db ob_st ob_code ob_detail; do
                                    if [ "$ob_tag" = "CONN" ] && [ "$ob_db" = "FAIL" ]; then
                                        emit_warn "tenants.onboard.${app_name}" \
                                            "onboarding responder probe for DBNAME=${app_db_name} could not reconnect to NATS (${ob_st}: ${ob_code})"
                                        continue
                                    fi
                                    [ "$ob_tag" = "ONBOARD" ] || continue
                                    case "$ob_st" in
                                        OK)
                                            emit_pass "tenants.onboard.${app_name}" \
                                                "live ZATCA onboarding responder active for DBNAME=${ob_db} on control.zatca.onboard.${ob_db}.*"
                                            ;;
                                        NO_RESPONDER)
                                            emit_warn "tenants.onboard.${app_name}" \
                                                "no active ZATCA onboarding responder for DBNAME=${ob_db} (NATS 503 No Responders; backend ZATCA onboarding returns 503 until tenant is enabled in zatca_master)"
                                            add_next_step "If tenant '${app_name%-backend}' (DBNAME=${ob_db}) uses ZATCA, verify it is registered/enabled in zatca_master and picked up by zatca-daemon"
                                            ;;
                                        UNEXPECTED_ACCEPT)
                                            mark_failure "FAIL" "tenants.onboard.${app_name}" \
                                                "SAFETY FAIL: empty onboarding probe for DBNAME=${ob_db} was unexpectedly accepted (${ob_detail})"
                                            ;;
                                        *)
                                            emit_warn "tenants.onboard.${app_name}" \
                                                "onboarding responder probe for DBNAME=${ob_db} did not complete (${ob_code}: ${ob_detail})"
                                            ;;
                                    esac
                                done <<< "$tenant_ob_out"
                            fi
                        fi
                    fi
                    continue
                fi

                # Inspect actual running deployed container
                app_cname="$(docker inspect --format '{{.Name}}' "$app_cid" 2>/dev/null | sed 's|^/||' || true)"
                [ -n "$app_cname" ] || app_cname="$app_cid"
                app_pid="$(docker inspect --format '{{.State.Pid}}' "$app_cid" 2>/dev/null || true)"
                app_extra_hosts="$(docker inspect --format '{{json .HostConfig.ExtraHosts}}' "$app_cid" 2>/dev/null || true)"
                app_env_json="$(docker inspect --format '{{json .Config.Env}}' "$app_cid" 2>/dev/null || true)"
                app_gateway_ip="$(docker inspect --format '{{range .NetworkSettings.Networks}}{{.Gateway}}{{"\n"}}{{end}}' "$app_cid" 2>/dev/null | awk 'NF {print $1; exit}' || true)"
                app_etc_hosts="$(docker exec "$app_cid" cat /etc/hosts 2>/dev/null || true)"

                if [ -z "$app_env_json" ]; then
                    mark_failure "NOT VERIFIED" "tenants.deployed.env.${app_name}" \
                        "could not inspect live environment of deployed container '${app_cname}'"
                    continue
                fi
                append_running_env_secrets "$app_env_json"
                if [ -z "$DEPLOYED_ENV_JSON_FILE" ]; then
                    DEPLOYED_ENV_JSON_FILE="$(mktemp 2>/dev/null || true)"
                    [ -z "$DEPLOYED_ENV_JSON_FILE" ] || chmod 600 "$DEPLOYED_ENV_JSON_FILE" 2>/dev/null || true
                fi
                if [ -z "$DEPLOYED_ENV_JSON_FILE" ]; then
                    mark_failure "NOT VERIFIED" "tenants.deployed.nats.${app_name}" \
                        "could not allocate secure temp file for deployed container '${app_cname}' credentials"
                    continue
                fi
                printf '%s' "$app_env_json" > "$DEPLOYED_ENV_JSON_FILE"

                deployed_audit="$(
                    printf '%s\0%s\0%s\0%s' "$expected_nats_url" "${app_env_json:-}" "${app_extra_hosts:-}" "${app_etc_hosts:-}" | \
                        python3 -c "$py_stage6_deployed_audit" "$app_name" "$app_cname" "${app_db_name:-}" "$EFFECTIVE_TENANT_DB_PREFIX" "$SECRETS_FILE" "${app_gateway_ip:-}" 2>/dev/null || true
                )"
                if [ -z "$deployed_audit" ]; then
                    mark_failure "NOT VERIFIED" "tenants.deployed.env.${app_name}" \
                        "could not audit live environment of deployed container '${app_cname}'"
                    continue
                fi

                IFS=$'\x1f' read -r da_kind da_f1 da_f2 da_f3 da_f4 da_f5 da_f6 da_f7 da_f8 da_f9 <<< "$deployed_audit"
                if [ "$da_kind" = "OUT_OF_SCOPE" ]; then
                    emit_info "tenants.deployed.${app_name}" \
                        "skipped deployed container '${app_cname}' (DBNAME=${da_f1} is outside active TENANT_DB_PREFIX=${EFFECTIVE_TENANT_DB_PREFIX})"
                    continue
                fi

                live_env_status="$da_f1"
                live_env_msg="$da_f2"
                live_db_name="$da_f3"
                live_url_valid="$da_f4"
                live_scheme="$da_f5"
                live_host="$da_f6"
                live_port="$da_f7"
                live_resolved_ip="$da_f8"
                live_host_missing="$da_f9"

                if [ "$live_env_status" = "PASS" ]; then
                    emit_pass "tenants.deployed.env.${app_name}" "deployed container '${app_cname}': ${live_env_msg}"
                else
                    mark_failure "FAIL" "tenants.deployed.env.${app_name}" "deployed container '${app_cname}': ${live_env_msg}"
                    add_next_step "Sync backend NATS/host-gateway wiring and restart affected running containers: bash scripts/deployctl.sh --config ${CONFIG_FILE} nats sync"
                fi

                # Live NATS connection + JetStream + onboarding probe using deployed container's own live env & network path
                if [ "$live_url_valid" != "1" ]; then
                    mark_failure "FAIL" "tenants.deployed.nats.${app_name}" \
                        "deployed container '${app_cname}' has missing or invalid live NATS_URL; cannot probe NATS connection"
                    continue
                fi
                if [ "$live_host_missing" = "1" ]; then
                    mark_failure "FAIL" "tenants.deployed.nats.${app_name}" \
                        "deployed container '${app_cname}' cannot resolve NATS host '$(safe_display_value "$live_host")' (missing host.docker.internal mapping)"
                    emit_hint "tenants.deployed.nats.${app_name}" \
                        "Ensure --add-host=host.docker.internal:host-gateway is applied to Dokku app '${app_name}' and restart/redeploy it so the running container's /etc/hosts includes host.docker.internal."
                    add_next_step "Sync backend NATS/host-gateway wiring and restart affected running containers: bash scripts/deployctl.sh --config ${CONFIG_FILE} nats sync"
                    continue
                fi

                deployed_probe_out=""
                deployed_transport=""
                can_use_netns=false
                if [ "$HAS_NSENTER" = true ] && [[ "$app_pid" =~ ^[0-9]+$ ]] && [ "$app_pid" -gt 1 ]; then
                    if [ "${live_host,,}" != "host.docker.internal" ] || [ -n "$live_resolved_ip" ]; then
                        if nsenter -t "$app_pid" -n -- true >/dev/null 2>&1; then
                            can_use_netns=true
                        fi
                    fi
                fi
                if [ "$can_use_netns" = true ]; then
                    netns_dial_host="$live_host"
                    [ -n "$live_resolved_ip" ] && netns_dial_host="$live_resolved_ip"
                    deployed_transport="container_netns"
                    deployed_probe_out="$(
                        NATS_PROBE_TRANSPORT="netns" \
                        NATS_PROBE_NETNS_PID="$app_pid" \
                        NATS_PROBE_ENV_JSON_FILE="$DEPLOYED_ENV_JSON_FILE" \
                        run_direct_nats_probe \
                            "deployed_app" \
                            "$live_scheme" \
                            "$netns_dial_host" \
                            "$live_port" \
                            "$live_host" \
                            "$NATS_PROBE_TIMEOUT" \
                            "1" \
                            "" \
                            "$live_db_name" 2>/dev/null || true
                    )"
                fi

                if [ -z "$deployed_transport" ] && [ "$live_scheme" = "nats" ]; then
                    exec_nc_out="$(
                        NATS_PROBE_TRANSPORT="exec_nc" \
                        NATS_PROBE_EXEC_CID="$app_cid" \
                        NATS_PROBE_ENV_JSON_FILE="$DEPLOYED_ENV_JSON_FILE" \
                        run_direct_nats_probe \
                            "deployed_app" \
                            "$live_scheme" \
                            "$live_host" \
                            "$live_port" \
                            "$live_host" \
                            "$NATS_PROBE_TIMEOUT" \
                            "1" \
                            "" \
                            "$live_db_name" 2>/dev/null || true
                    )"
                    if [ -n "$exec_nc_out" ] && ! printf '%s\n' "$exec_nc_out" | grep -q '^CONN	FAIL	exec_nc_unavailable	'; then
                        deployed_transport="container_exec_nc"
                        deployed_probe_out="$exec_nc_out"
                    fi
                fi

                if [ -z "$deployed_transport" ]; then
                    deployed_transport="host_with_deployed_env"
                    emit_warn "tenants.deployed.netpath.${app_name}" \
                        "could not probe from inside container '${app_cname}' network namespace (nsenter unavailable/unprivileged and container lacks nc); verifying deployed container's live NATS credentials from host instead — container-to-host bridge/firewall path was not directly exercised"
                    host_dial_host="$live_host"
                    case "${live_host,,}" in
                        host.docker.internal|localhost|127.0.0.1|::1) host_dial_host="127.0.0.1" ;;
                    esac
                    deployed_probe_out="$(
                        NATS_PROBE_TRANSPORT="direct" \
                        NATS_PROBE_ENV_JSON_FILE="$DEPLOYED_ENV_JSON_FILE" \
                        run_direct_nats_probe \
                            "deployed_app" \
                            "$live_scheme" \
                            "$host_dial_host" \
                            "$live_port" \
                            "$live_host" \
                            "$NATS_PROBE_TIMEOUT" \
                            "1" \
                            "" \
                            "$live_db_name" 2>/dev/null || true
                    )"
                fi

                if [ -z "$deployed_probe_out" ]; then
                    mark_failure "NOT VERIFIED" "tenants.deployed.nats.${app_name}" \
                        "deployed container '${app_cname}' NATS probe via ${deployed_transport} produced no output"
                    continue
                fi

                while IFS=$'\t' read -r dtag df1 df2 df3 df4 df5 df6; do
                    case "$dtag" in
                        CONN)
                            if [ "$df1" = "OK" ]; then
                                DEPLOYED_APP_NATS_VERIFIED_COUNT=$((DEPLOYED_APP_NATS_VERIFIED_COUNT + 1))
                                emit_pass "tenants.deployed.nats.${app_name}" \
                                    "deployed container '${app_cname}' live NATS connection, auth, and PING/PONG succeeded via ${deployed_transport} (server=${df2} rtt=${df3}ms tls=${df4} jetstream=${df5})"
                            else
                                mark_failure "FAIL" "tenants.deployed.nats.${app_name}" \
                                    "deployed container '${app_cname}' live NATS connection failed via ${deployed_transport} (${df2}: ${df3})"
                                case "$df2" in
                                    connection_refused|tcp_timeout|timeout|tcp_error)
                                        if [ "$NATS_CONNECTION_OK" = true ] && [ "$deployed_transport" != "host_with_deployed_env" ]; then
                                            emit_hint "tenants.deployed.nats.${app_name}" \
                                                "Host-to-NATS succeeded in Stage 5 while deployed container '${app_cname}' failed (${df2}). Check NATS listen bind (not 127.0.0.1-only) and host firewall (ufw/iptables) blocking Docker bridge traffic to port ${live_port}."
                                            add_next_step "Allow Docker bridge traffic to NATS port ${live_port} in host firewall (ufw/iptables) and confirm NATS binds a container-reachable interface (not 127.0.0.1 only)"
                                        fi
                                        ;;
                                    auth_failed)
                                        emit_hint "tenants.deployed.nats.${app_name}" \
                                            "NATS server rejected the live NATS_USER/NATS_PASSWORD inside running container '${app_cname}'. Sync and restart '${app_name}' with updated Dokku NATS credentials."
                                        add_next_step "Sync backend NATS/host-gateway wiring and restart affected running containers: bash scripts/deployctl.sh --config ${CONFIG_FILE} nats sync"
                                        ;;
                                    dns_failed)
                                        emit_hint "tenants.deployed.nats.${app_name}" \
                                            "Deployed container '${app_cname}' could not resolve '$(safe_display_value "$live_host")'. Confirm --add-host=host.docker.internal:host-gateway is applied and the container is restarted."
                                        add_next_step "Sync backend NATS/host-gateway wiring and restart affected running containers: bash scripts/deployctl.sh --config ${CONFIG_FILE} nats sync"
                                        ;;
                                esac
                            fi
                            ;;
                        JS)
                            if [ "$df1" = "OK" ]; then
                                emit_pass "tenants.deployed.jetstream.${app_name}" \
                                    "deployed container '${app_cname}' queried JetStream stream=ZATCA via ${deployed_transport} (messages=${df2} consumers=${df3})"
                            elif [ "$df2" = "stream_missing" ] && [ "$NATS_ONLY" = true ] && [ "$DAEMON_ENABLED" != true ]; then
                                emit_warn "tenants.deployed.jetstream.${app_name}" \
                                    "deployed container '${app_cname}' reached JetStream via ${deployed_transport}, but stream 'ZATCA' does not exist yet (ZATCA_DAEMON_ENABLED is disabled)"
                            else
                                mark_failure "FAIL" "tenants.deployed.jetstream.${app_name}" \
                                    "deployed container '${app_cname}' JetStream stream 'ZATCA' check failed via ${deployed_transport} (${df2}: ${df3})"
                            fi
                            ;;
                        ONBOARD)
                            case "$df2" in
                                OK)
                                    emit_pass "tenants.onboard.${app_name}" \
                                        "live ZATCA onboarding responder active for DBNAME=${df1} via deployed container '${app_cname}' (${deployed_transport}) on control.zatca.onboard.${df1}.*"
                                    ;;
                                NO_RESPONDER)
                                    emit_warn "tenants.onboard.${app_name}" \
                                        "no active ZATCA onboarding responder for DBNAME=${df1} via deployed container '${app_cname}' (NATS 503 No Responders; backend ZATCA onboarding returns 503 until tenant is enabled in zatca_master)"
                                    add_next_step "If tenant '${app_name%-backend}' (DBNAME=${df1}) uses ZATCA, verify it is registered/enabled in zatca_master and picked up by zatca-daemon"
                                    ;;
                                UNEXPECTED_ACCEPT)
                                    mark_failure "FAIL" "tenants.onboard.${app_name}" \
                                        "SAFETY FAIL: empty onboarding probe for DBNAME=${df1} was unexpectedly accepted (${df4})"
                                    ;;
                                *)
                                    emit_warn "tenants.onboard.${app_name}" \
                                        "onboarding responder probe for DBNAME=${df1} via deployed container '${app_cname}' did not complete (${df3}: ${df4})"
                                    ;;
                            esac
                            ;;
                    esac
                done <<< "$deployed_probe_out"
            fi
        done <<< "$backend_apps"
    fi
fi

# =============================================================================
# Summary & Guided Next Steps
# =============================================================================
emit_stage "Summary & Guided Next Steps"
emit_info "summary" "pass=${PASS_COUNT} warn=${WARN_COUNT} fail=${FAIL_COUNT} not_verified=${NOT_VERIFIED_COUNT}"

if [ "${#NEXT_STEPS[@]}" -gt 0 ]; then
    step_idx=1
    for step in "${NEXT_STEPS[@]}"; do
        printf 'NEXT STEP %d | %s\n' "$step_idx" "$step"
        step_idx=$((step_idx + 1))
    done
fi

if [ "$VERIFICATION_OK" = true ]; then
    if [ "$DB_ONLY" = true ]; then
        printf 'OVERALL PASS | selected configuration and direct host-Bash MySQL database access verified without Docker; daemon runtime, /healthz, JetStream, and external invoice submission were not tested\n'
    elif [ "$NATS_ONLY" = true ]; then
        if [ "$DEPLOYED_NATS_VERIFIED" = true ] || [ "$DEPLOYED_APP_NATS_VERIFIED_COUNT" -gt 0 ]; then
            printf 'OVERALL PASS | selected configuration, direct NATS connection, and deployed container NATS verification passed (deployed_apps=%d); MySQL database access, /healthz, and external invoice submission were not tested\n' "$DEPLOYED_APP_NATS_VERIFIED_COUNT"
        elif [ "$DOCKER_DAEMON_REACHABLE" = true ]; then
            printf 'OVERALL PASS | selected configuration and direct NATS connection verified (no running deployed NATS or *-backend containers detected); MySQL database access, /healthz, and external invoice submission were not tested\n'
        else
            printf 'OVERALL PASS | selected configuration and direct NATS connection verified without Docker or MySQL; daemon runtime, database access, /healthz, and external invoice submission were not tested\n'
        fi
    else
        printf 'OVERALL PASS | selected configuration, database access, direct NATS connection, active-branch consumer readiness, and daemon health verified; external invoice submission was not tested\n'
    fi
    exit 0
fi

printf 'OVERALL NOT VERIFIED | one or more required checks failed or remain unknown\n'
if [ "$CONFIG_BLOCKED" = true ]; then
    exit 2
fi
exit 1
