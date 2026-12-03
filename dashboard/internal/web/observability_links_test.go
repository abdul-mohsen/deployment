package web

import (
	"bytes"
	"encoding/base64"
	"html/template"
	"net/url"
	"strings"
	"testing"
	"time"

	"github.com/abdul-mohsen/deployment/dashboard/internal/config"
)

func TestFleetIndexOmitsObservabilityLinksWhenUnset(t *testing.T) {
	body := executeIndexForTest(t, newFleetNavigationTestServer(t, nil))
	for _, absent := range []string{
		"Logs &amp; Traces",
		"Errors / 5xx",
		"Live Logs",
	} {
		if strings.Contains(body, absent) {
			t.Fatalf("fleet index rendered %q when observability URLs were unset", absent)
		}
	}
}

func TestFleetIndexRendersExternalObservabilityLinksWhenConfigured(t *testing.T) {
	s := newFleetNavigationTestServer(t, nil)
	s.cfg.ObservabilityUIURL = "https://obs.internal.example.com/"
	s.cfg.DozzleUIURL = "https://dozzle.internal.example.com/"

	body := executeIndexForTest(t, s)
	for _, want := range []string{
		`target="_blank" rel="noopener noreferrer"`,
		"Logs &amp; Traces ↗",
		"Errors / 5xx ↗",
		"Live Logs ↗",
		"https://obs.internal.example.com/web/logs?",
		"https://dozzle.internal.example.com/",
	} {
		if !strings.Contains(body, want) {
			t.Errorf("fleet index missing %q when observability URLs are configured", want)
		}
	}
}

func TestObservabilityLinksRejectUnsafeSchemesDefenseInDepth(t *testing.T) {
	cfg := config.Config{
		ObservabilityUIURL: "javascript:alert(1)",
		DozzleUIURL:        "data:text/html,<script>",
	}
	fleet := fleetObservabilityLinks(cfg)
	if fleet != (ObservabilityLinks{}) {
		t.Fatalf("fleet links should be empty for invalid schemes, got %+v", fleet)
	}
	tenant := tenantObservabilityLinks(cfg, "acme")
	if tenant != (ObservabilityLinks{}) {
		t.Fatalf("tenant links should be empty for invalid schemes, got %+v", tenant)
	}
}

func TestTenantObservabilityLinksPreFilterTenantAndRejectInvalidNames(t *testing.T) {
	cfg := config.Config{
		ObservabilityUIURL: "https://obs.example.com/oo/",
		DozzleUIURL:        "http://127.0.0.1:8089/",
	}
	if bad := tenantObservabilityLinks(cfg, "acme'; DROP TABLE--"); bad != (ObservabilityLinks{}) {
		t.Fatalf("invalid tenant name produced links: %+v", bad)
	}

	links := tenantObservabilityLinks(cfg, "dev-acme")
	if !strings.HasPrefix(links.TenantLogsURL, "https://obs.example.com/oo/web/logs?") {
		t.Fatalf("TenantLogsURL = %q", links.TenantLogsURL)
	}
	parsedLogs, err := url.Parse(links.TenantLogsURL)
	if err != nil {
		t.Fatalf("parse TenantLogsURL: %v", err)
	}
	decodedSQL, err := base64.StdEncoding.DecodeString(parsedLogs.Query().Get("query"))
	if err != nil {
		t.Fatalf("decode SQL query: %v", err)
	}
	if !strings.Contains(string(decodedSQL), "tenant_id = 'dev-acme'") {
		t.Fatalf("TenantLogsURL SQL does not filter tenant: %s", decodedSQL)
	}

	if !strings.HasPrefix(links.TenantSlowTracesURL, "https://obs.example.com/oo/web/logs?") {
		t.Fatalf("TenantSlowTracesURL = %q, want /web/logs route for sql_mode trace queries", links.TenantSlowTracesURL)
	}
	parsedTraces, err := url.Parse(links.TenantSlowTracesURL)
	if err != nil {
		t.Fatalf("parse TenantSlowTracesURL: %v", err)
	}
	if got := parsedTraces.Query().Get("stream_type"); got != "traces" {
		t.Fatalf("TenantSlowTracesURL stream_type = %q, want traces", got)
	}
	if got := parsedTraces.Query().Get("stream"); got != "ifritah_traces_v1" {
		t.Fatalf("TenantSlowTracesURL stream = %q, want ifritah_traces_v1", got)
	}
	if got := parsedTraces.Query().Get("sql_mode"); got != "true" {
		t.Fatalf("TenantSlowTracesURL sql_mode = %q, want true", got)
	}
	if parsedTraces.Query().Has("tenant") {
		t.Fatalf("TenantSlowTracesURL should omit unused tenant param: %q", links.TenantSlowTracesURL)
	}
	decodedTraceSQL, err := base64.StdEncoding.DecodeString(parsedTraces.Query().Get("query"))
	if err != nil {
		t.Fatalf("decode trace SQL query: %v", err)
	}
	if !strings.Contains(string(decodedTraceSQL), `"ifritah_traces_v1"`) {
		t.Fatalf("TenantSlowTracesURL SQL = %q", decodedTraceSQL)
	}
	if links.TenantDozzleURL != "http://127.0.0.1:8089/show?name=dev-acme-backend.web.1%2Cdev-acme-frontend.web.1" {
		t.Fatalf("TenantDozzleURL = %q", links.TenantDozzleURL)
	}
}

func TestTenantTemplateRendersAndOmitsObservabilityQuickLinks(t *testing.T) {
	funcs := template.FuncMap{
		"join":         strings.Join,
		"now":          func() string { return time.Now().Format("2006-01-02 15:04:05") },
		"stateClr":     stateClass,
		"httpClr":      httpClass,
		"probeClr":     probeClass,
		"probeLabel":   probeLabel,
		"probeMessage": probeMessage,
		"probeTime":    probeTime,
		"json":         templateJSON,
		"appDetailURL": appDetailURL,
	}
	page, err := template.New("").Funcs(funcs).ParseFS(
		tplFS,
		"templates/_layout.html",
		"templates/palette.html",
		"templates/tenant.html",
	)
	if err != nil {
		t.Fatalf("parse tenant template: %v", err)
	}

	renderWith := func(cfg config.Config) string {
		var out bytes.Buffer
		data := map[string]any{
			"Env":            "test",
			"Tenant":         "acme",
			"DefaultVersion": "dev",
			"AutoRedeploy":   false,
			"MaxUserBackups": 3,
			"ObsLinks":       tenantObservabilityLinks(cfg, "acme"),
		}
		if err := page.ExecuteTemplate(&out, "tenant.html", data); err != nil {
			t.Fatalf("execute tenant template: %v", err)
		}
		return out.String()
	}

	unsetHTML := renderWith(config.Config{})
	for _, absent := range []string{"Tenant Logs", "Slow Traces", "Live Tail (Dozzle)"} {
		if strings.Contains(unsetHTML, absent) {
			t.Fatalf("tenant template rendered %q when observability URLs were unset", absent)
		}
	}

	setHTML := renderWith(config.Config{
		ObservabilityUIURL: "https://obs.example.com",
		DozzleUIURL:        "https://dozzle.example.com",
	})
	for _, want := range []string{
		`target="_blank" rel="noopener noreferrer" class="quick-link">Tenant Logs ↗</a>`,
		`target="_blank" rel="noopener noreferrer" class="quick-link">Errors / 5xx ↗</a>`,
		`target="_blank" rel="noopener noreferrer" class="quick-link">Slow Traces ↗</a>`,
		`target="_blank" rel="noopener noreferrer" class="quick-link">Live Tail (Dozzle) ↗</a>`,
		"https://dozzle.example.com/show?name=acme-backend.web.1%2Cacme-frontend.web.1",
	} {
		if !strings.Contains(setHTML, want) {
			t.Errorf("tenant template missing %q when observability URLs are configured", want)
		}
	}
}
