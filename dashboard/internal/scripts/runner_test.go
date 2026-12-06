package scripts

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"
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

func TestRunnerHelperProcess(t *testing.T) {
	if os.Getenv("GO_WANT_HELPER_PROCESS") != "1" {
		return
	}
	mode := os.Getenv("RUNNER_HELPER_MODE")
	switch mode {
	case "silent_then_output":
		fmt.Println("starting silent step")
		time.Sleep(160 * time.Millisecond)
		fmt.Println("finished silent step")
		os.Exit(0)
	case "exit_42":
		fmt.Println("about to fail")
		os.Exit(42)
	case "stream_lines":
		for i := 0; i < 10; i++ {
			fmt.Printf("line-%d\n", i)
			time.Sleep(20 * time.Millisecond)
		}
		os.Exit(0)
	case "sleep_long":
		fmt.Println("sleeping")
		time.Sleep(5 * time.Second)
		os.Exit(0)
	default:
		os.Exit(0)
	}
}

func helperRunner(mode string) *Runner {
	r := NewRunner("docker", "runner:latest", "/opt/deployment", "")
	r.commandContext = func(ctx context.Context, _ string, _ ...string) *exec.Cmd {
		cmd := exec.CommandContext(ctx, os.Args[0], "-test.run=^TestRunnerHelperProcess$")
		cmd.Env = append(os.Environ(),
			"GO_WANT_HELPER_PROCESS=1",
			"RUNNER_HELPER_MODE="+mode,
		)
		return cmd
	}
	return r
}

type syncedFlushWriter struct {
	mu      sync.Mutex
	buf     bytes.Buffer
	flushes int
	closed  bool
	after   int
	failErr error
	writes  int
}

func (w *syncedFlushWriter) Write(p []byte) (int, error) {
	w.mu.Lock()
	defer w.mu.Unlock()
	if w.closed {
		return 0, errors.New("write after stream closed")
	}
	w.writes++
	if w.failErr != nil && w.writes > w.after {
		return 0, w.failErr
	}
	return w.buf.Write(p)
}

func (w *syncedFlushWriter) Flush() {
	w.mu.Lock()
	defer w.mu.Unlock()
	w.flushes++
}

func (w *syncedFlushWriter) markClosed() {
	w.mu.Lock()
	defer w.mu.Unlock()
	w.closed = true
}

func (w *syncedFlushWriter) snapshot() (string, int) {
	w.mu.Lock()
	defer w.mu.Unlock()
	return w.buf.String(), w.flushes
}

func TestRunnerEmitsKeepaliveDuringSilenceAndStopsCleanly(t *testing.T) {
	t.Setenv("DASHBOARD_ENV", "dev")
	r := helperRunner("silent_then_output")
	r.SetHeartbeatInterval(25 * time.Millisecond)

	w := &syncedFlushWriter{}
	var lines []string
	err := r.RunWithCallback(context.Background(), w, "status.sh", nil, func(line string) {
		lines = append(lines, line)
	})
	if err != nil {
		t.Fatalf("RunWithCallback() unexpected error: %v", err)
	}

	// Mark writer closed immediately after RunWithCallback returns and sleep
	// past several heartbeat intervals to confirm the ticker goroutine exited.
	w.markClosed()
	beforeText, beforeFlushes := w.snapshot()
	time.Sleep(80 * time.Millisecond)
	afterText, afterFlushes := w.snapshot()
	if beforeText != afterText || beforeFlushes != afterFlushes {
		t.Fatalf("heartbeat wrote after RunWithCallback returned: before=%q(%d) after=%q(%d)",
			beforeText, beforeFlushes, afterText, afterFlushes)
	}

	if !strings.Contains(beforeText, ": keepalive\n\n") {
		t.Fatalf("expected SSE keepalive comment in stream, got:\n%s", beforeText)
	}
	if !strings.Contains(beforeText, "data: starting silent step\n\n") ||
		!strings.Contains(beforeText, "data: finished silent step\n\n") {
		t.Fatalf("missing command output lines in stream:\n%s", beforeText)
	}
	if beforeFlushes < 3 {
		t.Fatalf("expected flushes for data and keepalives, got %d", beforeFlushes)
	}
	if !slices.Equal(lines, []string{"starting silent step", "finished silent step"}) {
		t.Fatalf("onLine received %v, want only command output lines", lines)
	}
}

func TestRunnerReportsStreamWriteFailureViaOnLine(t *testing.T) {
	t.Setenv("DASHBOARD_ENV", "dev")
	r := helperRunner("stream_lines")
	r.SetHeartbeatInterval(20 * time.Millisecond)

	w := &syncedFlushWriter{
		after:   1,
		failErr: errors.New("broken pipe"),
	}
	var lines []string
	err := r.RunWithCallback(context.Background(), w, "status.sh", nil, func(line string) {
		lines = append(lines, line)
	})
	if err == nil {
		t.Fatal("expected error when stream writer fails, got nil")
	}
	if !strings.Contains(err.Error(), "output stream interrupted") || !strings.Contains(err.Error(), "broken pipe") {
		t.Fatalf("RunWithCallback() error = %q, want output stream interrupted / broken pipe", err.Error())
	}

	foundDiag := false
	for _, line := range lines {
		if strings.Contains(line, "[dashboard] output stream interrupted:") && strings.Contains(line, "broken pipe") {
			foundDiag = true
			break
		}
	}
	if !foundDiag {
		t.Fatalf("expected [dashboard] output stream interrupted diagnostic in onLine, got: %v", lines)
	}
}

func TestRunnerReportsNonZeroExitStatus(t *testing.T) {
	t.Setenv("DASHBOARD_ENV", "dev")
	r := helperRunner("exit_42")
	r.SetHeartbeatInterval(50 * time.Millisecond)

	w := &syncedFlushWriter{}
	err := r.RunWithCallback(context.Background(), w, "status.sh", nil, nil)
	if err == nil {
		t.Fatal("expected non-zero exit error, got nil")
	}
	if got, want := err.Error(), "command exited with status 42"; got != want {
		t.Fatalf("RunWithCallback() error = %q, want %q", got, want)
	}
	var exitErr *exec.ExitError
	if !errors.As(err, &exitErr) || exitErr.ExitCode() != 42 {
		t.Fatalf("expected wrapped *exec.ExitError with exit code 42, got %v", err)
	}
}

func TestRunnerReportsContextCancellation(t *testing.T) {
	t.Setenv("DASHBOARD_ENV", "dev")
	r := helperRunner("sleep_long")
	r.SetHeartbeatInterval(20 * time.Millisecond)

	ctx, cancel := context.WithCancel(context.Background())
	go func() {
		time.Sleep(80 * time.Millisecond)
		cancel()
	}()

	w := &syncedFlushWriter{}
	err := r.RunWithCallback(ctx, w, "status.sh", nil, nil)
	if err == nil {
		t.Fatal("expected cancellation error, got nil")
	}
	if !errors.Is(err, context.Canceled) {
		t.Fatalf("expected error wrapping context.Canceled, got %v", err)
	}
}
