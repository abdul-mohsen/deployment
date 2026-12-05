package scripts

import "testing"

func TestZATCARuntimeScriptsAreCatalogued(t *testing.T) {
	tests := []struct {
		name    string
		control string
		groupID string
		impact  string
		danger  bool
	}{
		{name: "setup-zatca-daemon.sh", control: "setup zatca-daemon", groupID: commandGroupDeployment, impact: "high-impact", danger: true},
		{name: "health-zatca-daemon.sh", control: "setup zatca-health", groupID: commandGroupDeployment, impact: "state-changing", danger: false},
		{name: "logs-zatca-daemon.sh", control: "zatca logs", groupID: commandGroupReadOnlyStatus, impact: "read-only", danger: false},
		{name: "reload-zatca-daemon.sh", control: "setup zatca-reload", groupID: commandGroupDeployment, impact: "high-impact", danger: true},
		{name: "sync-tenant-nats.sh", control: "nats sync", groupID: commandGroupDeployment, impact: "high-impact", danger: true},
		{name: "verify-zatca-environment.sh", control: "stack verify", groupID: commandGroupReadOnlyStatus, impact: "read-only", danger: false},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			script := Find(tt.name)
			if script == nil {
				t.Fatalf("%s is not in the dashboard catalog", tt.name)
			}
			if got := script.ControlCommand(); got != tt.control {
				t.Fatalf("ControlCommand() = %q, want %q", got, tt.control)
			}
			if got := script.GroupID(); got != tt.groupID {
				t.Fatalf("GroupID() = %q, want %q", got, tt.groupID)
			}
			if got := script.ImpactClass(); got != tt.impact {
				t.Fatalf("ImpactClass() = %q, want %q", got, tt.impact)
			}
			if script.Danger != tt.danger {
				t.Fatalf("Danger = %v, want %v", script.Danger, tt.danger)
			}
		})
	}
}

func TestZATCARuntimeHealthScriptIsNotDangerous(t *testing.T) {
	for _, name := range []string{"health-zatca-daemon.sh", "logs-zatca-daemon.sh", "verify-zatca-environment.sh"} {
		script := Find(name)
		if script == nil {
			t.Fatalf("%s is not in the dashboard catalog", name)
		}
		if script.Danger {
			t.Fatalf("%s must not require destructive-action confirmation", name)
		}
	}
}
