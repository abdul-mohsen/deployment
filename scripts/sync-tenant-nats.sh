#!/usr/bin/env bash
# =============================================================================
# sync-tenant-nats.sh - Safely sync NATS wiring and credentials across Dokku
# backend apps without touching frontends, databases, or deployed images.
# =============================================================================
# Usage:
#   bash scripts/sync-tenant-nats.sh [options]
#   bash scripts/deployctl.sh [--config <file>] nats sync [options]
#
# Options:
#   --config <path>          Path to config.env (also --config=<path>,
#   --env-file <path>        --env-file <path>, --env-file=<path>; default:
#                            $CONFIG_FILE or <repo>/config.env)
#   --tenant <name>          Sync only the named tenant (repeatable; accepts
#                            <name> or <name>-backend; applies TENANT_NAME_PREFIX)
#   --dry-run, --plan        Show planned per-tenant changes without mutating
#                            Dokku config, docker options, or containers
#   --include-stopped        Also restart/rebuild stopped backend apps that
#                            needed NATS/host-gateway updates (or all stopped
#                            targets with --force-restart). Default leaves
#                            stopped apps stopped after updating Dokku config.
#   --no-restart             Update Dokku config and host-gateway options only;
#                            skip container restarts/rebuilds and live verify
#   --force-restart          Restart/rebuild running target containers (and
#                            stopped ones with --include-stopped) even when
#                            Dokku config and live container env already match
#   --no-verify              Skip automatic post-fix live verification
#                            (verify-zatca-environment.sh --nats-only)
#   -h, --help               Show this help
#
# Exit codes:
#   0  All targeted backend apps synced (and post-fix live verification passed)
#   1  One or more backend apps failed to sync, Dokku/Docker unavailable, or
#      post-fix live verification failed
#   2  Invalid CLI usage or blocking config.env / NATS security gate validation
# =============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
source "$SCRIPT_DIR/lib.sh"

usage() {
    cat <<'USAGE'
Usage: scripts/sync-tenant-nats.sh [OPTIONS]

Synchronize NATS_URL, NATS_USER, NATS_PASSWORD, and the
host.docker.internal:host-gateway option from config.env to Dokku *-backend
apps, restarting or rebuilding only affected running backend containers and
verifying the live deployed container NATS connection afterwards.

Frontends, tenant databases, migrations, and deployed images are never modified.

Options:
  --config PATH, --env-file PATH  Select config.env (also --config=PATH / --env-file=PATH;
                                  default: $CONFIG_FILE or <repo>/config.env)
  --tenant NAME                   Target specific tenant(s) only (repeatable; accepts
                                  NAME or NAME-backend; also --tenant=NAME)
  --dry-run, --plan               Inspect drift and print planned actions without changing anything
  --include-stopped               Also start/restart stopped backend apps that had drift
                                  (default updates Dokku config only and leaves stopped apps stopped)
  --no-restart                    Update Dokku config/options only; do not restart/rebuild containers
  --force-restart                 Restart/rebuild target running containers even if already synced
  --no-verify                     Skip post-fix verify-zatca-environment.sh --nats-only check
  -h, --help                      Show this help

Examples:
  sudo bash scripts/deployctl.sh --config /home/ssda/git/deployment/config.env nats sync --dry-run
  sudo bash scripts/deployctl.sh --config /home/ssda/git/deployment/config.env nats sync
  sudo bash scripts/deployctl.sh --config /home/ssda/git/deployment/config.env nats sync --tenant anime8
  sudo bash scripts/deployctl.sh --config /home/ssda/git/deployment/config.env nats sync --include-stopped
USAGE
}

usage_error() {
    printf 'ERROR: %s\n' "$*" >&2
    exit 2
}

SELECTED_CONFIG_FILE="${CONFIG_FILE:-$PROJECT_DIR/config.env}"
DRY_RUN=false
INCLUDE_STOPPED=false
NO_RESTART=false
FORCE_RESTART=false
NO_VERIFY=false
REQUESTED_TENANTS=()

while [ "$#" -gt 0 ]; do
    case "$1" in
        --config|--env-file)
            [ "$#" -ge 2 ] && [ -n "$2" ] || usage_error "$1 requires a path"
            SELECTED_CONFIG_FILE="$2"
            shift 2
            ;;
        --config=*|--env-file=*)
            arg_val="${1#*=}"
            [ -n "$arg_val" ] || usage_error "${1%%=*} requires a path"
            SELECTED_CONFIG_FILE="$arg_val"
            shift
            ;;
        --tenant)
            [ "$#" -ge 2 ] && [ -n "$2" ] || usage_error "--tenant requires a tenant name"
            REQUESTED_TENANTS+=("$2")
            shift 2
            ;;
        --tenant=*)
            arg_val="${1#*=}"
            [ -n "$arg_val" ] || usage_error "--tenant requires a tenant name"
            REQUESTED_TENANTS+=("$arg_val")
            shift
            ;;
        --dry-run|--plan)
            DRY_RUN=true
            shift
            ;;
        --include-stopped)
            INCLUDE_STOPPED=true
            shift
            ;;
        --no-restart)
            NO_RESTART=true
            shift
            ;;
        --force-restart)
            FORCE_RESTART=true
            shift
            ;;
        --no-verify)
            NO_VERIFY=true
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            usage_error "unknown option: $1"
            ;;
    esac
done

if $NO_RESTART && $FORCE_RESTART; then
    usage_error "--no-restart cannot be combined with --force-restart"
fi
if $NO_RESTART && $INCLUDE_STOPPED; then
    usage_error "--no-restart cannot be combined with --include-stopped"
fi

if [ ! -f "$SELECTED_CONFIG_FILE" ] || [ ! -r "$SELECTED_CONFIG_FILE" ]; then
    usage_error "config file not found or unreadable: $SELECTED_CONFIG_FILE"
fi
if LC_ALL=C grep -q $'\r' "$SELECTED_CONFIG_FILE"; then
    usage_error "config file contains CRLF line endings: $SELECTED_CONFIG_FILE (normalize with: sed -i 's/\\r\$//' '$SELECTED_CONFIG_FILE')"
fi

# shellcheck disable=SC1090
source "$SELECTED_CONFIG_FILE"
CONFIG_FILE="$SELECTED_CONFIG_FILE"
deployment_init_logging

GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
NC='\033[0m'

redact_secret() {
    local text="${1-}"
    if [ -n "${NATS_PASSWORD:-}" ]; then
        text="${text//"$NATS_PASSWORD"/[REDACTED]}"
    fi
    printf '%s' "$text"
}

log()   { local m; m="$(redact_secret "$*")"; deployment_log INFO "$m"; echo -e "${GREEN}[+]${NC} $m"; }
warn()  { local m; m="$(redact_secret "$*")"; deployment_log WARN "$m"; echo -e "${YELLOW}[!]${NC} $m"; }
error() { local m; m="$(redact_secret "$*")"; deployment_log ERROR "$m"; echo -e "${RED}[x]${NC} $m" >&2; }

# Pre-flight validation: fail closed before mutating any tenant.
if ! prepare_backend_nats_url; then
    error "Invalid NATS_URL / ZATCA_NATS_PORT configuration in ${CONFIG_FILE}."
    exit 2
fi
if ! prepare_backend_nats_credentials; then
    error "Invalid NATS credentials or ZATCA security gate configuration in ${CONFIG_FILE}."
    exit 2
fi
if ! EFFECTIVE_TENANT_DB_PREFIX="$(resolve_zatca_tenant_db_prefix)"; then
    error "Conflicting or invalid TENANT_NAME_PREFIX / TENANT_DB_PREFIX in ${CONFIG_FILE}."
    exit 2
fi

if ! command -v docker >/dev/null 2>&1; then
    error "docker CLI is required to sync Dokku backend NATS wiring."
    exit 1
fi
DOKKU_CONTAINER="${DOKKU_CONTAINER:-dokku}"
if ! docker ps --format '{{.Names}}' 2>/dev/null | tr -d '\r' | grep -qxF "$DOKKU_CONTAINER"; then
    error "Dokku container '${DOKKU_CONTAINER}' is not running."
    exit 1
fi
# Prevent lib.sh's ensure_dokku_running from re-sourcing repo config.env/install.env
# over the explicitly selected --config file or auto-booting setup-dokku.sh.
export _DOKKU_ENSURED=1
if $DRY_RUN; then
    export _DOKKU_HOSTS_FIXED=1
fi

EXPECTED_NATS_URL="$BACKEND_NATS_URL"
EXPECTED_NATS_USER="${NATS_USER:-}"
EXPECTED_NATS_PASSWORD="${NATS_PASSWORD:-}"
HOST_GW_OPTION="--add-host=host.docker.internal:host-gateway"

# Extract NATS hostname from BACKEND_NATS_URL to decide whether live containers
# require a host.docker.internal mapping.
nats_url_host() {
    local rest="${1#*://}"
    local hostport="${rest%%/*}"
    if [[ "$hostport" == "["*"]"* ]]; then
        printf '%s' "${hostport%%]*}" | sed 's/^\[//'
    else
        printf '%s' "${hostport%%:*}"
    fi
}

EXPECTED_NATS_HOST="$(nats_url_host "$EXPECTED_NATS_URL")"
NEEDS_HOST_DOCKER_INTERNAL=false
if [ "${EXPECTED_NATS_HOST,,}" = "host.docker.internal" ]; then
    NEEDS_HOST_DOCKER_INTERNAL=true
fi

# Inspect a running container's Config.Env for NATS_URL, NATS_USER, NATS_PASSWORD
# without printing secrets or passing credentials on command-line argv.
inspect_container_nats_env() {
    local cid="$1"
    INSPECT_ENV_OK=false
    INSPECT_NATS_URL=""
    INSPECT_NATS_USER=""
    INSPECT_NATS_PASSWORD=""
    local raw_env env_line
    if ! raw_env="$(docker inspect --format '{{range .Config.Env}}{{println .}}{{end}}' "$cid" 2>/dev/null)"; then
        return 1
    fi
    INSPECT_ENV_OK=true
    while IFS= read -r env_line; do
        env_line="${env_line%$'\r'}"
        case "$env_line" in
            NATS_URL=*)      INSPECT_NATS_URL="${env_line#NATS_URL=}" ;;
            NATS_USER=*)     INSPECT_NATS_USER="${env_line#NATS_USER=}" ;;
            NATS_PASSWORD=*) INSPECT_NATS_PASSWORD="${env_line#NATS_PASSWORD=}" ;;
        esac
    done <<< "$raw_env"
    return 0
}

# Non-mutating daemon pre-flight check: warn loudly if zatca-daemon itself is
# stopped or still running with stale credentials compared to config.env.
check_daemon_nats_alignment() {
    case "${ZATCA_DAEMON_ENABLED:-0}" in
        1|true|yes) ;;
        *) return 0 ;;
    esac

    local daemon_container="${ZATCA_DAEMON_CONTAINER:-zatca-daemon}"
    local daemon_running
    daemon_running="$(docker inspect --format '{{.State.Running}}' "$daemon_container" 2>/dev/null | tr -d '\r' || true)"
    if [ "$daemon_running" != "true" ]; then
        warn "ZATCA daemon container '${daemon_container}' is not running; tenants will still be synced to ${CONFIG_FILE}, then recreate the daemon with: bash scripts/setup-zatca-daemon.sh --config ${CONFIG_FILE} --recreate"
        return 0
    fi

    if inspect_container_nats_env "$daemon_container"; then
        local daemon_drifts=()
        [ "$INSPECT_NATS_USER" = "$EXPECTED_NATS_USER" ] || daemon_drifts+=("NATS_USER")
        [ "$INSPECT_NATS_PASSWORD" = "$EXPECTED_NATS_PASSWORD" ] || daemon_drifts+=("NATS_PASSWORD")
        if [ "${#daemon_drifts[@]}" -gt 0 ]; then
            warn "Running '${daemon_container}' container has drifted ${daemon_drifts[*]} vs ${CONFIG_FILE}; recreate it so broker and backends match: bash scripts/setup-zatca-daemon.sh --config ${CONFIG_FILE} --recreate"
        fi
    fi
}

find_running_backend_container() {
    local app="$1" cid=""
    cid="$(docker ps -q --filter "label=com.dokku.app-name=${app}" --filter "label=com.dokku.process-type=web" 2>/dev/null | head -n 1 | tr -d '\r' || true)"
    if [ -z "$cid" ]; then
        cid="$(docker ps -q --filter "label=com.dokku.app-name=${app}" 2>/dev/null | head -n 1 | tr -d '\r' || true)"
    fi
    if [ -z "$cid" ]; then
        cid="$(docker ps --filter "name=^${app}\\.web\\." --format '{{.ID}}' 2>/dev/null | head -n 1 | tr -d '\r' || true)"
    fi
    printf '%s' "$cid"
}

container_has_host_docker_internal() {
    local cid="$1" etc_hosts extra_hosts
    etc_hosts="$(docker exec "$cid" cat /etc/hosts </dev/null 2>/dev/null || true)"
    if [ -n "${etc_hosts//[[:space:]]/}" ]; then
        if awk '{sub(/#.*/, ""); for (i=2; i<=NF; i++) if (tolower($i) == "host.docker.internal") found=1} END {exit(found ? 0 : 1)}' <<< "$etc_hosts"; then
            return 0
        fi
        return 1
    fi
    extra_hosts="$(docker inspect --format '{{range .HostConfig.ExtraHosts}}{{println .}}{{end}}' "$cid" 2>/dev/null || true)"
    if grep -Eiq '^host\.docker\.internal:' <<< "$extra_hosts"; then
        return 0
    fi
    return 1
}

join_by_comma() {
    local out="" item
    for item in "$@"; do
        [ -n "$out" ] && out+=", "
        out+="$item"
    done
    printf '%s' "$out"
}

check_daemon_nats_alignment

ALL_APPS_RAW="$(dokku apps:list </dev/null 2>/dev/null | tr -d '\r' | grep -v '^=====>' | awk 'NF {print $1}' || true)"
declare -A EXISTING_APPS=()
while IFS= read -r app_entry; do
    [ -n "$app_entry" ] || continue
    EXISTING_APPS["$app_entry"]=1
done <<< "$ALL_APPS_RAW"

TARGET_APPS=()
declare -A SEEN_TARGETS=()

if [ "${#REQUESTED_TENANTS[@]}" -gt 0 ]; then
    for raw_t in "${REQUESTED_TENANTS[@]}"; do
        clean_t="${raw_t%-backend}"
        if ! full_t="$(tenant_full_name "$clean_t")"; then
            error "Invalid --tenant name: ${raw_t}"
            exit 2
        fi
        backend_app="${full_t}-backend"
        if [ -z "${EXISTING_APPS[$backend_app]:-}" ] && ! dokku apps:exists "$backend_app" </dev/null >/dev/null 2>&1; then
            error "Dokku backend app '${backend_app}' was not found."
            exit 1
        fi
        if [ -z "${SEEN_TARGETS[$backend_app]:-}" ]; then
            SEEN_TARGETS["$backend_app"]=1
            TARGET_APPS+=("$backend_app")
        fi
    done
else
    while IFS= read -r app_entry; do
        [ -n "$app_entry" ] || continue
        [[ "$app_entry" == *-backend ]] || continue
        tenant_name="${app_entry%-backend}"
        tenant_in_scope "$tenant_name" || continue
        if [ -z "${SEEN_TARGETS[$app_entry]:-}" ]; then
            SEEN_TARGETS["$app_entry"]=1
            TARGET_APPS+=("$app_entry")
        fi
    done < <(printf '%s\n' "$ALL_APPS_RAW" | sort)
fi

if [ "${#TARGET_APPS[@]}" -eq 0 ]; then
    log "No in-scope Dokku *-backend apps found (config=${CONFIG_FILE})."
    exit 0
fi

mode_desc="apply"
$DRY_RUN && mode_desc="dry-run"
log "Syncing NATS wiring for ${#TARGET_APPS[@]} backend app(s) (mode=${mode_desc}, url=${EXPECTED_NATS_URL}, user=${EXPECTED_NATS_USER:-<none>}, config=${CONFIG_FILE})"

UPDATED_COUNT=0
ALREADY_SYNCED_COUNT=0
STOPPED_CONFIG_ONLY_COUNT=0
UPDATED_NO_RESTART_COUNT=0
NO_RESTART_PENDING_COUNT=0
PLANNED_UPDATE_COUNT=0
SKIPPED_OUT_OF_SCOPE_COUNT=0
FAILED_COUNT=0

for backend_app in "${TARGET_APPS[@]}"; do
    tenant_name="${backend_app%-backend}"
    deployment_set_tenant "$tenant_name"

    cur_dbname="$(dokku config:get "$backend_app" DBNAME </dev/null 2>/dev/null | tr -d '\r' | awk 'NF {print $1; exit}' || true)"
    if [ "${#REQUESTED_TENANTS[@]}" -eq 0 ] && [ -n "$EFFECTIVE_TENANT_DB_PREFIX" ] && [ -n "$cur_dbname" ] && [[ "$cur_dbname" != "${EFFECTIVE_TENANT_DB_PREFIX}"* ]]; then
        log "SKIP | ${backend_app} | DBNAME=${cur_dbname} is outside active TENANT_DB_PREFIX=${EFFECTIVE_TENANT_DB_PREFIX}"
        SKIPPED_OUT_OF_SCOPE_COUNT=$((SKIPPED_OUT_OF_SCOPE_COUNT + 1))
        continue
    fi

    cur_url="$(dokku config:get "$backend_app" NATS_URL </dev/null 2>/dev/null | tr -d '\r' || true)"
    cur_user="$(dokku config:get "$backend_app" NATS_USER </dev/null 2>/dev/null | tr -d '\r' || true)"
    cur_pass="$(dokku config:get "$backend_app" NATS_PASSWORD </dev/null 2>/dev/null | tr -d '\r' || true)"

    dokku_diffs=()
    [ "$cur_url" = "$EXPECTED_NATS_URL" ] || dokku_diffs+=("NATS_URL")
    [ "$cur_user" = "$EXPECTED_NATS_USER" ] || dokku_diffs+=("NATS_USER")
    [ "$cur_pass" = "$EXPECTED_NATS_PASSWORD" ] || dokku_diffs+=("NATS_PASSWORD")

    needs_dokku_config=false
    [ "${#dokku_diffs[@]}" -gt 0 ] && needs_dokku_config=true

    needs_host_gateway=false
    missing_gw_phases=()
    for phase in deploy run; do
        phase_opts="$(dokku docker-options:list "$backend_app" --phase "$phase" </dev/null 2>/dev/null | tr -d '\r' || true)"
        if ! grep -Fq -- "$HOST_GW_OPTION" <<< "$phase_opts"; then
            needs_host_gateway=true
            missing_gw_phases+=("$phase")
        fi
    done

    app_cid="$(find_running_backend_container "$backend_app")"
    is_running=false
    state_label="stopped"
    if [ -n "$app_cid" ]; then
        is_running=true
        state_label="running"
    fi

    live_diffs=()
    live_missing_host_gw=false
    needs_live_reload=false
    if $is_running; then
        if inspect_container_nats_env "$app_cid"; then
            [ "$INSPECT_NATS_URL" = "$EXPECTED_NATS_URL" ] || live_diffs+=("live:NATS_URL")
            [ "$INSPECT_NATS_USER" = "$EXPECTED_NATS_USER" ] || live_diffs+=("live:NATS_USER")
            [ "$INSPECT_NATS_PASSWORD" = "$EXPECTED_NATS_PASSWORD" ] || live_diffs+=("live:NATS_PASSWORD")
        else
            live_diffs+=("live:env_unreadable")
        fi
        if $NEEDS_HOST_DOCKER_INTERNAL && ! container_has_host_docker_internal "$app_cid"; then
            live_missing_host_gw=true
            live_diffs+=("live:host.docker.internal")
        fi
        if [ "${#live_diffs[@]}" -gt 0 ] || $live_missing_host_gw; then
            needs_live_reload=true
        fi
    fi

    needs_rebuild=false
    if $needs_host_gateway || $live_missing_host_gw; then
        needs_rebuild=true
    fi

    needs_container_action=false
    if ! $NO_RESTART; then
        if $is_running; then
            if $needs_dokku_config || $needs_host_gateway || $needs_live_reload || $FORCE_RESTART; then
                needs_container_action=true
            fi
        elif $INCLUDE_STOPPED; then
            if $needs_dokku_config || $needs_host_gateway || $FORCE_RESTART; then
                needs_container_action=true
            fi
        fi
    fi

    if ! $needs_dokku_config && ! $needs_host_gateway && ! $needs_container_action; then
        if $is_running; then
            if $NO_RESTART && $needs_live_reload; then
                warn "SKIP_RESTART | ${backend_app} | Dokku config aligned, but running container still differs ($(join_by_comma "${live_diffs[@]}")); restart skipped (--no-restart)"
                NO_RESTART_PENDING_COUNT=$((NO_RESTART_PENDING_COUNT + 1))
            else
                log "OK | ${backend_app} | already synced (running)"
                ALREADY_SYNCED_COUNT=$((ALREADY_SYNCED_COUNT + 1))
            fi
        else
            log "OK | ${backend_app} | already synced (stopped; left stopped)"
            ALREADY_SYNCED_COUNT=$((ALREADY_SYNCED_COUNT + 1))
        fi
        continue
    fi

    reasons=()
    if [ "${#dokku_diffs[@]}" -gt 0 ]; then
        reasons+=("dokku:$(join_by_comma "${dokku_diffs[@]}")")
    fi
    if [ "${#missing_gw_phases[@]}" -gt 0 ]; then
        reasons+=("missing_host_gateway:$(join_by_comma "${missing_gw_phases[@]}")")
    fi
    if [ "${#live_diffs[@]}" -gt 0 ]; then
        reasons+=("$(join_by_comma "${live_diffs[@]}")")
    fi
    if $FORCE_RESTART && [ "${#reasons[@]}" -eq 0 ]; then
        reasons+=("force_restart")
    fi

    actions=()
    $needs_host_gateway && actions+=("add host-gateway")
    $needs_dokku_config && actions+=("config:set NATS_URL/NATS_USER/NATS_PASSWORD")
    if $needs_container_action; then
        if $needs_rebuild; then
            actions+=("ps:rebuild")
        else
            actions+=("ps:restart")
        fi
    elif ! $is_running; then
        actions+=("leave stopped")
    elif $NO_RESTART; then
        actions+=("skip restart (--no-restart)")
    fi

    reason_str="$(join_by_comma "${reasons[@]}")"
    action_str="$(join_by_comma "${actions[@]}")"

    if $DRY_RUN; then
        log "PLAN | ${backend_app} | state=${state_label} | reasons=${reason_str} | actions=${action_str}"
        PLANNED_UPDATE_COUNT=$((PLANNED_UPDATE_COUNT + 1))
        continue
    fi

    tenant_ok=true
    if $needs_host_gateway; then
        if ! gw_out="$(ensure_dokku_host_gateway "$backend_app" </dev/null 2>&1)"; then
            error "FAIL | ${backend_app} | failed to apply host-gateway option: ${gw_out}"
            tenant_ok=false
        fi
    fi

    if $tenant_ok && $needs_dokku_config; then
        if ! cfg_out="$(dokku config:set --no-restart "$backend_app" \
            NATS_URL="$EXPECTED_NATS_URL" \
            "${BACKEND_NATS_CREDENTIALS[@]}" </dev/null 2>&1)"; then
            error "FAIL | ${backend_app} | failed to update Dokku NATS config: ${cfg_out}"
            tenant_ok=false
        fi
    fi

    if $tenant_ok && $needs_container_action; then
        if $needs_rebuild; then
            log "APPLY | ${backend_app} | rebuilding backend container to apply host-gateway and NATS config"
            if ! ps_out="$(dokku ps:rebuild "$backend_app" </dev/null 2>&1)"; then
                error "FAIL | ${backend_app} | dokku ps:rebuild failed: ${ps_out}"
                tenant_ok=false
            fi
        else
            log "APPLY | ${backend_app} | restarting backend container to load synced NATS config"
            if ! ps_out="$(dokku ps:restart "$backend_app" </dev/null 2>&1)"; then
                error "FAIL | ${backend_app} | dokku ps:restart failed: ${ps_out}"
                tenant_ok=false
            fi
        fi
    fi

    if ! $tenant_ok; then
        FAILED_COUNT=$((FAILED_COUNT + 1))
        continue
    fi

    if $needs_container_action; then
        UPDATED_COUNT=$((UPDATED_COUNT + 1))
        log "FIXED | ${backend_app} | state=${state_label} | applied=${action_str}"
    elif ! $is_running; then
        STOPPED_CONFIG_ONLY_COUNT=$((STOPPED_CONFIG_ONLY_COUNT + 1))
        log "UPDATED_STOPPED | ${backend_app} | updated Dokku config/options only (container stopped; re-run with --include-stopped to start)"
    else
        UPDATED_NO_RESTART_COUNT=$((UPDATED_NO_RESTART_COUNT + 1))
        warn "UPDATED_CONFIG | ${backend_app} | updated Dokku config/options only (--no-restart; restart required to reload live container)"
    fi
done

deployment_set_tenant ""

echo ""
echo "=== NATS Sync Summary ==="
if $DRY_RUN; then
    printf 'targets=%d planned_updates=%d already_synced=%d skipped_out_of_scope=%d failed=%d mode=dry-run\n' \
        "${#TARGET_APPS[@]}" "$PLANNED_UPDATE_COUNT" "$ALREADY_SYNCED_COUNT" "$SKIPPED_OUT_OF_SCOPE_COUNT" "$FAILED_COUNT"
    log "Dry run complete; no changes were applied. Re-run without --dry-run to apply."
    exit 0
fi

printf 'targets=%d updated=%d already_synced=%d stopped_config_only=%d updated_no_restart=%d pending_restart=%d skipped_out_of_scope=%d failed=%d\n' \
    "${#TARGET_APPS[@]}" "$UPDATED_COUNT" "$ALREADY_SYNCED_COUNT" "$STOPPED_CONFIG_ONLY_COUNT" "$UPDATED_NO_RESTART_COUNT" "$NO_RESTART_PENDING_COUNT" "$SKIPPED_OUT_OF_SCOPE_COUNT" "$FAILED_COUNT"

if [ "$FAILED_COUNT" -gt 0 ]; then
    error "NATS sync failed for ${FAILED_COUNT} backend app(s)."
    exit 1
fi

if $NO_RESTART; then
    warn "Skipping post-fix live NATS verification because --no-restart was set."
    exit 0
fi

if $NO_VERIFY; then
    log "Skipping post-fix live NATS verification (--no-verify)."
    exit 0
fi

verify_script="$SCRIPT_DIR/verify-zatca-environment.sh"
if [ ! -f "$verify_script" ]; then
    warn "Verifier script not found (${verify_script}); skipping post-fix verification."
    exit 0
fi

verify_args=(--nats-only --config "$CONFIG_FILE")
if [ "${#REQUESTED_TENANTS[@]}" -gt 0 ]; then
    for backend_app in "${TARGET_APPS[@]}"; do
        verify_args+=(--tenant "${backend_app%-backend}")
    done
fi

echo ""
log "Running post-fix live NATS verification..."
bash "$verify_script" "${verify_args[@]}"
