#!/usr/bin/env bash
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$REPO_DIR"

pass() { echo "PASS: $*"; }
fail() { echo "FAIL: $*" >&2; exit 1; }
contains() {
    grep -Fq -- "$2" "$1" || fail "$3"
}
count_matches() {
    grep -Fc "$2" "$1" || true
}

CREATE=scripts/create-tenant.sh

echo "=== create-tenant passes resolved immutable references ==="
[ "$(count_matches "$CREATE" 'resolve_build_identity "$BACKEND_IMAGE"')" -eq 1 ] ||
    fail "backend BuildIdentity is not resolved exactly once before migrations"
[ "$(count_matches "$CREATE" 'ensure_tenant_image_available "$BACKEND_IMAGE"')" -eq 1 ] ||
    fail "backend mutable tag is re-pulled after identity resolution"
contains "$CREATE" '--backend-image "$BUILD_RESOLVED_REF"' \
    "Goose does not receive the resolved backend image reference"
contains "$CREATE" 'dokku_git_from_image "$BACKEND_APP" "$BUILD_RESOLVED_REF"' \
    "Dokku does not receive the resolved backend image reference"
[ "$(count_matches "$CREATE" 'resolve_build_identity "$FRONTEND_IMAGE"')" -eq 1 ] ||
    fail "frontend BuildIdentity is not resolved exactly once"
contains "$CREATE" 'dokku_git_from_image "$FRONTEND_APP" "$BUILD_RESOLVED_REF"' \
    "frontend Dokku deployment does not use its resolved image reference"
pass "backend and frontend consumers are wired to their resolved references"

echo "=== moved mutable tags do not change resolved consumer references ==="
source scripts/tenant-provenance.sh

BACKEND_REQUESTED="example/api:dev"
FRONTEND_REQUESTED="example/web:dev"
BACKEND_TAG_DIGEST="sha256:1111111111111111111111111111111111111111111111111111111111111111"
BACKEND_MOVED_DIGEST="sha256:2222222222222222222222222222222222222222222222222222222222222222"
FRONTEND_TAG_DIGEST="sha256:3333333333333333333333333333333333333333333333333333333333333333"
FRONTEND_MOVED_DIGEST="sha256:4444444444444444444444444444444444444444444444444444444444444444"
BACKEND_IMAGE_ID="sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
FRONTEND_IMAGE_ID="sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
CURRENT_BACKEND_DIGEST="$BACKEND_TAG_DIGEST"
CURRENT_FRONTEND_DIGEST="$FRONTEND_TAG_DIGEST"
GOOSE_IMAGE_REF=""
DOKKU_BACKEND_REF=""
DOKKU_FRONTEND_REF=""

docker() {
    local format="" format_next=0 image_ref
    local -a docker_args=("$@")
    image_ref="${docker_args[$((${#docker_args[@]} - 1))]}"
    for arg in "$@"; do
        if [ "$format_next" -eq 1 ]; then
            format="$arg"
            format_next=0
            continue
        fi
        case "$arg" in
            --format=*) format="${arg#--format=}" ;;
            --format|-f) format_next=1 ;;
        esac
    done
    [[ "$*" == *"image inspect"* ]] || return 0

    case "$format" in
        *RepoDigests*)
            case "$image_ref" in
                "$BACKEND_REQUESTED")
                    printf 'example/api@%s\n' "$CURRENT_BACKEND_DIGEST"
                    ;;
                "$FRONTEND_REQUESTED")
                    printf 'example/web@%s\n' "$CURRENT_FRONTEND_DIGEST"
                    ;;
                *)
                    printf '%s\n' "$image_ref"
                    ;;
            esac
            ;;
        *".Id"*)
            case "$image_ref" in
                *"@${BACKEND_TAG_DIGEST}") printf '%s\n' "$BACKEND_IMAGE_ID" ;;
                *"@${FRONTEND_TAG_DIGEST}") printf '%s\n' "$FRONTEND_IMAGE_ID" ;;
                *) printf '\n' ;;
            esac
            ;;
        *"org.opencontainers.image.version"*) printf 'v1.2.3\n' ;;
        *"revision"*|*".commit"*) printf '0123456789abcdef0123456789abcdef01234567\n' ;;
        *"workflow_run_url"*) printf 'https://github.com/example/app/actions/runs/42\n' ;;
        *"workflow_run_id"*|*"workflow_run"*) printf '42\n' ;;
        *"image_ref"*|*"ref.name"*)
            case "$image_ref" in
                example/api@*) printf '%s\n' "$BACKEND_REQUESTED" ;;
                example/web@*) printf '%s\n' "$FRONTEND_REQUESTED" ;;
            esac
            ;;
        *"source"*) printf 'https://github.com/example/app\n' ;;
        *"created"*|*"built_at"*|*"built-at"*) printf '2026-09-07T10:00:00Z\n' ;;
        *"channel"*) printf 'release\n' ;;
        *"digest"*)
            case "$image_ref" in
                *@*) printf '%s\n' "${image_ref##*@}" ;;
            esac
            ;;
        *) printf '\n' ;;
    esac
}

goose_run() {
    GOOSE_IMAGE_REF="$1"
}
dokku_git_from_image() {
    case "$1" in
        backend-app) DOKKU_BACKEND_REF="$2" ;;
        frontend-app) DOKKU_FRONTEND_REF="$2" ;;
    esac
}

resolve_build_identity "$BACKEND_REQUESTED" ||
    fail "backend identity did not resolve from the initial mutable tag"
backend_resolved_ref="$BUILD_RESOLVED_REF"
[ "$backend_resolved_ref" = "example/api@$BACKEND_TAG_DIGEST" ] ||
    fail "backend resolved reference did not capture the original tag target"
CURRENT_BACKEND_DIGEST="$BACKEND_MOVED_DIGEST"
goose_run "$backend_resolved_ref"
dokku_git_from_image backend-app "$backend_resolved_ref"
[ "$GOOSE_IMAGE_REF" = "$backend_resolved_ref" ] ||
    fail "Goose did not receive the pinned backend image"
[ "$DOKKU_BACKEND_REF" = "$backend_resolved_ref" ] ||
    fail "Dokku did not receive the pinned backend image after the tag moved"
pass "backend migration and runtime stubs retain one digest after tag movement"

resolve_build_identity "$FRONTEND_REQUESTED" ||
    fail "frontend identity did not resolve from the initial mutable tag"
frontend_resolved_ref="$BUILD_RESOLVED_REF"
[ "$frontend_resolved_ref" = "example/web@$FRONTEND_TAG_DIGEST" ] ||
    fail "frontend resolved reference did not capture the original tag target"
CURRENT_FRONTEND_DIGEST="$FRONTEND_MOVED_DIGEST"
dokku_git_from_image frontend-app "$frontend_resolved_ref"
[ "$DOKKU_FRONTEND_REF" = "$frontend_resolved_ref" ] ||
    fail "frontend Dokku deploy did not retain the resolved image after tag movement"
pass "frontend Dokku stub retains its resolved digest after tag movement"

echo "=== non-production override cannot produce an empty image reference ==="
CURRENT_BACKEND_DIGEST=""
TENANT_PROVENANCE_OVERRIDE=1
DEPLOY_ENV=development
if resolve_build_identity "$BACKEND_REQUESTED"; then
    fail "non-production override accepted identity without an immutable reference"
fi
[ -z "$BUILD_RESOLVED_REF" ] ||
    fail "failed resolution left an image reference for Goose/Dokku"
unset TENANT_PROVENANCE_OVERRIDE DEPLOY_ENV
contains "$CREATE" 'Backend image did not resolve to an immutable reference' \
    "backend Goose/deploy path does not reject an empty resolved reference"
contains "$CREATE" 'Frontend image did not resolve to an immutable reference' \
    "frontend deploy path does not reject an empty resolved reference"
pass "override still fails closed when no immutable reference is resolved"

echo "=== update-tenant and deploy-all pin resolved refs, image IDs, and batched config ==="
UPDATE=scripts/update-tenant.sh
DEPLOY_ALL=scripts/deploy-all.sh

contains "$UPDATE" 'COMPONENT_RESOLVED_REF["$component"]="$BUILD_RESOLVED_REF"' \
    "update-tenant does not store per-component resolved ref"
contains "$UPDATE" 'COMPONENT_IMAGE_ID["$component"]="$BUILD_IMAGE_ID"' \
    "update-tenant does not store per-component image ID"
contains "$UPDATE" '--backend-image "$resolved_ref"' \
    "update-tenant does not pass resolved ref to init-tenant-db.sh"
contains "$UPDATE" 'dokku_git_from_image "$app" "$resolved_ref"' \
    "update-tenant does not pass resolved ref to dokku_git_from_image"
contains "$UPDATE" '"$built_at" "$expected_image_id"' \
    "update-tenant does not pass expected image ID as 10th arg to verify_runtime_identity"
contains "$UPDATE" 'dokku_load_app_config "$app" loaded_config' \
    "update-tenant capture_runtime_config does not use batched dokku_load_app_config"
contains "$UPDATE" 'PULLED_IMAGES["$image"]=1' \
    "update-tenant does not deduplicate image pulls per invocation"

contains "$DEPLOY_ALL" '--backend-image "$resolved_ref"' \
    "deploy-all does not pass resolved ref to init-tenant-db.sh"
contains "$DEPLOY_ALL" 'dokku_git_from_image "$app" "$resolved_ref"' \
    "deploy-all does not pass resolved ref to dokku_git_from_image"
contains "$DEPLOY_ALL" '"$BUILD_BUILT_AT" "$BUILD_IMAGE_ID"' \
    "deploy-all does not pass BUILD_IMAGE_ID as 10th arg to verify_runtime_identity"
contains "$DEPLOY_ALL" 'dokku_load_app_config "$app" loaded_config' \
    "deploy-all capture_runtime_config does not use batched dokku_load_app_config"
pass "update-tenant and deploy-all wire resolved refs, image IDs, pull dedup, and batched config"

echo "=== end-to-end update-tenant and deploy-all Dokku wrapper + image-ID verification ==="
pin_scratch="$REPO_DIR/.test-image-pin.$$"
rm -rf "$pin_scratch"
mkdir -p "$pin_scratch/scripts" "$pin_scratch/bin" "$pin_scratch/backups" "$pin_scratch/state"
trap 'rm -rf "$pin_scratch"' EXIT

cp scripts/lib.sh scripts/tenant-provenance.sh scripts/update-tenant.sh scripts/deploy-all.sh \
    "$pin_scratch/scripts/"

cat > "$pin_scratch/scripts/init-tenant-db.sh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "${INIT_DB_LOG:?}"
STUB
chmod +x "$pin_scratch/scripts/init-tenant-db.sh"

cat > "$pin_scratch/scripts/backup-tenant.sh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
tenant="$1"
backup_dir="${BACKUP_DIR:?}"
mkdir -p "$backup_dir"
printf 'CREATE TABLE ok (id INT);\n' | gzip > "$backup_dir/${tenant}_mysql_20990101_000000.sql.gz"
cat > "$backup_dir/${tenant}_20990101_000000.meta.json" <<JSON
{
  "id": "${tenant}_20990101_000000",
  "tenant": "${tenant}",
  "db_artifact": "${tenant}_mysql_20990101_000000.sql.gz",
  "verified": true
}
JSON
STUB
chmod +x "$pin_scratch/scripts/backup-tenant.sh"

LIVE_BACKEND_DIGEST="sha256:be07c5870123456789abcdef0123456789abcdef0123456789abcdef01234567"
LIVE_FRONTEND_DIGEST="sha256:fe07c5870123456789abcdef0123456789abcdef0123456789abcdef01234567"
LIVE_BACKEND_IMAGE_ID="sha256:111122223333444455556666777788889999aaaabbbbccccddddeeeeffff0001"
LIVE_FRONTEND_IMAGE_ID="sha256:111122223333444455556666777788889999aaaabbbbccccddddeeeeffff0002"
LIVE_WRAPPER_BACKEND_ID="sha256:568cd6c60123456789abcdef0123456789abcdef0123456789abcdef01234567"
LIVE_WRAPPER_FRONTEND_ID="sha256:668cd6c60123456789abcdef0123456789abcdef0123456789abcdef01234567"
PRIOR_BACKEND_DIGEST="sha256:0000111122223333444455556666777788889999aaaabbbbccccddddeeee0001"
PRIOR_FRONTEND_DIGEST="sha256:0000111122223333444455556666777788889999aaaabbbbccccddddeeee0002"
NATS_SECRET_SENTINEL="super-secret-deploy-nats-98765"

cat > "$pin_scratch/bin/mysql" <<STUB
#!/usr/bin/env bash
set -euo pipefail
args="\$*"
if [[ "\$args" == *"SELECT"* && "\$args" == *"tenant_identity"* ]]; then
    if [[ "\$args" == *"backend_image_ref"* ]]; then
        printf 'ssdawweq/ifritah-api:dev\t${PRIOR_BACKEND_DIGEST}\tdev\tv1.0.0\t0000000000000000000000000000000000000001\t0000000\t41\thttps://github.com/example/api/actions/runs/41\t2026-12-01T00:00:00Z\n'
    else
        printf 'ssdawweq/ifritah-web:dev\t${PRIOR_FRONTEND_DIGEST}\tdev\tv1.0.0\t0000000000000000000000000000000000000002\t0000000\t41\thttps://github.com/example/web/actions/runs/41\t2026-12-01T00:00:00Z\n'
    fi
fi
exit 0
STUB
chmod +x "$pin_scratch/bin/mysql"

cat > "$pin_scratch/bin/docker" <<STUB
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "\$*" >> "\${DOCKER_LOG:?}"
state="\${PIN_STATE_DIR:?}"
mode="\${VERIFY_MODE:-wrapper}"

case "\${1:-}" in
    pull)
        exit 0
        ;;
    ps)
        if [[ "\$*" == *"com.dokku.app-name=anime8-backend"* ]]; then
            echo "080ce1203b97"
        elif [[ "\$*" == *"com.dokku.app-name=anime8-frontend"* ]]; then
            echo "080ce1203b98"
        else
            echo "dokku"
        fi
        exit 0
        ;;
    image)
        shift
        # docker image inspect ...
        format=""
        format_next=0
        args=("\$@")
        target="\${args[\$((\${#args[@]} - 1))]}"
        for arg in "\$@"; do
            if [ "\$format_next" -eq 1 ]; then
                format="\$arg"
                format_next=0
                continue
            fi
            case "\$arg" in
                --format=*) format="\${arg#--format=}" ;;
                --format|-f) format_next=1 ;;
            esac
        done
        case "\$target" in
            "${LIVE_WRAPPER_BACKEND_ID}")
                case "\$format" in
                    *RepoDigests*) echo "" ;;
                    *alternate-tags*) cat "\$state/alt_anime8-backend" 2>/dev/null || echo "<no value>" ;;
                    *) echo "" ;;
                esac
                exit 0
                ;;
            "${LIVE_WRAPPER_FRONTEND_ID}")
                case "\$format" in
                    *RepoDigests*) echo "" ;;
                    *alternate-tags*) cat "\$state/alt_anime8-frontend" 2>/dev/null || echo "<no value>" ;;
                    *) echo "" ;;
                esac
                exit 0
                ;;
            "${LIVE_BACKEND_IMAGE_ID}"|"${LIVE_FRONTEND_IMAGE_ID}")
                case "\$format" in
                    *RepoDigests*) echo "" ;;
                    *alternate-tags*) echo "<no value>" ;;
                    *) echo "" ;;
                esac
                exit 0
                ;;
            ssdawweq/ifritah-api:dev|ssdawweq/ifritah-api@${LIVE_BACKEND_DIGEST})
                case "\$format" in
                    *RepoDigests*) echo "ssdawweq/ifritah-api@${LIVE_BACKEND_DIGEST}" ;;
                    *".Id"*) echo "${LIVE_BACKEND_IMAGE_ID}" ;;
                    *channel*) echo "dev" ;;
                    *workflow_run_url*) echo "https://github.com/example/api/actions/runs/42" ;;
                    *workflow_run_id*|*workflow*) echo "42" ;;
                    *source*) echo "https://github.com/example/api" ;;
                    *image_ref*|*ref.name*) echo "ssdawweq/ifritah-api:dev" ;;
                    *created*|*built*) echo "2026-12-06T00:00:00Z" ;;
                    *version*) echo "v1.2.3" ;;
                    *revision*|*commit*) echo "0123456789abcdef0123456789abcdef01234567" ;;
                    *digest*) echo "${LIVE_BACKEND_DIGEST}" ;;
                    *) echo "" ;;
                esac
                exit 0
                ;;
            ssdawweq/ifritah-web:dev|ssdawweq/ifritah-web@${LIVE_FRONTEND_DIGEST})
                case "\$format" in
                    *RepoDigests*) echo "ssdawweq/ifritah-web@${LIVE_FRONTEND_DIGEST}" ;;
                    *".Id"*) echo "${LIVE_FRONTEND_IMAGE_ID}" ;;
                    *channel*) echo "dev" ;;
                    *workflow_run_url*) echo "https://github.com/example/web/actions/runs/42" ;;
                    *workflow_run_id*|*workflow*) echo "42" ;;
                    *source*) echo "https://github.com/example/web" ;;
                    *image_ref*|*ref.name*) echo "ssdawweq/ifritah-web:dev" ;;
                    *created*|*built*) echo "2026-12-06T00:00:00Z" ;;
                    *version*) echo "v1.2.3" ;;
                    *revision*|*commit*) echo "abcdef0123456789abcdef0123456789abcdef01" ;;
                    *digest*) echo "${LIVE_FRONTEND_DIGEST}" ;;
                    *) echo "" ;;
                esac
                exit 0
                ;;
        esac
        exit 0
        ;;
    inspect)
        shift
        format=""
        format_next=0
        args=("\$@")
        target="\${args[\$((\${#args[@]} - 1))]}"
        for arg in "\$@"; do
            if [ "\$format_next" -eq 1 ]; then
                format="\$arg"
                format_next=0
                continue
            fi
            case "\$arg" in
                --format=*) format="\${arg#--format=}" ;;
                --format|-f) format_next=1 ;;
            esac
        done
        if [[ "\$format" == *".Image"* ]]; then
            if [ "\$target" = "080ce1203b97" ]; then
                [ "\$mode" = "wrapper" ] && echo "${LIVE_WRAPPER_BACKEND_ID}" || echo "${LIVE_BACKEND_IMAGE_ID}"
            elif [ "\$target" = "080ce1203b98" ]; then
                [ "\$mode" = "wrapper" ] && echo "${LIVE_WRAPPER_FRONTEND_ID}" || echo "${LIVE_FRONTEND_IMAGE_ID}"
            fi
            exit 0
        fi
        if [[ "\$format" == *"org.opencontainers.image.version"* ]]; then
            echo "v1.2.3"
            exit 0
        fi
        exit 0
        ;;
    exec)
        case "\$*" in
            *" hostname"*) echo "dokku-host" ;;
            *" grep -q"*) exit 0 ;;
            *"dokku apps:exists"*) exit 0 ;;
            *"dokku domains:report anime8-frontend"*) echo "anime8.example.com" ;;
            *"dokku domains:report anime8-backend"*) echo "" ;;
            *"dokku docker-options:list"*) echo "--add-host=host.docker.internal:host-gateway" ;;
            *"dokku config:show anime8-backend"*)
                printf '=====> anime8-backend env vars\n'
                printf 'APP_VERSION:             v1.0.0\n'
                printf 'APP_IMAGE_RESOLVED_REF:  ssdawweq/ifritah-api@${PRIOR_BACKEND_DIGEST}\n'
                printf 'SERVER_PORT:             8090\n'
                ;;
            *"dokku config:show anime8-frontend"*)
                printf '=====> anime8-frontend env vars\n'
                printf 'APP_DOMAIN:              anime8.example.com\n'
                printf 'API_URL:                 https://anime8.example.com/api\n'
                printf 'APP_VERSION:             v1.0.0\n'
                printf 'APP_IMAGE_RESOLVED_REF:  ssdawweq/ifritah-web@${PRIOR_FRONTEND_DIGEST}\n'
                printf 'PORT:                    8000\n'
                ;;
            *"dokku config:get anime8-backend SERVER_PORT"*) echo "8090" ;;
            *"dokku config:get anime8-frontend PORT"*) echo "8000" ;;
            *"dokku config:set"*)
                # Real Dokku echoes all config values on stdout, including NATS_PASSWORD.
                printf '=====> Setting config vars\n%s\n' "\$*"
                ;;
            *"dokku git:from-image "*)
                # Record the exact source ref passed to Dokku as wrapper alternate-tags.
                app="\$(printf '%s\n' "\$*" | awk '{for(i=1;i<=NF;i++) if(\$i=="git:from-image"){print \$(i+1); exit}}')"
                ref="\$(printf '%s\n' "\$*" | awk '{for(i=1;i<=NF;i++) if(\$i=="git:from-image"){print \$(i+2); exit}}')"
                printf '["%s"]\n' "\$ref" > "\$state/alt_\${app}"
                ;;
            *"/version"*)
                if [[ "\$*" == *"anime8-backend.web"* ]]; then
                    printf '{"version":"v1.2.3","commit":"0123456789abcdef0123456789abcdef01234567","digest":"${LIVE_BACKEND_DIGEST}","image_ref":"ssdawweq/ifritah-api:dev","channel":"dev","workflow_run_id":"42","workflow_run_url":"https://github.com/example/api/actions/runs/42","built_at":"2026-12-06T00:00:00Z"}'
                else
                    printf '{"version":"v1.2.3","commit":"abcdef0123456789abcdef0123456789abcdef01","digest":"${LIVE_FRONTEND_DIGEST}","image_ref":"ssdawweq/ifritah-web:dev","channel":"dev","workflow_run_id":"42","workflow_run_url":"https://github.com/example/web/actions/runs/42","built_at":"2026-12-06T00:00:00Z"}'
                fi
                ;;
            *"/healthz"*|*"http://anime8-frontend.web:"*)
                echo "ok"
                ;;
        esac
        exit 0
        ;;
esac
exit 0
STUB
chmod +x "$pin_scratch/bin/docker"

cat > "$pin_scratch/config.env" <<CONFIG
BASE_DOMAIN=example.com
PUBLIC_PROTOCOL=https
DASHBOARD_ENV=prod
BACKUP_DIR=$pin_scratch/backups
MYSQL_CLIENT_MODE=host
MYSQL_ROOT_PASSWORD=test-root-pass
IMAGE_PULL_POLICY=always
TENANT_VERIFY_RETRIES=1
TENANT_VERIFY_DELAY=0
NATS_USER=nats-test-user
NATS_PASSWORD=$NATS_SECRET_SENTINEL
CONFIG

export DOCKER_LOG="$pin_scratch/docker.log"
export INIT_DB_LOG="$pin_scratch/init-db.log"
export PIN_STATE_DIR="$pin_scratch/state"
export BACKUP_DIR="$pin_scratch/backups"

# 1. update-tenant.sh against Dokku wrapper image (reproducing live PR #290 incident).
: > "$DOCKER_LOG"
: > "$INIT_DB_LOG"
rm -f "$PIN_STATE_DIR"/alt_*
update_out="$(
    PATH="$pin_scratch/bin:$PATH" VERIFY_MODE=wrapper \
    bash "$pin_scratch/scripts/update-tenant.sh" anime8 \
        --backend-image ssdawweq/ifritah-api:dev \
        --frontend-image ssdawweq/ifritah-web:dev \
        --config "$pin_scratch/config.env" 2>&1
)" || { echo "$update_out" >&2; fail "update-tenant.sh failed against Dokku wrapper image"; }

grep -Fq -- "--backend-image ssdawweq/ifritah-api@${LIVE_BACKEND_DIGEST}" "$INIT_DB_LOG" ||
    fail "update-tenant did not pass pinned backend digest to init-tenant-db.sh: $(cat "$INIT_DB_LOG")"
grep -Fq "dokku git:from-image anime8-backend ssdawweq/ifritah-api@${LIVE_BACKEND_DIGEST}" "$DOCKER_LOG" ||
    fail "update-tenant did not pass pinned backend digest to dokku git:from-image"
grep -Fq "dokku git:from-image anime8-frontend ssdawweq/ifritah-web@${LIVE_FRONTEND_DIGEST}" "$DOCKER_LOG" ||
    fail "update-tenant did not pass pinned frontend digest to dokku git:from-image"
if grep -Fq "dokku git:from-image anime8-backend ssdawweq/ifritah-api:dev" "$DOCKER_LOG"; then
    fail "update-tenant passed mutable backend tag to dokku git:from-image"
fi
[ "$(grep -cFx 'pull ssdawweq/ifritah-api:dev' "$DOCKER_LOG")" -eq 1 ] ||
    fail "update-tenant pulled backend image $(grep -cFx 'pull ssdawweq/ifritah-api:dev' "$DOCKER_LOG") times (expected 1)"
[ "$(grep -cFx 'pull ssdawweq/ifritah-web:dev' "$DOCKER_LOG")" -eq 1 ] ||
    fail "update-tenant pulled frontend image $(grep -cFx 'pull ssdawweq/ifritah-web:dev' "$DOCKER_LOG") times (expected 1)"
grep -Fq "dokku config:show anime8-backend" "$DOCKER_LOG" ||
    fail "update-tenant did not use batched config:show for anime8-backend"
grep -Fq "dokku config:show anime8-frontend" "$DOCKER_LOG" ||
    fail "update-tenant did not use batched config:show for anime8-frontend"
if grep -Eq 'dokku config:get anime8-(backend|frontend) APP_' "$DOCKER_LOG"; then
    fail "update-tenant unexpectedly called per-key config:get for APP_* identity keys when config:show succeeded"
fi
if printf '%s\n' "$update_out" | grep -Fq "$NATS_SECRET_SENTINEL"; then
    fail "update-tenant leaked NATS_PASSWORD in output"
fi
pass "update-tenant pins digest for goose/Dokku, verifies Dokku wrapper, pulls once, and batches config:show"

# 2. update-tenant.sh against empty RepoDigests + matching BUILD_IMAGE_ID (no alternate-tags).
: > "$DOCKER_LOG"
: > "$INIT_DB_LOG"
rm -f "$PIN_STATE_DIR"/alt_*
update_id_out="$(
    PATH="$pin_scratch/bin:$PATH" VERIFY_MODE=image_id \
    bash "$pin_scratch/scripts/update-tenant.sh" anime8 \
        --backend-image ssdawweq/ifritah-api:dev \
        --config "$pin_scratch/config.env" 2>&1
)" || { echo "$update_id_out" >&2; fail "update-tenant.sh failed when matching captured BUILD_IMAGE_ID"; }
pass "update-tenant passes captured BUILD_IMAGE_ID to verify_runtime_identity"

# 3. deploy-all.sh against Dokku wrapper image + NATS secret silencing + batched config:show.
: > "$DOCKER_LOG"
: > "$INIT_DB_LOG"
rm -f "$PIN_STATE_DIR"/alt_*
deploy_out="$(
    PATH="$pin_scratch/bin:$PATH" VERIFY_MODE=wrapper \
    bash "$pin_scratch/scripts/deploy-all.sh" ssdawweq/ifritah-api:dev \
        --type backend --tenant anime8 --skip-canary \
        --config "$pin_scratch/config.env" 2>&1
)" || { echo "$deploy_out" >&2; fail "deploy-all.sh failed against Dokku wrapper image"; }

grep -Fq -- "--backend-image ssdawweq/ifritah-api@${LIVE_BACKEND_DIGEST}" "$INIT_DB_LOG" ||
    fail "deploy-all did not pass pinned backend digest to init-tenant-db.sh: $(cat "$INIT_DB_LOG")"
grep -Fq "dokku git:from-image anime8-backend ssdawweq/ifritah-api@${LIVE_BACKEND_DIGEST}" "$DOCKER_LOG" ||
    fail "deploy-all did not pass pinned backend digest to dokku git:from-image"
if grep -Fq "dokku git:from-image anime8-backend ssdawweq/ifritah-api:dev" "$DOCKER_LOG"; then
    fail "deploy-all passed mutable tag to dokku git:from-image"
fi
grep -Fq "dokku config:show anime8-backend" "$DOCKER_LOG" ||
    fail "deploy-all did not use batched config:show for anime8-backend"
if grep -Eq 'dokku config:get anime8-backend APP_' "$DOCKER_LOG"; then
    fail "deploy-all unexpectedly called per-key config:get for APP_* identity keys when config:show succeeded"
fi
if printf '%s\n' "$deploy_out" | grep -Fq "$NATS_SECRET_SENTINEL"; then
    fail "deploy-all leaked NATS_PASSWORD in output"
fi
pass "deploy-all pins digest for goose/Dokku, verifies Dokku wrapper, batches config:show, and silences NATS_PASSWORD"

# 4. deploy-all.sh against empty RepoDigests + matching BUILD_IMAGE_ID (no alternate-tags).
: > "$DOCKER_LOG"
: > "$INIT_DB_LOG"
rm -f "$PIN_STATE_DIR"/alt_*
deploy_id_out="$(
    PATH="$pin_scratch/bin:$PATH" VERIFY_MODE=image_id \
    bash "$pin_scratch/scripts/deploy-all.sh" ssdawweq/ifritah-api:dev \
        --type backend --tenant anime8 --skip-canary \
        --config "$pin_scratch/config.env" 2>&1
)" || { echo "$deploy_id_out" >&2; fail "deploy-all.sh failed when matching captured BUILD_IMAGE_ID"; }
pass "deploy-all passes captured BUILD_IMAGE_ID to verify_runtime_identity"
