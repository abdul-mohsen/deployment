package web

import (
	"context"
	"html/template"
	"net/http"
	"net/http/httptest"
	"net/url"
	"reflect"
	"slices"
	"strings"
	"testing"

	"github.com/abdul-mohsen/deployment/dashboard/internal/config"
	"github.com/abdul-mohsen/deployment/dashboard/internal/scripts"
	"github.com/go-chi/chi/v5"
)

func setVersionTestEnv(t *testing.T) {
	t.Helper()
	t.Setenv("BACKEND_IMAGE", "ssdawweq/ifritah-api")
	t.Setenv("FRONTEND_IMAGE", "ssdawweq/ifritah-web")
	t.Setenv("APP_IMAGE_VERSIONS", "v0.0.1,v0.0.2")
	t.Setenv("APP_IMAGE_VERSION_DEFAULT", "v0.0.1")
}

func TestBuildArgv_CreateTenant_FullFlow(t *testing.T) {
	setVersionTestEnv(t)
	sc := scripts.Find("create-tenant.sh")
	if sc == nil {
		t.Fatal("create-tenant.sh not in catalog")
	}
	form := url.Values{
		"_pos_name":        {"acme"},
		"admin_user":       {"admin"},
		"admin_password":   {"S3cret!"},
		"manager_user":     {"manager"},
		"manager_password": {"M4nager!"},
		"company_name":     {"ACME"},
		// backend_port / frontend_port omitted on purpose: defaults must kick in via Default
	}
	argv, err := buildArgv(sc, form)
	if err != nil {
		t.Fatalf("buildArgv: %v", err)
	}
	joined := strings.Join(argv, " ")
	for _, want := range []string{
		"acme",
		"--env ADMIN_USER=admin",
		"--env ADMIN_PASSWORD=S3cret!",
		"--env MANAGER_USER=manager",
		"--env MANAGER_PASSWORD=M4nager!",
		"--env COMPANY_NAME=ACME",
		"--backend-image ssdawweq/ifritah-api:v0.0.1",
		"--frontend-image ssdawweq/ifritah-web:v0.0.1",
		"--backend-port 8090",
		"--frontend-port 8000",
	} {
		if !strings.Contains(joined, want) {
			t.Errorf("argv missing %q\nfull: %s", want, joined)
		}
	}
}

func TestBuildArgv_InitTenantDB_StatusOnly(t *testing.T) {
	setVersionTestEnv(t)
	sc := scripts.Find("init-tenant-db.sh")
	if sc == nil {
		t.Fatal("init-tenant-db.sh not in catalog")
	}
	form := url.Values{
		"_pos_name":     {"acme"},
		"image_version": {"v0.0.2"},
		"status":        {"on"},
	}
	argv, err := buildArgv(sc, form)
	if err != nil {
		t.Fatalf("buildArgv: %v", err)
	}
	joined := strings.Join(argv, " ")
	if !strings.Contains(joined, "--status") {
		t.Fatalf("status flag missing: %s", joined)
	}
	if strings.Contains(joined, "--schema-only") || strings.Contains(joined, "--seed-only") {
		t.Fatalf("status form unexpectedly applies schema or seeds data: %s", joined)
	}
}

func TestBuildArgv_MigrationStatus(t *testing.T) {
	sc := scripts.Find("migration-status.sh")
	if sc == nil {
		t.Fatal("migration-status.sh not in catalog")
	}
	argv, err := buildArgv(sc, url.Values{
		"tenant": {"hockun"},
		"json":   {"on"},
	})
	if err != nil {
		t.Fatalf("buildArgv: %v", err)
	}
	joined := strings.Join(argv, " ")
	if !strings.Contains(joined, "--tenant hockun") || !strings.Contains(joined, "--json") {
		t.Fatalf("unexpected migration status argv: %s", joined)
	}
}

func TestBuildArgv_CreateTenant_ManagerUserRequiresPassword(t *testing.T) {
	setVersionTestEnv(t)
	sc := scripts.Find("create-tenant.sh")
	form := url.Values{
		"_pos_name":      {"acme"},
		"admin_user":     {"admin"},
		"admin_password": {"x"},
		"manager_user":   {"manager"}, // no password -> should fail
		"company_name":   {"ACME"},
	}
	if _, err := buildArgv(sc, form); err == nil {
		t.Fatal("expected error when manager_user is set without manager_password")
	}
}

func TestBuildArgv_CreateTenant_ManagerOptional(t *testing.T) {
	setVersionTestEnv(t)
	sc := scripts.Find("create-tenant.sh")
	form := url.Values{
		"_pos_name":      {"acme"},
		"admin_user":     {"admin"},
		"admin_password": {"x"},
		"company_name":   {"ACME"},
	}
	argv, err := buildArgv(sc, form)
	if err != nil {
		t.Fatalf("buildArgv: %v", err)
	}
	joined := strings.Join(argv, " ")
	if strings.Contains(joined, "MANAGER_") {
		t.Errorf("manager fields leaked into argv: %s", joined)
	}
}

func TestDisplayArgv_MasksSecrets(t *testing.T) {
	setVersionTestEnv(t)
	sc := scripts.Find("create-tenant.sh")
	argv := []string{
		"acme",
		"--env", "ADMIN_USER=admin",
		"--env", "ADMIN_PASSWORD=topsecret",
		"--env", "MANAGER_PASSWORD=hunter2",
		"--env", "COMPANY_NAME=ACME",
		"--backend-port", "8090",
	}
	out := displayArgv(sc, argv)
	joined := strings.Join(out, " ")
	if strings.Contains(joined, "topsecret") || strings.Contains(joined, "hunter2") {
		t.Fatalf("secret leaked: %s", joined)
	}
	if !strings.Contains(joined, "ADMIN_PASSWORD=***") || !strings.Contains(joined, "MANAGER_PASSWORD=***") {
		t.Fatalf("expected masked password values: %s", joined)
	}
	if !strings.Contains(joined, "ADMIN_USER=admin") || !strings.Contains(joined, "COMPANY_NAME=ACME") {
		t.Fatalf("non-secret env values were unexpectedly altered: %s", joined)
	}
}

func TestBuildArgv_UpdateTenant_VersionExpandsPair(t *testing.T) {
	setVersionTestEnv(t)
	sc := scripts.Find("update-tenant.sh")
	form := url.Values{
		"_pos_name":     {"fresh"},
		"image_version": {"v0.0.2"},
	}
	argv, err := buildArgv(sc, form)
	if err != nil {
		t.Fatalf("buildArgv: %v", err)
	}
	joined := strings.Join(argv, " ")
	for _, want := range []string{
		"fresh",
		"--backend-image ssdawweq/ifritah-api:v0.0.2",
		"--frontend-image ssdawweq/ifritah-web:v0.0.2",
	} {
		if !strings.Contains(joined, want) {
			t.Errorf("argv missing %q\nfull: %s", want, joined)
		}
	}
}

func TestBuildArgv_UpdateTenant_SelectsComponentsIndependently(t *testing.T) {
	setVersionTestEnv(t)
	sc := scripts.Find("update-tenant.sh")
	form := url.Values{
		"_pos_name":              {"fresh"},
		"backend_image_version":  {"v0.0.2"},
		"frontend_image_version": {"dev"},
	}
	argv, err := buildArgv(sc, form)
	if err != nil {
		t.Fatalf("buildArgv: %v", err)
	}
	joined := strings.Join(argv, " ")
	if !strings.Contains(joined, "--backend-image ssdawweq/ifritah-api:v0.0.2") ||
		!strings.Contains(joined, "--frontend-image ssdawweq/ifritah-web:dev") {
		t.Fatalf("expected independent component images, got %s", joined)
	}
}

func TestBuildArgv_DefaultsBothComponentsToDev(t *testing.T) {
	t.Setenv("BACKEND_IMAGE", "ssdawweq/ifritah-api")
	t.Setenv("FRONTEND_IMAGE", "ssdawweq/ifritah-web")
	t.Setenv("APP_IMAGE_VERSIONS", "")
	t.Setenv("APP_IMAGE_VERSION_DEFAULT", "")
	sc := scripts.Find("update-tenant.sh")
	argv, err := buildArgv(sc, url.Values{"_pos_name": {"fresh"}})
	if err != nil {
		t.Fatalf("buildArgv: %v", err)
	}
	joined := strings.Join(argv, " ")
	if !strings.Contains(joined, "--backend-image ssdawweq/ifritah-api:dev") ||
		!strings.Contains(joined, "--frontend-image ssdawweq/ifritah-web:dev") {
		t.Fatalf("expected dev defaults, got %s", joined)
	}
}

func TestBuildArgv_DeployAll_FrontendVersionExpandsPosImage(t *testing.T) {
	setVersionTestEnv(t)
	sc := scripts.Find("deploy-all.sh")
	form := url.Values{
		"image_version": {"v0.0.2"},
		"type":          {"frontend"},
		"tenant":        {"fresh"},
	}
	argv, err := buildArgv(sc, form)
	if err != nil {
		t.Fatalf("buildArgv: %v", err)
	}
	joined := strings.Join(argv, " ")
	for _, want := range []string{
		"ssdawweq/ifritah-web:v0.0.2",
		"--type frontend",
		"--tenant fresh",
	} {
		if !strings.Contains(joined, want) {
			t.Errorf("argv missing %q\nfull: %s", want, joined)
		}
	}

}

func TestBuildArgv_SetTenantImageHonorsSelectedRole(t *testing.T) {
	setVersionTestEnv(t)
	sc := scripts.Find("set-tenant-image.sh")
	if sc == nil {
		t.Fatal("set-tenant-image.sh not in catalog")
	}
	argv, err := buildArgv(sc, url.Values{
		"_pos_name":     {"fresh"},
		"type":          {"backend"},
		"image_version": {"v0.0.2"},
	})
	if err != nil {
		t.Fatalf("buildArgv: %v", err)
	}
	joined := strings.Join(argv, " ")
	if !strings.Contains(joined, "--backend ssdawweq/ifritah-api:v0.0.2") {
		t.Fatalf("backend pin missing: %s", joined)
	}
	if strings.Contains(joined, "--frontend ") {
		t.Fatalf("frontend pin should not be emitted for backend selection: %s", joined)
	}
}

func TestBuildArgv_RollbackTenant_ConfirmSchemaCompatibleIsOptIn(t *testing.T) {
	setVersionTestEnv(t)
	sc := scripts.Find("rollback-tenant.sh")
	if sc == nil {
		t.Fatal("rollback-tenant.sh not in catalog")
	}
	form := url.Values{
		"_pos_name": {"acme"},
		"type":      {"backend"},
		"to":        {"ssdawweq/ifritah-api:v0.0.1"},
	}
	unchecked, err := buildArgv(sc, form)
	if err != nil {
		t.Fatalf("buildArgv unchecked: %v", err)
	}
	if slices.Contains(unchecked, "--confirm-schema-compatible") {
		t.Fatalf("flag added while the box is unchecked: %v", unchecked)
	}
	form.Set("confirm_schema_compatible", "on")
	checked, err := buildArgv(sc, form)
	if err != nil {
		t.Fatalf("buildArgv checked: %v", err)
	}
	if !slices.Contains(checked, "--confirm-schema-compatible") {
		t.Fatalf("checked box did not add the flag: %v", checked)
	}
}

func TestDashboardTemplatesParse(t *testing.T) {
	funcs := templateFuncs()
	for _, name := range []string{"index.html", "app.html", "tenant.html", "scripts.html", "script.html", "releases.html", "password.html"} {
		if _, err := template.New("").Funcs(funcs).ParseFS(tplFS,
			"templates/_layout.html",
			"templates/palette.html",
			"templates/"+name,
		); err != nil {
			t.Fatalf("parse %s: %v", name, err)
		}
	}
}

func TestBuildArgv_ManageBackups_ListDefaultsAction(t *testing.T) {
	sc := scripts.Find("manage-backups.sh")
	if sc == nil {
		t.Fatal("manage-backups.sh not in catalog")
	}
	// No action provided -> Default "list" should be used as the positional.
	argv, err := buildArgv(sc, url.Values{"json": {"on"}})
	if err != nil {
		t.Fatalf("buildArgv: %v", err)
	}
	joined := strings.Join(argv, " ")
	if !strings.HasPrefix(joined, "list") {
		t.Errorf("expected action positional first, got: %s", joined)
	}
	if !strings.Contains(joined, "--json") {
		t.Errorf("expected --json flag, got: %s", joined)
	}
}

func TestBuildArgv_ManageBackups_DeleteWithOwner(t *testing.T) {
	sc := scripts.Find("manage-backups.sh")
	argv, err := buildArgv(sc, url.Values{
		"_pos_action": {"delete"},
		"_pos_id":     {"acme_20250101_120000"},
		"owner":       {"alice"},
	})
	if err != nil {
		t.Fatalf("buildArgv: %v", err)
	}
	want := []string{"delete", "acme_20250101_120000", "--owner", "alice"}
	if !reflect.DeepEqual(argv, want) {
		t.Fatalf("argv = %#v, want %#v", argv, want)
	}
}

func TestBuildArgv_RestoreTenant_RequiresFrom(t *testing.T) {
	sc := scripts.Find("restore-tenant.sh")
	if sc == nil {
		t.Fatal("restore-tenant.sh not in catalog")
	}
	if _, err := buildArgv(sc, url.Values{"_pos_name": {"acme"}}); err == nil {
		t.Fatal("expected error when --from backup id is missing")
	}
	argv, err := buildArgv(sc, url.Values{
		"_pos_name": {"acme"},
		"from":      {"acme_20250101_120000"},
	})
	if err != nil {
		t.Fatalf("buildArgv: %v", err)
	}
	joined := strings.Join(argv, " ")
	for _, want := range []string{"acme", "--from acme_20250101_120000"} {
		if !strings.Contains(joined, want) {
			t.Errorf("argv missing %q\nfull: %s", want, joined)
		}
	}
}

func TestBuildArgv_BackupTenant_OriginOwner(t *testing.T) {
	sc := scripts.Find("backup-tenant.sh")
	if sc == nil {
		t.Fatal("backup-tenant.sh not in catalog")
	}
	argv, err := buildArgv(sc, url.Values{
		"_pos_name": {"acme"},
		"origin":    {"user"},
		"owner":     {"alice"},
	})
	if err != nil {
		t.Fatalf("buildArgv: %v", err)
	}
	joined := strings.Join(argv, " ")
	for _, want := range []string{"acme", "--origin user", "--owner alice"} {
		if !strings.Contains(joined, want) {
			t.Errorf("argv missing %q\nfull: %s", want, joined)
		}
	}
}

func TestFilterAppNamesScopesTenantPrefix(t *testing.T) {
	server := &server{cfg: config.Config{TenantPrefix: "dev-"}}
	got := server.filterAppNames([]string{
		"dev-acme-backend",
		"prod-acme-backend",
		"dev-acme-frontend",
		"worker",
	})
	want := []string{"dev-acme-backend", "dev-acme-frontend"}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("filterAppNames() = %#v, want %#v", got, want)
	}
}

func TestBuildArgv_SyncTenantNATS_ValidCombinations(t *testing.T) {
	sc := scripts.Find("sync-tenant-nats.sh")
	if sc == nil {
		t.Fatal("sync-tenant-nats.sh not in catalog")
	}

	tests := []struct {
		name string
		form url.Values
		want []string
	}{
		{
			name: "all tenants defaults",
			form: url.Values{},
			want: nil,
		},
		{
			name: "single tenant dry run",
			form: url.Values{
				"tenant":  {"acme"},
				"dry_run": {"1"},
			},
			want: []string{"--tenant", "acme", "--dry-run"},
		},
		{
			name: "force restart with include stopped and no verify",
			form: url.Values{
				"tenant":          {"dev-acme"},
				"include_stopped": {"1"},
				"force_restart":   {"1"},
				"no_verify":       {"1"},
			},
			want: []string{"--tenant", "dev-acme", "--include-stopped", "--force-restart", "--no-verify"},
		},
		{
			name: "no restart alone",
			form: url.Values{
				"tenant":     {"acme"},
				"no_restart": {"1"},
			},
			want: []string{"--tenant", "acme", "--no-restart"},
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			got, err := buildArgv(sc, tt.form)
			if err != nil {
				t.Fatalf("buildArgv() error = %v", err)
			}
			if !reflect.DeepEqual(got, tt.want) {
				t.Fatalf("buildArgv() = %#v, want %#v", got, tt.want)
			}
		})
	}
}

func TestBuildArgv_SyncTenantNATS_RejectsConflictingFlags(t *testing.T) {
	sc := scripts.Find("sync-tenant-nats.sh")
	if sc == nil {
		t.Fatal("sync-tenant-nats.sh not in catalog")
	}

	tests := []struct {
		name string
		form url.Values
		want string
	}{
		{
			name: "no_restart with force_restart",
			form: url.Values{
				"no_restart":    {"1"},
				"force_restart": {"1"},
			},
			want: "No restart cannot be combined with Force restart",
		},
		{
			name: "no_restart with include_stopped",
			form: url.Values{
				"no_restart":      {"1"},
				"include_stopped": {"1"},
			},
			want: "No restart cannot be combined with Include stopped apps",
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			_, err := buildArgv(sc, tt.form)
			if err == nil {
				t.Fatalf("expected error %q, got nil", tt.want)
			}
			if !strings.Contains(err.Error(), tt.want) {
				t.Fatalf("error = %q, want substring %q", err.Error(), tt.want)
			}
		})
	}
}

func TestBuildArgv_VerifyZATCAEnvironment_ValidCombinations(t *testing.T) {
	sc := scripts.Find("verify-zatca-environment.sh")
	if sc == nil {
		t.Fatal("verify-zatca-environment.sh not in catalog")
	}

	tests := []struct {
		name string
		form url.Values
		want []string
	}{
		{
			name: "full verification defaults",
			form: url.Values{},
			want: nil,
		},
		{
			name: "nats only with tenant and tenant db and verbose",
			form: url.Values{
				"tenant":    {"acme"},
				"tenant_db": {"tenant_dev_acme"},
				"nats_only": {"1"},
				"verbose":   {"1"},
			},
			want: []string{"--tenant", "acme", "--tenant-db", "tenant_dev_acme", "--nats-only", "--verbose"},
		},
		{
			name: "db only with verbose",
			form: url.Values{
				"db_only": {"1"},
				"verbose": {"1"},
			},
			want: []string{"--db-only", "--verbose"},
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			got, err := buildArgv(sc, tt.form)
			if err != nil {
				t.Fatalf("buildArgv() error = %v", err)
			}
			if !reflect.DeepEqual(got, tt.want) {
				t.Fatalf("buildArgv() = %#v, want %#v", got, tt.want)
			}
		})
	}
}

func TestBuildArgv_VerifyZATCAEnvironment_RejectsConflictingFlags(t *testing.T) {
	sc := scripts.Find("verify-zatca-environment.sh")
	if sc == nil {
		t.Fatal("verify-zatca-environment.sh not in catalog")
	}

	tests := []struct {
		name string
		form url.Values
		want string
	}{
		{
			name: "db_only with nats_only",
			form: url.Values{
				"db_only":   {"1"},
				"nats_only": {"1"},
			},
			want: "DB only cannot be combined with NATS only",
		},
		{
			name: "db_only with tenant",
			form: url.Values{
				"db_only": {"1"},
				"tenant":  {"acme"},
			},
			want: "DB only cannot be combined with Tenant",
		},
		{
			name: "db_only with tenant_db",
			form: url.Values{
				"db_only":   {"1"},
				"tenant_db": {"tenant_dev_acme"},
			},
			want: "DB only cannot be combined with Tenant DB",
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			_, err := buildArgv(sc, tt.form)
			if err == nil {
				t.Fatalf("expected error %q, got nil", tt.want)
			}
			if !strings.Contains(err.Error(), tt.want) {
				t.Fatalf("error = %q, want substring %q", err.Error(), tt.want)
			}
		})
	}
}

func TestHandleScriptPagePrefillsQueryParametersAndPreservesCheckboxPrefill(t *testing.T) {
	pages := map[string]*template.Template{
		"script.html": template.Must(template.New("").Funcs(templateFuncs()).ParseFS(
			tplFS,
			"templates/_layout.html",
			"templates/palette.html",
			"templates/script.html",
		)),
	}
	srv := &server{
		cfg:       config.Config{EnvName: "test", ScriptsHostPath: "/opt/deployment"},
		pages:     pages,
		snapshots: &snapshotCache{},
		imageTags: func(_ context.Context, _, _ string) (map[string]bool, map[string]bool, error) {
			return map[string]bool{"dev": true}, map[string]bool{"dev": true}, nil
		},
	}
	r := chi.NewRouter()
	r.Get("/scripts/{name}", srv.handleScriptPage)

	t.Run("sync-tenant-nats tenant prefill", func(t *testing.T) {
		req := httptest.NewRequest(http.MethodGet, "/scripts/sync-tenant-nats?tenant=acme", nil)
		rr := httptest.NewRecorder()
		r.ServeHTTP(rr, req)
		if rr.Code != http.StatusOK {
			t.Fatalf("status = %d, want 200", rr.Code)
		}
		body := rr.Body.String()
		for _, want := range []string{
			`scripts/deployctl.sh nats sync`,
			`name="tenant"`,
			`value="acme"`,
			`name="dry_run"`,
			`name="include_stopped"`,
			`name="no_restart"`,
			`name="force_restart"`,
			`name="no_verify"`,
		} {
			if !strings.Contains(body, want) {
				t.Errorf("sync-tenant-nats page missing %q", want)
			}
		}
	})

	t.Run("verify-zatca-environment tenant and nats_only prefill", func(t *testing.T) {
		req := httptest.NewRequest(http.MethodGet, "/scripts/verify-zatca-environment?tenant=acme&nats_only=1", nil)
		rr := httptest.NewRecorder()
		r.ServeHTTP(rr, req)
		if rr.Code != http.StatusOK {
			t.Fatalf("status = %d, want 200", rr.Code)
		}
		body := rr.Body.String()
		for _, want := range []string{
			`scripts/deployctl.sh stack verify`,
			`name="tenant"`,
			`value="acme"`,
			`name="tenant_db"`,
			`name="nats_only"`,
			`name="db_only"`,
			`name="verbose"`,
			`if (!el || el.type === 'password' || el.type === 'hidden') continue;`,
			`if (el.type === 'checkbox') {`,
			`el.checked = value === '1' || value === 'true';`,
			`if (!applyQueryPrefill()) {`,
			`restoreSaved();`,
		} {
			if !strings.Contains(body, want) {
				t.Errorf("verify-zatca-environment page missing %q", want)
			}
		}
		if strings.Contains(body, "restoreSaved();\n\n  function applyQueryPrefill()") {
			t.Errorf("verify-zatca-environment page unconditionally runs restoreSaved() before query prefill")
		}
	})

	t.Run("query prefill never populates password or secret fields", func(t *testing.T) {
		sc := applyScriptQueryPrefill(scripts.Find("create-tenant.sh"), url.Values{
			"tenant":         {"acme"},
			"admin_password": {"should-not-prefill"},
		})
		for _, f := range sc.Fields {
			if f.Name == "_pos_name" && f.Default != "acme" {
				t.Errorf("_pos_name default = %q, want acme", f.Default)
			}
			if f.Name == "admin_password" && f.Default != "" {
				t.Errorf("secret field admin_password was unexpectedly prefilled: %q", f.Default)
			}
		}
	})
}

func TestBuildArgv_LogsZATCADaemon_ValidCombinations(t *testing.T) {
	sc := scripts.Find("logs-zatca-daemon.sh")
	if sc == nil {
		t.Fatal("logs-zatca-daemon.sh not in catalog")
	}

	tests := []struct {
		name string
		form url.Values
		want []string
	}{
		{
			name: "defaults emit bounded tail 200",
			form: url.Values{},
			want: []string{"--tail", "200"},
		},
		{
			name: "all flags populated",
			form: url.Values{
				"tail":        {"500"},
				"since":       {"1h30m"},
				"grep":        {"submission"},
				"timestamps":  {"1"},
				"with_health": {"1"},
			},
			want: []string{"--tail", "500", "--since", "1h30m", "--grep", "submission", "--timestamps", "--with-health"},
		},
		{
			name: "rfc3339 since timestamp",
			form: url.Values{
				"tail":  {"50"},
				"since": {"2026-12-05T10:00:00Z"},
			},
			want: []string{"--tail", "50", "--since", "2026-12-05T10:00:00Z"},
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			got, err := buildArgv(sc, tt.form)
			if err != nil {
				t.Fatalf("buildArgv() error = %v", err)
			}
			if !reflect.DeepEqual(got, tt.want) {
				t.Fatalf("buildArgv() = %#v, want %#v", got, tt.want)
			}
		})
	}
}

func TestBuildArgv_LogsZATCADaemon_RejectsInvalidInputs(t *testing.T) {
	sc := scripts.Find("logs-zatca-daemon.sh")
	if sc == nil {
		t.Fatal("logs-zatca-daemon.sh not in catalog")
	}

	tests := []struct {
		name string
		form url.Values
		want string
	}{
		{name: "tail zero", form: url.Values{"tail": {"0"}}, want: "Tail lines must be an integer between 1 and 5000"},
		{name: "tail over max", form: url.Values{"tail": {"5001"}}, want: "Tail lines must be an integer between 1 and 5000"},
		{name: "tail non-numeric", form: url.Values{"tail": {"all"}}, want: "Tail lines must be an integer between 1 and 5000"},
		{name: "tail signed", form: url.Values{"tail": {"+50"}}, want: "Tail lines must be an integer between 1 and 5000"},
		{name: "since invalid", form: url.Values{"since": {"--follow"}}, want: "Since must be a relative duration"},
		{name: "since zero duration", form: url.Values{"since": {"0h"}}, want: "Since must be a relative duration"},
		{name: "since bad date", form: url.Values{"since": {"2026-99-99T00:00:00Z"}}, want: "Since must be a relative duration"},
		{name: "grep too long", form: url.Values{"grep": {strings.Repeat("a", 201)}}, want: "Filter text must be 200 characters or fewer"},
		{name: "grep with newline", form: url.Values{"grep": {"foo\nbar"}}, want: "Filter text must be 200 characters or fewer"},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			_, err := buildArgv(sc, tt.form)
			if err == nil {
				t.Fatalf("expected error %q, got nil", tt.want)
			}
			if !strings.Contains(err.Error(), tt.want) {
				t.Fatalf("error = %q, want substring %q", err.Error(), tt.want)
			}
		})
	}
}
