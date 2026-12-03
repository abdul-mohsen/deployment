#!/usr/bin/env bash
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$REPO_DIR"

pass() { echo "PASS: $*"; }
fail() { echo "FAIL: $*" >&2; exit 1; }

tmpdir="$(mktemp -d)"
trap 'rm -rf "$tmpdir"' EXIT

cat > "$tmpdir/docker" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${DOCKER_LOG:?}"
case "$1" in
    ps)
        echo dokku
        ;;
    pull)
        exit 1
        ;;
    exec)
        case "$*" in
            *" hostname"*) echo dokku-host ;;
            *"domains:report old-frontend"*) echo old.example.com ;;
            *"domains:report old-backend"*) echo old.example.com ;;
            *"config:get old-frontend APP_DOMAIN"*) echo old.example.com ;;
            *"config:get old-frontend API_URL"*) echo https://old.example.com/api ;;
            *"docker-options:list old-backend --phase deploy"*)
                if grep -Fq 'docker-options:add old-backend deploy' "$DOCKER_LOG"; then
                    echo "--add-host=host.docker.internal:host-gateway"
                fi
                ;;
            *"docker-options:list old-backend --phase run"*)
                if grep -Fq 'docker-options:add old-backend run' "$DOCKER_LOG"; then
                    echo "--add-host=host.docker.internal:host-gateway"
                fi
                ;;
            *" grep -q"*) exit 1 ;;
        esac
        ;;
    *)
        ;;
esac
STUB
chmod +x "$tmpdir/docker"

cat > "$tmpdir/config.env" <<'CONFIG'
BASE_DOMAIN=example.com
PUBLIC_PROTOCOL=https
DASHBOARD_ENV=prod
CONFIG

export DOCKER_LOG="$tmpdir/docker.log"
export PATH="$tmpdir:$PATH"
bash scripts/update-tenant.sh old --config "$tmpdir/config.env" >/dev/null

grep -q 'dokku domains:clear old-backend' "$DOCKER_LOG" \
    || fail "update did not clear old backend domains"
grep -q 'dokku proxy:disable old-backend' "$DOCKER_LOG" \
    || fail "update did not disable old backend proxy"
grep -q 'dokku domains:add old-frontend old.example.com' "$DOCKER_LOG" \
    || fail "update did not assign current frontend domain"
grep -q 'APP_DOMAIN=old.example.com API_URL=https://old.example.com/api' "$DOCKER_LOG" \
    || fail "update did not refresh persisted frontend URLs"
grep -q 'dokku ps:restart old-frontend' "$DOCKER_LOG" \
    || fail "update did not restart frontend after URL refresh"

{
    : > "$DOCKER_LOG"
    if bash scripts/update-tenant.sh old \
        --frontend-image repo/ifritah-web:broken \
        --config "$tmpdir/config.env" >/dev/null 2>&1; then
        fail "update unexpectedly succeeded after image pull failure"
    fi
}

routing_line="$(grep -n 'dokku domains:add old-frontend old.example.com' "$DOCKER_LOG" | head -1 | cut -d: -f1)"
pull_line="$(grep -n '^pull repo/ifritah-web:broken$' "$DOCKER_LOG" | head -1 | cut -d: -f1)"
[ -n "$routing_line" ] || fail "routing was not repaired before failed image pull"
[ -n "$pull_line" ] || fail "failed image pull was not recorded"
[ "$routing_line" -lt "$pull_line" ] \
    || fail "routing repair ran after image pull"

{
    : > "$DOCKER_LOG"
    bash scripts/update-tenant.sh old --restart --config "$tmpdir/config.env" >/dev/null
}
gateway_add_line="$(grep -n 'docker-options:add old-backend deploy' "$DOCKER_LOG" | head -1 | cut -d: -f1)"
gateway_rebuild_line="$(grep -n 'dokku ps:rebuild old-backend' "$DOCKER_LOG" | head -1 | cut -d: -f1)"
[ -n "$gateway_add_line" ] && [ -n "$gateway_rebuild_line" ] ||
    fail "restart-only update did not install and apply a newly added host-gateway route"
[ "$gateway_add_line" -lt "$gateway_rebuild_line" ] ||
    fail "backend rebuild ran before host-gateway option installation"
if grep -Fq 'dokku ps:restart old-backend' "$DOCKER_LOG"; then
    fail "restart-only update restarted instead of rebuilding after adding a new Docker option"
fi

{
    : > "$DOCKER_LOG"
    bash scripts/update-tenant.sh old --env FOO=bar --config "$tmpdir/config.env" >/dev/null
}
grep -Fq 'docker-options:add old-backend deploy --add-host=host.docker.internal:host-gateway' "$DOCKER_LOG" \
    || fail "--env update did not ensure deploy host-gateway option on old-backend"
grep -Fq 'docker-options:add old-backend run --add-host=host.docker.internal:host-gateway' "$DOCKER_LOG" \
    || fail "--env update did not ensure run host-gateway option on old-backend"
grep -Fq 'dokku config:set --no-restart old-backend FOO=bar' "$DOCKER_LOG" \
    || fail "--env update did not set FOO=bar on old-backend"
if grep -Fq 'dokku ps:rebuild old-backend' "$DOCKER_LOG"; then
    fail "--env update unexpectedly rebuilt old-backend without --restart/--scale"
fi

{
    : > "$DOCKER_LOG"
    bash scripts/update-tenant.sh old --routing-only --config "$tmpdir/config.env" >/dev/null
}
if grep -Fq 'docker-options:' "$DOCKER_LOG"; then
    fail "--routing-only update unexpectedly touched backend docker-options"
fi

pass "tenant update repairs routing, ensures host-gateway on --env updates, and rebuilds an existing backend to apply new host options"
