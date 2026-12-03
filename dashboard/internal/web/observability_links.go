package web

import (
	"encoding/base64"
	"fmt"
	"net/url"
	"regexp"
	"strings"

	"github.com/abdul-mohsen/deployment/dashboard/internal/config"
)

var obsTenantPattern = regexp.MustCompile(`^[a-z0-9][a-z0-9-]{0,62}$`)

// ObservabilityLinks holds pre-validated external admin links to OpenObserve
// and Dozzle. Unconfigured or invalid URLs remain empty so templates omit them.
type ObservabilityLinks struct {
	LogsURL             string
	ErrorsURL           string
	DozzleURL           string
	TenantLogsURL       string
	TenantErrorsURL     string
	TenantSlowTracesURL string
	TenantDozzleURL     string
}

func fleetObservabilityLinks(cfg config.Config) ObservabilityLinks {
	var links ObservabilityLinks
	if obsBase, err := config.NormalizeExternalUIURL(cfg.ObservabilityUIURL); err == nil && obsBase != "" {
		links.LogsURL = openObserveExplorerURL(obsBase, "logs", "ifritah_logs_v1", "1h", "")
		errorsSQL := `SELECT * FROM "ifritah_logs_v1" WHERE status_class = '5xx' OR severity IN ('error', 'fatal') ORDER BY _timestamp DESC LIMIT 200`
		links.ErrorsURL = openObserveExplorerURL(obsBase, "logs", "ifritah_logs_v1", "1h", errorsSQL)
	}
	if dozzleBase, err := config.NormalizeExternalUIURL(cfg.DozzleUIURL); err == nil && dozzleBase != "" {
		links.DozzleURL = dozzleBase + "/"
	}
	return links
}

func tenantObservabilityLinks(cfg config.Config, tenant string) ObservabilityLinks {
	tenant = strings.ToLower(strings.TrimSpace(tenant))
	if !obsTenantPattern.MatchString(tenant) {
		return ObservabilityLinks{}
	}
	var links ObservabilityLinks
	if obsBase, err := config.NormalizeExternalUIURL(cfg.ObservabilityUIURL); err == nil && obsBase != "" {
		tenantLogsSQL := fmt.Sprintf(`SELECT * FROM "ifritah_logs_v1" WHERE tenant_id = '%s' ORDER BY _timestamp DESC LIMIT 200`, tenant)
		tenantErrorsSQL := fmt.Sprintf(`SELECT * FROM "ifritah_logs_v1" WHERE tenant_id = '%s' AND (status_class = '5xx' OR severity IN ('error', 'fatal')) ORDER BY _timestamp DESC LIMIT 200`, tenant)
		slowTracesSQL := `SELECT * FROM "ifritah_traces_v1" WHERE duration_ms >= 500 ORDER BY duration_ms DESC LIMIT 200`
		links.TenantLogsURL = openObserveExplorerURL(obsBase, "logs", "ifritah_logs_v1", "1h", tenantLogsSQL)
		links.TenantErrorsURL = openObserveExplorerURL(obsBase, "logs", "ifritah_logs_v1", "1h", tenantErrorsSQL)
		// OpenObserve v1.0.3 executes full SQL statements (sql_mode=true) for
		// traces streams via /web/logs?stream_type=traces, not /web/traces.
		links.TenantSlowTracesURL = openObserveExplorerURL(obsBase, "traces", "ifritah_traces_v1", "1h", slowTracesSQL)
	}
	if dozzleBase, err := config.NormalizeExternalUIURL(cfg.DozzleUIURL); err == nil && dozzleBase != "" {
		params := url.Values{}
		params.Set("name", fmt.Sprintf("%s-backend.web.1,%s-frontend.web.1", tenant, tenant))
		links.TenantDozzleURL = dozzleBase + "/show?" + params.Encode()
	}
	return links
}

func openObserveExplorerURL(baseURL, streamType, stream, period, sqlQuery string) string {
	params := url.Values{}
	params.Set("org_identifier", "default")
	params.Set("period", period)
	params.Set("stream", stream)
	params.Set("stream_type", streamType)
	if sqlQuery != "" {
		params.Set("sql_mode", "true")
		params.Set("query", base64.StdEncoding.EncodeToString([]byte(sqlQuery)))
	}
	return baseURL + "/web/logs?" + params.Encode()
}
