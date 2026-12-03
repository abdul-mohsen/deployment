package main

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

func TestRoleForContainerUsesOnlyApprovedSources(t *testing.T) {
	tests := []struct {
		name   string
		labels map[string]string
		want   string
		ok     bool
	}{
		{name: "/acme-backend.web.1", want: "backend", ok: true},
		{name: "/acme-frontend.web.1", want: "frontend", ok: true},
		{name: "/dashboard-1", labels: map[string]string{"com.ifritah.observability": "dashboard"}, want: "dashboard", ok: true},
		{name: "/zatca-daemon", want: "zatca", ok: true},
		{name: "/zatca-daemon-prod", want: "zatca", ok: true},
		{name: "/nats", want: "nats", ok: true},
		{name: "/dokku", want: "dokku", ok: true},
		{name: "/random-container", want: "", ok: false},
		{name: "/acme-backend.web.1", labels: map[string]string{"com.ifritah.observability": "other"}, want: "backend", ok: true},
	}
	for _, test := range tests {
		role, ok := roleForContainer(containerSummary{Names: []string{test.name}, Labels: test.labels})
		if role != test.want || ok != test.ok {
			t.Fatalf("roleForContainer(%q) = %q, %v; want %q, %v", test.name, role, ok, test.want, test.ok)
		}
	}
}

func TestWorkingSetAndCPURatio(t *testing.T) {
	if got := workingSetBytes(memoryStats{Usage: 100, Stats: map[string]uint64{"cache": 40}}); got != 60 {
		t.Fatalf("workingSetBytes = %d, want 60", got)
	}
	if got := cpuRatio(containerStats{
		CPUStats:    cpuStats{CPUUsage: cpuUsage{TotalUsage: 300}, SystemCPUUsage: 1200, OnlineCPUs: 4},
		PreCPUStats: cpuStats{CPUUsage: cpuUsage{TotalUsage: 100}, SystemCPUUsage: 800},
	}); got != 2 {
		t.Fatalf("cpuRatio = %v, want 2", got)
	}
}

func TestCollectCountsContainerCollectionErrors(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(writer http.ResponseWriter, request *http.Request) {
		switch request.URL.Path {
		case "/containers/json":
			_, _ = writer.Write([]byte(`[{"Id":"container-1","Names":["/acme-backend.1"],"State":"running"}]`))
		case "/containers/container-1/json", "/containers/container-1/stats":
			http.Error(writer, "collection failed", http.StatusBadGateway)
		default:
			http.NotFound(writer, request)
		}
	}))
	defer server.Close()

	client, err := newDockerClient(server.URL)
	if err != nil {
		t.Fatal(err)
	}
	exporter := &exporter{client: client}
	current := exporter.collect(context.Background())
	if current.scrapeErrors != 2 {
		t.Fatalf("scrapeErrors = %d, want 2", current.scrapeErrors)
	}
	if current.lastErrorMessage != "docker_container_collection_failed" {
		t.Fatalf("lastErrorMessage = %q, want container collection failure", current.lastErrorMessage)
	}
}

func TestCollectTracksOOMKillsAndNonZeroExits(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(writer http.ResponseWriter, request *http.Request) {
		switch request.URL.Path {
		case "/containers/json":
			_, _ = writer.Write([]byte(`[{"Id":"c1","Names":["/acme-backend.web.1"],"State":"exited"},{"Id":"c2","Names":["/zatca-daemon"],"State":"exited"}]`))
		case "/containers/c1/json":
			_, _ = writer.Write([]byte(`{"RestartCount":2,"State":{"Status":"exited","Running":false,"OOMKilled":true,"ExitCode":137,"FinishedAt":"2026-12-03T10:00:00Z"}}`))
		case "/containers/c2/json":
			_, _ = writer.Write([]byte(`{"RestartCount":1,"State":{"Status":"exited","Running":false,"OOMKilled":false,"ExitCode":2,"FinishedAt":"2026-12-03T10:01:00Z"}}`))
		default:
			http.NotFound(writer, request)
		}
	}))
	defer server.Close()

	client, err := newDockerClient(server.URL)
	if err != nil {
		t.Fatal(err)
	}
	var events bytes.Buffer
	exp := &exporter{
		client:   client,
		eventOut: &events,
		snapshot: snapshot{
			roles:        emptyRolesMap(),
			oomKills:     emptyRoleCounters(),
			nonZeroExits: emptyRoleCounters(),
		},
	}

	snap := exp.collect(context.Background())
	if snap.roles["backend"].oomKilled != 1 || snap.oomKills["backend"] != 1 {
		t.Fatalf("backend oom metrics = gauge:%d counter:%d, want 1/1", snap.roles["backend"].oomKilled, snap.oomKills["backend"])
	}
	if snap.roles["backend"].exitedNonZero != 1 || snap.nonZeroExits["backend"] != 1 {
		t.Fatalf("backend nonzero exit metrics = gauge:%d counter:%d, want 1/1", snap.roles["backend"].exitedNonZero, snap.nonZeroExits["backend"])
	}
	if snap.roles["zatca"].exitedNonZero != 1 || snap.nonZeroExits["zatca"] != 1 {
		t.Fatalf("zatca nonzero exit metrics = gauge:%d counter:%d, want 1/1", snap.roles["zatca"].exitedNonZero, snap.nonZeroExits["zatca"])
	}

	// Second poll with unchanged state must not duplicate counters or events.
	eventsBefore := events.Len()
	snap2 := exp.collect(context.Background())
	if snap2.oomKills["backend"] != 1 || snap2.nonZeroExits["backend"] != 1 {
		t.Fatalf("repeated poll duplicated crash counters: oom=%d exit=%d", snap2.oomKills["backend"], snap2.nonZeroExits["backend"])
	}
	if events.Len() != eventsBefore {
		t.Fatalf("repeated poll emitted duplicate lifecycle events")
	}

	// Verify emitted JSON lines are structured lifecycle records.
	lines := strings.Split(strings.TrimSpace(events.String()), "\n")
	if len(lines) != 3 {
		t.Fatalf("emitted %d lifecycle events, want 3: %s", len(lines), events.String())
	}
	var parsed []lifecycleEvent
	for _, line := range lines {
		var ev lifecycleEvent
		if err := json.Unmarshal([]byte(line), &ev); err != nil {
			t.Fatalf("unmarshal event %q: %v", line, err)
		}
		parsed = append(parsed, ev)
	}
	if parsed[0].EventType != "container.oom_killed" || parsed[0].Tenant != "acme" || parsed[0].ResourceType != "backend" {
		t.Fatalf("unexpected first lifecycle event: %+v", parsed[0])
	}

	// Verify Prometheus exposition includes the new metrics.
	rec := httptest.NewRecorder()
	exp.metricsHandler(rec, httptest.NewRequest(http.MethodGet, "/metrics", nil))
	body := rec.Body.String()
	for _, metric := range []string{
		`ifritah_container_oom_killed{container_role="backend"} 1`,
		`ifritah_container_oom_kills_total{container_role="backend"} 1`,
		`ifritah_container_exited_nonzero{container_role="zatca"} 1`,
		`ifritah_container_nonzero_exits_total{container_role="zatca"} 1`,
	} {
		if !strings.Contains(body, metric) {
			t.Fatalf("metrics output missing %q", metric)
		}
	}
}

func TestHandleDockerEventStreamsCrashAndIgnoresCleanExit(t *testing.T) {
	var events bytes.Buffer
	exp := &exporter{
		eventOut: &events,
		snapshot: snapshot{
			roles:        emptyRolesMap(),
			oomKills:     emptyRoleCounters(),
			nonZeroExits: emptyRoleCounters(),
		},
	}

	// Clean exit (exitCode=0) must not increment crash counter.
	exp.handleDockerEvent(dockerEvent{
		Type:   "container",
		Action: "die",
		Actor: struct {
			ID         string            `json:"ID"`
			Attributes map[string]string `json:"Attributes"`
		}{
			ID:         "clean-1",
			Attributes: map[string]string{"name": "acme-frontend.web.1", "exitCode": "0"},
		},
	})
	if exp.snapshot.nonZeroExits["frontend"] != 0 || events.Len() != 0 {
		t.Fatalf("clean exit should not emit crash event or increment counter")
	}

	// OOM and non-zero die events must increment and emit immediately.
	exp.handleDockerEvent(dockerEvent{
		Type:   "container",
		Action: "oom",
		Time:   1700000000,
		Actor: struct {
			ID         string            `json:"ID"`
			Attributes map[string]string `json:"Attributes"`
		}{
			ID:         "oom-1",
			Attributes: map[string]string{"name": "acme-backend.web.1"},
		},
	})
	exp.handleDockerEvent(dockerEvent{
		Type:   "container",
		Action: "die",
		Time:   1700000001,
		Actor: struct {
			ID         string            `json:"ID"`
			Attributes map[string]string `json:"Attributes"`
		}{
			ID:         "oom-1",
			Attributes: map[string]string{"name": "acme-backend.web.1", "exitCode": "137"},
		},
	})
	if exp.snapshot.oomKills["backend"] != 1 || exp.snapshot.nonZeroExits["backend"] != 1 {
		t.Fatalf("docker event counters = oom:%d exit:%d, want 1/1", exp.snapshot.oomKills["backend"], exp.snapshot.nonZeroExits["backend"])
	}
	if !strings.Contains(events.String(), `"error_type":"exit_code_137"`) {
		t.Fatalf("expected exit_code_137 event, got: %s", events.String())
	}
}

func TestConcurrentCollectHandleEventAndMetricsNoRace(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(writer http.ResponseWriter, request *http.Request) {
		switch request.URL.Path {
		case "/containers/json":
			_, _ = writer.Write([]byte(`[{"Id":"c1","Names":["/acme-backend.web.1"],"State":"exited"}]`))
		case "/containers/c1/json":
			_, _ = writer.Write([]byte(`{"RestartCount":1,"State":{"Status":"exited","Running":false,"OOMKilled":true,"ExitCode":137,"FinishedAt":"2026-12-03T10:00:00Z"}}`))
		default:
			http.NotFound(writer, request)
		}
	}))
	defer server.Close()

	client, err := newDockerClient(server.URL)
	if err != nil {
		t.Fatal(err)
	}
	var events bytes.Buffer
	exp := &exporter{
		client:   client,
		eventOut: &events,
		snapshot: snapshot{
			roles:        emptyRolesMap(),
			oomKills:     emptyRoleCounters(),
			nonZeroExits: emptyRoleCounters(),
		},
	}

	done := make(chan struct{}, 3)
	go func() {
		defer func() { done <- struct{}{} }()
		for i := 0; i < 40; i++ {
			exp.collect(context.Background())
		}
	}()
	go func() {
		defer func() { done <- struct{}{} }()
		for i := 0; i < 80; i++ {
			exp.handleDockerEvent(dockerEvent{
				Type:   "container",
				Action: "oom",
				Actor: struct {
					ID         string            `json:"ID"`
					Attributes map[string]string `json:"Attributes"`
				}{
					ID:         "c1",
					Attributes: map[string]string{"name": "acme-backend.web.1"},
				},
			})
			exp.handleDockerEvent(dockerEvent{
				Type:   "container",
				Action: "die",
				Actor: struct {
					ID         string            `json:"ID"`
					Attributes map[string]string `json:"Attributes"`
				}{
					ID:         "c1",
					Attributes: map[string]string{"name": "acme-backend.web.1", "exitCode": "137"},
				},
			})
		}
	}()
	go func() {
		defer func() { done <- struct{}{} }()
		for i := 0; i < 80; i++ {
			rec := httptest.NewRecorder()
			exp.metricsHandler(rec, httptest.NewRequest(http.MethodGet, "/metrics", nil))
			if rec.Code != http.StatusOK {
				t.Errorf("metricsHandler status = %d", rec.Code)
			}
		}
	}()
	for i := 0; i < 3; i++ {
		<-done
	}
}
