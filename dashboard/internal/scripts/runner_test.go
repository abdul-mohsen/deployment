package scripts

import (
	"slices"
	"strings"
	"testing"
)

func TestRunnerMountsPersistentTenantDirectories(t *testing.T) {
	r := NewRunner("docker", "runner:latest", "/opt/deployment", "")
	r.SetBackupDir("/opt/tenant-backups")
	r.SetStorageRoot("/opt/tenant-data")

	args := r.volumeArgs()
	for _, want := range []string{
		"-v", "/opt/tenant-backups:/opt/tenant-backups",
		"-e", "BACKUP_DIR=/opt/tenant-backups",
		"-v", "/opt/tenant-data:/opt/tenant-data",
		"-e", "STORAGE_ROOT=/opt/tenant-data",
	} {
		if !slices.Contains(args, want) {
			t.Errorf("runner volume args missing %q: %v", want, args)
		}
	}
}

func TestRunnerAddsDockerHostGateway(t *testing.T) {
	r := NewRunner("docker", "runner:latest", "/opt/deployment", "")
	args := r.dockerArgs("/var/run/docker.sock:/var/run/docker.sock")
	if !slices.Contains(args, "--add-host") ||
		!slices.Contains(args, "host.docker.internal:host-gateway") {
		t.Fatalf("runner args missing host-gateway mapping: %v", args)
	}
}

func TestRunnerStagesDashboardComposeFilesAndConfigArg(t *testing.T) {
	r := NewRunner("docker", "runner:latest", "/opt/deployment", "/opt/deployment/config.env")
	inputArgv := []string{"--tenant", "acme", "--nats-only"}
	args := r.runArgs("/var/run/docker.sock:/var/run/docker.sock", "runner:latest", "verify-zatca-environment.sh", inputArgv)

	if len(inputArgv) != 3 {
		t.Fatalf("runArgs mutated caller argv: %v", inputArgv)
	}

	bashCmdIdx := slices.Index(args, "-c")
	if bashCmdIdx < 0 || bashCmdIdx+1 >= len(args) {
		t.Fatalf("runner args missing bash -c stage command: %v", args)
	}
	stage := args[bashCmdIdx+1]
	for _, want := range []string{
		"if [ -d /opt/deployment/dashboard ]; then",
		"mkdir -p /tmp/dep/dashboard",
		"cp /opt/deployment/dashboard/docker-compose*.yml /tmp/dep/dashboard/ 2>/dev/null || true",
		"-name '*.yml'",
		`exec bash "scripts/deployctl.sh" "script" "$NAME" "$@"`,
	} {
		if !strings.Contains(stage, want) {
			t.Errorf("runner stage command missing %q:\n%s", want, stage)
		}
	}

	sepIdx := slices.Index(args, "--")
	if sepIdx < 0 {
		t.Fatalf("runner args missing -- separator: %v", args)
	}
	tail := args[sepIdx+1:]
	wantTail := []string{"verify-zatca-environment.sh", "--tenant", "acme", "--nats-only", "--config", "/opt/deployment/config.env"}
	if !slices.Equal(tail, wantTail) {
		t.Fatalf("runner trailing args = %v, want %v", tail, wantTail)
	}
}
