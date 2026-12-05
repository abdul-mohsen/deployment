#!/usr/bin/env bash
set -euo pipefail

REPO_DIR="${REPO_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
cd "$REPO_DIR"

pass() { echo "PASS: $*"; }
fail() { echo "FAIL: $*"; exit 1; }

alloy="dashboard/observability/openobserve/config.alloy"
gateway="dashboard/observability/openobserve-gateway/main.go"
resource="dashboard/observability/resource-exporter/main.go"
docker_filter="dashboard/observability/openobserve-docker-api-filter/nginx.conf"
compose="dashboard/docker-compose.openobserve.yml"
gateway_dockerfile="dashboard/observability/openobserve-gateway/Dockerfile"
resource_dockerfile="dashboard/observability/resource-exporter/Dockerfile"

for file in "$alloy" "$gateway" "$resource" "$docker_filter" "$compose" "$gateway_dockerfile" "$resource_dockerfile"; do
    [ -f "$file" ] || fail "missing OpenObserve pipeline file: $file"
done
pass "OpenObserve pipeline files are present"

for source in dashboard backend frontend platform; do
    grep -Fq "loki.source.docker \"${source}\"" "$alloy" \
        || fail "Docker log source is missing for ${source}"
    grep -Fq "discovery.relabel.${source}_allowlist.output" "$alloy" \
        || fail "Docker source is not connected to the ${source} allow-list"
done
grep -Fq 'ifritah-zatca-daemon' "$alloy" \
    || fail "platform log discovery is missing zatca-daemon"
grep -Fq 'ifritah-nats' "$alloy" \
    || fail "platform log discovery is missing nats"
grep -Fq 'ifritah-dokku' "$alloy" \
    || fail "platform log discovery is missing dokku"
grep -Fq 'local.file_match "nginx_logs"' "$alloy" \
    || fail "Nginx file_match collector is missing"
grep -Fq 'loki.source.file "nginx"' "$alloy" \
    || fail "Nginx log source is missing"
[ -f "dashboard/observability/openobserve/nginx-json-logging.conf.example" ] \
    || fail "Nginx JSON log format example snippet is missing"
grep -Fq 'OBS_NGINX_LOG_DIR' "$compose" \
    || fail "opt-in Nginx log directory mount is missing"
grep -Fq 'ifritah_container_oom_kills_total' "$resource" \
    || fail "resource exporter OOM kill counter is missing"
grep -Fq 'ifritah_container_nonzero_exits_total' "$resource" \
    || fail "resource exporter non-zero exit counter is missing"
grep -Fq '[REDACTED_JWT]' "$alloy" \
    || fail "Alloy JWT redaction stage is missing"
if [ "$(grep -Fc 'expression = "(eyJ[A-Za-z0-9_-]{8,}\\.eyJ[A-Za-z0-9_-]{8,}\\.[A-Za-z0-9_-]{8,})"' "$alloy")" -lt 5 ]; then
    fail "Alloy JWT stage.replace regex must use a capturing group in all 5 loki.process pipelines"
fi
if grep -Fq 'stage.docker' "$alloy"; then
    fail "loki.process pipelines must not use stage.docker on raw docker/file lines"
fi
if grep -Eq 'source[[:space:]]*=[[:space:]]*"output"' "$alloy"; then
    fail "loki.process stages must parse e.Line directly rather than unset output key"
fi
grep -Fq 'replace_all_patterns' "$alloy" \
    || fail "OTLP span secret redaction is missing"
grep -Fq 'prometheus.scrape "zatca_daemon"' "$alloy" \
    || fail "ZATCA daemon /metrics scrape is missing"
for label_key in consumer_name command event_name status endpoint status_code; do
    grep -Fq "\"${label_key}\"" "$alloy" \
        || fail "Alloy metric datapoint keep_keys missing required label: ${label_key}"
done
grep -Fq 'sample_limit    = 8192' "$alloy" \
    || fail "MySQL scrape sample_limit is not raised for multi-tenant deployments"
grep -Fq -- '--no-collect.global_variables' "$compose" \
    || fail "mysql-exporter does not disable high-cardinality global_variables collector"
grep -Fq -- '--no-collect.slave_status' "$compose" \
    || fail "mysql-exporter does not disable unused slave_status collector"
grep -Fq -- '--no-collect.perf_schema.tablelocks' "$compose" \
    || fail "mysql-exporter does not disable tablelocks collector"
python3 - "$alloy" <<'PY'
import re, sys
from pathlib import Path

text = Path(sys.argv[1]).read_text(encoding="utf-8")
ti = re.search(r'otelcol\.processor\.transform "tenant_identity"\s*\{(.*?)\n\}', text, re.S)
assert ti and 'delete_key(attributes, "tenant_id")' in ti.group(1), "tenant_identity must strip untrusted tenant_id"
san = re.search(r'otelcol\.processor\.transform "sanitize"\s*\{(.*?)\n\}', text, re.S)
assert san, "missing sanitize transform"
san_body = san.group(1)
assert 'delete_key(attributes, "tenant_id")' not in san_body, "sanitize must not strip trusted Docker tenant_id"
parse_idx = san_body.index('merge_maps(attributes, ParseJSON(body), "upsert")')
trunc_idx = san_body.index('Len(body) > 4000')
assert parse_idx < trunc_idx, "ParseJSON(body) must run before body truncation"
log_ctx = re.search(r'log_statements\s*\{\s*context\s*=\s*"log"(.*?)\n\t\}', san_body, re.S)
assert log_ctx, "missing sanitize log_statements context=log"
log_ctx_body = log_ctx.group(1)
assert 'set(attributes["service_name"], resource.attributes["service.name"]) where resource.attributes["service.name"] != nil' not in log_ctx_body, \
    "sanitize log context must not unconditionally overwrite extracted Loki service_name with otel-collector"
assert 'set(attributes["service_name"], "ifritah-tenant") where resource.attributes["service.name"] == "ifritah-tenant"' in log_ctx_body, \
    "sanitize must still enforce ifritah-tenant on tenant OTLP logs"
assert '(attributes["service_name"] == nil or attributes["service_name"] == "" or attributes["service_name"] == "unknown") and resource.attributes["service.name"] != nil' in log_ctx_body, \
    "sanitize must only fall back to resource service.name when log service_name is unset or unknown"
assert 'set(resource.attributes["service.name"], attributes["service_name"])' in log_ctx_body, \
    "sanitize must promote real extracted service_name over default otel-collector resource service.name"

for span_attr in ("actor_id", "user_role", "branch_id", "erp_doc_type", "erp_doc_id", "pos_id", "bill_request_id", "db_name"):
    assert f'"{span_attr}"' in san_body, f"sanitize trace/log keep_keys missing {span_attr}"
for span_map in (
    'set(attributes["actor_id"], attributes["enduser.id"])',
    'set(attributes["user_role"], attributes["user.role"])',
    'set(attributes["branch_id"], attributes["branch.id"])',
    'set(attributes["erp_doc_type"], attributes["erp.doc_type"])',
    'set(attributes["erp_doc_id"], attributes["erp.doc_id"])',
    'set(attributes["pos_id"], attributes["pos.id"])',
    'set(attributes["db_name"], attributes["db.name"])',
):
    assert span_map in san_body, f"sanitize trace span mapping missing: {span_map}"

for pipe_name in ("backend", "frontend", "dashboard", "platform"):
    pipe = re.search(rf'loki\.process "{pipe_name}"\s*\{{(.*?)\n\}}', text, re.S)
    assert pipe, f"missing loki.process {pipe_name}"
    pbody = pipe.group(1)
    for field in ("user_role", "branch_id", "erp_doc_type", "erp_doc_id"):
        assert f'"{field}":' in pbody, f"loki.process {pipe_name} canonical_json missing {field}"
    if pipe_name == "platform":
        assert 'actor_id_input' in pbody and 'user_id_input' in pbody, "platform pipeline must extract actor_id/user_id"
        assert '"actor_id":{{ if .actor_valid }}' in pbody, "platform canonical_json must emit actor_id"

drop_matches = re.findall(r'stage\.drop\s*\{\s*expression\s*=\s*"((?:\\.|[^"\\])+)"\s*drop_counter_reason\s*=\s*"forbidden_secret_key"', text)
assert len(drop_matches) == 5, f"expected 5 forbidden_secret_key rules, got {len(drop_matches)}"
filter_matches = re.findall(r'otelcol\.processor\.filter "(?:tenant_)?unsafe"\s*\{.*?IsString\(body\) and IsMatch\(body, "((?:\\.|[^"\\])+)"\)', text, re.S)
assert len(filter_matches) == 2, f"expected 2 unsafe/tenant_unsafe log filter rules, got {len(filter_matches)}"
for raw_expr in drop_matches + filter_matches:
    unescaped = raw_expr.replace('\\"', '"').replace('\\\\', '\\').replace('[[:space:]]', r'\s')
    pat = re.compile(unescaped)
    for secret_line in (
        '{"authorization": "Bearer abc"}',
        '{"cookie": "sid=123"}',
        '{"auth_cookie": "sid=123"}',
        '{"credential": "abc"}',
        '{"db_credential": "abc"}',
        '{"password": "abc"}',
        '{"db_password": "abc"}',
        'NATS_PASSWORD=abc',
        'ZATCA_DB_PASSWORD=abc',
        '{"secret": "abc"}',
        '{"client_secret": "abc"}',
        '{"private_key": "abc"}',
        '{"rsa_private_key": "abc"}',
        '{"x_api_key": "abc"}',
        '{"oauth_access_token": "abc"}',
        '{"user_refresh_token": "abc"}',
        '{"otp": "123456"}',
        '{"user_otp": "123456"}',
    ):
        assert pat.search(secret_line), f"secret drop/filter failed to block: {secret_line}"
    for normal_line in (
        '{"msg":"db.error","err":"sql: no rows in result set"}',
        '{"msg":"http.request.completed","query":"select","body":"ok","payload":"v1","statement":"s1","session_id":"s-1","token_count":3}',
    ):
        assert not pat.search(normal_line), f"secret drop/filter falsely dropped normal log: {normal_line}"

assert 'replace_pattern(body, "(?i)(password|passwd|secret|credential|private_key|api_key|access_token|refresh_token|otp|cookie|authorization)' in san_body, \
    "sanitize body redaction must cover compound secret keys"

for m in re.finditer(r'\{(\d+)(?:,(\d+))?\}', text):
    hi = int(m.group(2) or m.group(1))
    assert hi <= 1000, f"Go RE2 rejects repeat count > 1000 in config.alloy: {m.group(0)}"
PY
if grep -Fq 'drop  = true' "$alloy"; then
    fail "Alloy loki.process limit stage drops application/error logs"
fi
grep -Fq 'com_ifritah_observability' "$alloy" \
    || fail "dashboard label allow-list is missing"
if [ "$(grep -Fc 'values = ["com.dokku.app-name"]' "$alloy")" -lt 2 ]; then
    fail "Dokku app-label discovery filters are missing"
fi
grep -Fq 'source_labels = ["__meta_docker_container_label_com_dokku_app_name"]' "$alloy" \
    || fail "Dokku app-label relabel source is missing"
grep -Fq 'regex         = "^[a-z0-9][a-z0-9-]{0,61}-backend$"' "$alloy" \
    || fail "backend app-label allow-list is missing"
grep -Fq 'regex         = "^[a-z0-9][a-z0-9-]{0,61}-frontend$"' "$alloy" \
    || fail "frontend app-label allow-list is missing"
grep -Fq 'com_dokku_process_type' "$alloy" \
    || fail "Dokku web process allow-list is missing"
if [ "$(grep -c 'target_label  = "tenant_id"' "$alloy")" -lt 2 ]; then
    fail "tenant identity is not derived from backend/frontend app labels"
fi
if [ "$(grep -c 'template = `{{ .tenant_id | default .tenant_input }}`' "$alloy")" -lt 2 ]; then
    fail "backend/frontend log pipelines do not use trusted container tenant identity"
fi
if [ "$(grep -c 'stage.label_drop' "$alloy")" -lt 2 ]; then
    fail "tenant identity remains exposed as a stream label"
fi
grep -Fq 'container_role' "$resource" \
    || fail "resource exporter role aggregation is missing"
grep -Fq 'tenantContainerPattern' "$resource" \
    || fail "resource exporter tenant naming allow-list is missing"
if grep -Eq 'container_id|container_name|tenant_id|request_id|trace_id|span_id|resource_id' "$resource"; then
    fail "resource exporter source contains a forbidden high-cardinality metric label"
fi
pass "Docker log and resource sources are explicitly allow-listed"

grep -Fq 'longer_than         = "64KB"' "$alloy" \
    || fail "Docker log size limit is missing"
grep -Fq 'forbidden_secret_key' "$alloy" \
    || fail "Docker secret-key drop rule is missing"
grep -Fq 'stage.luhn' "$alloy" \
    || fail "Docker Luhn redaction stage is missing"
grep -Fq 'Len(body) > 65536' "$alloy" \
    || fail "OTLP body size limit is missing"
grep -Fq 'delete_matching_keys' "$alloy" \
    || fail "OTLP attribute deny-list is missing"
grep -Fq 'keep_keys(attributes' "$alloy" \
    || fail "OTLP attribute allow-list is missing"
grep -Fq 'otelcol.auth.basic "tenant"' "$alloy" \
    || fail "shared OTLP receiver does not require deployment authentication"
grep -Fq 'password = sys.env("OPENOBSERVE_TENANT_OTLP_TOKEN")' "$alloy" \
    || fail "shared OTLP receiver token is not deployment-provided"
grep -Fq 'auth                  = otelcol.auth.basic.tenant.handler' "$alloy" \
    || fail "OTLP HTTP receiver is not protected by the deployment token"
grep -Fq 'set(attributes["service.name"], "ifritah-tenant")' "$alloy" \
    || fail "shared OTLP receiver does not overwrite caller service identity"
grep -Fq 'metrics = [otelcol.processor.memory_limiter.tenant.input]' "$alloy" \
    || fail "tenant OTLP metrics are not isolated from internal scrapes"
grep -Fq 'logs    = [otelcol.processor.memory_limiter.tenant.input]' "$alloy" \
    || fail "tenant OTLP logs are not isolated from internal scrapes"
grep -Fq 'traces  = [otelcol.processor.memory_limiter.tenant.input]' "$alloy" \
    || fail "tenant OTLP traces are not isolated from internal scrapes"
grep -Fq 'logs = [otelcol.processor.memory_limiter.main.input]' "$alloy" \
    || fail "Docker logs are not routed through the internal pipeline"
if [ "$(grep -Fc 'metrics = [otelcol.processor.memory_limiter.main.input]' "$alloy")" -lt 2 ]; then
    fail "internal resource and application scrapes are not routed through the internal pipeline"
fi
grep -Fq 'otelcol.processor.transform "tenant_identity"' "$alloy" \
    || fail "tenant OTLP identity processor is missing"
grep -Fq 'set(attributes["service_name"], "ifritah-tenant")' "$alloy" \
    || fail "tenant metric service identity is not bounded"
grep -Fq 'set(attributes["service.name"], attributes["service_name"])' "$alloy" \
    || fail "internal service attribution is not retained from trusted metadata"
if grep -Fq 'set(attributes["service.name"], "ifritah-tenant") where not IsMatch' "$alloy"; then
    fail "shared sanitizer still allows a caller-selected service allow-list"
fi
if grep -Fq 'set(attributes["tenant_id"], attributes["tenant.id"])' "$alloy"; then
    fail "shared OTLP receiver trusts caller-supplied tenant.id"
fi
grep -Fq 'timestamp_input              = "time"' "$alloy" \
    || fail "slog time field is not mapped into canonical event time"
grep -Fq 'message_input                = "msg"' "$alloy" \
    || fail "slog msg field is not mapped into canonical event type"
grep -Fq 'status_input                 = "status"' "$alloy" \
    || fail "slog status field is not mapped into canonical status code"
grep -Fq 'source   = "outcome_candidate"' "$alloy" \
    || fail "status-derived outcome mapping is missing"
grep -Fq 'set(attributes["method"], attributes["http.request.method"])' "$alloy" \
    || fail "native trace method is not mapped to canonical method"
grep -Fq 'set(attributes["route"], attributes["http.route"])' "$alloy" \
    || fail "native trace route is not mapped to canonical route"
grep -Fq 'set(attributes["status_code"], attributes["http.response.status_code"])' "$alloy" \
    || fail "native trace status is not mapped to canonical status code"
grep -Fq 'set(attributes["duration_ms"], (end_time_unix_nano - start_time_unix_nano) / 1000000)' "$alloy" \
    || fail "native trace duration is not converted from span timestamps"
pass "producer field mapping and trace canonicalization are configured"
pass "redaction, size, and attribute allow-lists are configured"

grep -Fq 'QUEUE_MAX_BYTES' "$gateway" \
    || fail "gateway queue cap is missing"
grep -Eq 'max_elapsed_time[[:space:]]*=[[:space:]]*"30s"' "$alloy" \
    || fail "collector retry bound is missing"
grep -Fq 'send_batch_max_size = 128' "$alloy" \
    || fail "collector batch bound is missing"
grep -Fq 'ifritah_gateway_queue_bytes' "$gateway" \
    || fail "gateway queue health metric is missing"
grep -Fq 'ifritah_gateway_auth_blocked' "$gateway" \
    || fail "gateway authentication health metric is missing"
grep -Fq 'forwardPath' "$gateway" \
    || fail "gateway health-stream forwarding mapping is missing"
grep -Fq 'forward_to = [otelcol.receiver.prometheus.health.receiver]' "$alloy" \
    || fail "collector health does not use the dedicated receiver"
grep -Fq 'otelcol.processor.batch "health"' "$alloy" \
    || fail "collector health does not use the dedicated batch"
grep -Fq 'metrics_endpoint = "http://openobserve-gateway:4318/v1/health"' "$alloy" \
    || fail "collector health does not use the dedicated exporter"
if grep -Fq 'health_direct' "$alloy"; then
    fail "obsolete collector health receiver remains"
fi
grep -Fq 'OPENOBSERVE_USERNAME: ${ZO_ROOT_USER_EMAIL:?set ZO_ROOT_USER_EMAIL in observability/openobserve.env}' "$compose" \
    || fail "gateway does not receive an explicit OpenObserve username"
grep -Fq 'OPENOBSERVE_PASSWORD: ${ZO_ROOT_USER_PASSWORD:?set ZO_ROOT_USER_PASSWORD in observability/openobserve.env}' "$compose" \
    || fail "gateway does not receive an explicit OpenObserve password"
if grep -Eq 'ZO_ROOT_USER_(EMAIL|PASSWORD)' "$gateway"; then
    fail "gateway source falls back to root credential environment names"
fi
if sed -n '/^  openobserve-gateway:/,/^  [a-z0-9-]*:/p' "$compose" | grep -Fq 'env_file:'; then
    fail "gateway receives the full operator env file"
fi
pass "bounded queues, retries, and pipeline health signals are configured"

grep -Fq 'containers/json' "$docker_filter" \
    || fail "filtered Docker API does not allow discovery"
grep -Fq 'containers/[A-Za-z0-9_.-]+/logs' "$docker_filter" \
    || fail "filtered Docker API does not allow logs"
grep -Fq 'containers/[A-Za-z0-9_.-]+/(?:json|stats)' "$docker_filter" \
    || fail "filtered Docker API does not allow inspect/stats"
grep -Fq '_ping|version|info' "$docker_filter" \
    || fail "filtered Docker API does not allow read-only info for Dozzle"
grep -Fq 'events$' "$docker_filter" \
    || fail "filtered Docker API does not allow read-only container events"
grep -Fq 'networks(?:/[A-Za-z0-9_.-]+)?' "$docker_filter" \
    || fail "filtered Docker API does not allow read-only network discovery"
grep -Fq 'if ($request_method != GET)' "$docker_filter" \
    || fail "filtered Docker API is not read-only"
grep -Fq 'NETWORKS: "1"' "$compose" \
    || fail "Docker socket proxy does not allow read-only network discovery"
grep -Fq 'EVENTS: "1"' "$compose" \
    || fail "Docker socket proxy does not allow read-only container events"
grep -Fq 'INFO: "1"' "$compose" \
    || fail "Docker socket proxy does not allow read-only engine info"
grep -Fq 'POST: "0"' "$compose" \
    || fail "Docker socket proxy must keep POST disabled"
grep -Fq 'prometheus.scrape "nats_jetstream"' "$alloy" \
    || fail "NATS JetStream metrics scrape is missing"
grep -Fq 'prometheus.scrape "mysql_perf_schema"' "$alloy" \
    || fail "MySQL performance_schema metrics scrape is missing"
grep -Fq 'docker.sock:/var/run/docker.sock:ro' "$compose" \
    || fail "Docker socket is not mounted read-only at the proxy boundary"
grep -Fq 'The image entrypoint generates HAProxy config' "$compose" \
    || fail "Docker socket proxy writable config boundary is undocumented"
grep -Fq 'openobserve-gateway:4318/v1/logs' "$alloy" \
    || fail "logs do not use the single gateway egress"
grep -Fq 'openobserve-gateway:4318/v1/metrics' "$alloy" \
    || fail "metrics do not use the single gateway egress"
grep -Fq 'openobserve-gateway:4318/v1/traces' "$alloy" \
    || fail "traces do not use the single gateway egress"
grep -Fq 'prometheus.scrape "backend_http"' "$alloy" \
    || fail "backend HTTP metrics are not scraped"
grep -Fq 'forward_to = [otelcol.receiver.prometheus.application.receiver]' "$alloy" \
    || fail "backend metrics do not feed the OTel Prometheus receiver directly"
grep -Fq 'prometheus.scrape "container_resources"' "$alloy" \
    || fail "container resource metrics are not scraped"
grep -Fq 'forward_to = [otelcol.receiver.prometheus.direct.receiver]' "$alloy" \
    || fail "resource metrics do not feed the OTel Prometheus receiver directly"
if grep -Fq 'prometheus.relabel "container_resources"' "$alloy"; then
    fail "resource metrics still use the incompatible relabel-to-OTel fan-in path"
fi
for source in backend resource health; do
    grep -Fq "otelcol.processor.filter \"${source}_metrics\"" "$alloy" \
        || fail "exact ${source} metric-family filter is missing"
done
if [ "$(grep -c 'error_mode = "propagate"' "$alloy")" -lt 3 ]; then
    fail "metric-family filters do not fail closed on evaluation errors"
fi
grep -Fq 'metrics = [otelcol.processor.filter.backend_metrics.input]' "$alloy" \
    || fail "backend receiver is not connected to its metric-family filter"
grep -Fq 'metrics = [otelcol.processor.filter.resource_metrics.input]' "$alloy" \
    || fail "resource receiver is not connected to its metric-family filter"
grep -Fq 'metrics = [otelcol.processor.filter.health_metrics.input]' "$alloy" \
    || fail "health receiver is not connected to its metric-family filter"
grep -Fq 'not IsMatch(name, "^(ifritah_http_requests_total|' "$alloy" \
    || fail "backend metric-family filter is not exact"
grep -Fq 'not IsMatch(name, "^(node_cpu_seconds_total|' "$alloy" \
    || fail "resource metric-family filter is not exact"
grep -Fq 'not IsMatch(name, "^(alloy_build_info|' "$alloy" \
    || fail "health metric-family filter is not exact"
if grep -Fq 'allowed_name_prefixes' "$alloy"; then
    fail "pipeline still contains broad metric-family prefix policy"
fi
grep -Fq 'type        = "Bearer"' "$alloy" \
    || fail "backend metrics scrape is not authenticated"
grep -Fq 'OPENOBSERVE_TENANT_OTLP_TOKEN: ${OPENOBSERVE_TENANT_OTLP_TOKEN:?set OPENOBSERVE_TENANT_OTLP_TOKEN in observability/openobserve.env}' "$compose" \
    || fail "Alloy token is not sourced from a protected operator environment"
grep -Fq 'ZO_ROOT_USER_PASSWORD: ${ZO_ROOT_USER_PASSWORD:?set ZO_ROOT_USER_PASSWORD in observability/openobserve.env}' "$compose" \
    || fail "Alloy OpenObserve exporter password is not sourced from a protected operator environment"
grep -Fq 'cap_add: [CHOWN, SETGID, SETUID]' "$compose" \
    || fail "Nginx filter lacks the least privilege needed to initialize its cache"
grep -Fq 'name: ifritah-observability-openobserve-core' "$compose" \
    || fail "core network is not declared"
grep -Fq 'name: ifritah-observability-openobserve-ingest' "$compose" \
    || fail "ingest network is not declared"
grep -Fq 'name: ifritah-observability-openobserve-ui' "$compose" \
    || fail "UI publish network is not declared"
grep -Fq './observability/openobserve-ui/nginx.conf:/etc/nginx/nginx.conf:ro' "$compose" \
    || fail "OpenObserve UI edge configuration is not mounted read-only"
grep -Fq 'networks: [openobserve-core, openobserve-ingest]' "$compose" \
    || fail "Alloy is not the only core/ingest bridge"
if grep -Fq 'openobserve:5080' "$alloy"; then
    fail "Alloy has a direct OpenObserve egress"
fi
for image in \
    'tecnativa/docker-socket-proxy:0.1.2@sha256:' \
    'nginx:1.27.1-alpine@sha256:' \
    'amir20/dozzle:v11.6.0@sha256:' \
    'grafana/alloy:v1.19.2@sha256:' \
    'quay.io/prometheus/node-exporter:v1.8.2@sha256:' \
    'natsio/prometheus-nats-exporter:0.20.3@sha256:' \
    'prom/mysqld-exporter:v0.21.0@sha256:'; do
    grep -Fq "image: ${image}" "$compose" \
        || fail "OpenObserve image is not pinned immutably: ${image}"
done
for dockerfile in "$gateway_dockerfile" "$resource_dockerfile"; do
    grep -Fq 'golang:1.23.4-alpine@sha256:' "$dockerfile" \
        || fail "custom OpenObserve image builder is not pinned: ${dockerfile}"
done
grep -Fq 'COPY --from=builder --chown=65532:65532 /queue /var/lib/openobserve-gateway' "$gateway_dockerfile" \
    || fail "gateway queue volume does not have a non-root writable seed directory"
if grep -Eiq 'image:.*:latest([[:space:]]|$)' "$compose"; then
    fail "OpenObserve profile uses an unpinned latest image"
fi
pass "Docker API and single-egress boundaries are enforced"

echo
echo "ALL OPENOBSERVE PIPELINE TESTS PASSED"
