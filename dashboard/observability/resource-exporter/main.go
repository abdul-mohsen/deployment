package main

import (
	"bufio"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"log"
	"net/http"
	"net/url"
	"os"
	"os/signal"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"
)

const (
	defaultDockerAPIURL = "http://docker-api-filter-openobserve:2375"
	defaultListenAddr   = ":8080"
	defaultPollInterval = 15 * time.Second
	maxResponseBytes    = 4 * 1024 * 1024
)

var (
	approvedRoles          = []string{"backend", "frontend", "dashboard", "zatca", "nats", "dokku"}
	tenantContainerPattern = regexp.MustCompile(`^/?([a-z0-9][a-z0-9-]{0,61})-(backend|frontend)(?:\.[A-Za-z0-9_.-]+)?$`)
	zatcaContainerPattern  = regexp.MustCompile(`^/?zatca-daemon(?:[-.][a-z0-9-]+)?$`)
	natsContainerPattern   = regexp.MustCompile(`^/?nats(?:[-.][a-z0-9-]+)?$`)
	dokkuContainerPattern  = regexp.MustCompile(`^/?dokku$`)
	exitCodePattern        = regexp.MustCompile(`^[0-9]{1,5}$`)
)

type containerSummary struct {
	ID     string            `json:"Id"`
	Names  []string          `json:"Names"`
	State  string            `json:"State"`
	Labels map[string]string `json:"Labels"`
}

type containerInspect struct {
	RestartCount int `json:"RestartCount"`
	State        struct {
		Status     string `json:"Status"`
		Running    bool   `json:"Running"`
		OOMKilled  bool   `json:"OOMKilled"`
		ExitCode   int    `json:"ExitCode"`
		FinishedAt string `json:"FinishedAt"`
	} `json:"State"`
}

type dockerEvent struct {
	Type   string `json:"Type"`
	Action string `json:"Action"`
	Time   int64  `json:"time"`
	Actor  struct {
		ID         string            `json:"ID"`
		Attributes map[string]string `json:"Attributes"`
	} `json:"Actor"`
}

type lifecycleEvent struct {
	EventTime    string `json:"event_time"`
	EventType    string `json:"event_type"`
	Severity     string `json:"severity"`
	Component    string `json:"component"`
	Operation    string `json:"operation"`
	Outcome      string `json:"outcome"`
	ErrorCode    string `json:"error_code"`
	ErrorType    string `json:"error_type"`
	ResourceType string `json:"resource_type"`
	Tenant       string `json:"tenant,omitempty"`
}

type observedState struct {
	restartCount int
	oomKilled    bool
	exitCode     int
	finishedAt   string
	exited       bool
}

type cpuUsage struct {
	TotalUsage uint64 `json:"total_usage"`
}

type cpuStats struct {
	CPUUsage       cpuUsage `json:"cpu_usage"`
	SystemCPUUsage uint64   `json:"system_cpu_usage"`
	OnlineCPUs     uint32   `json:"online_cpus"`
}

type memoryStats struct {
	Usage uint64            `json:"usage"`
	Stats map[string]uint64 `json:"stats"`
}

type networkStats struct {
	RxBytes uint64 `json:"rx_bytes"`
	TxBytes uint64 `json:"tx_bytes"`
}

type containerStats struct {
	CPUStats    cpuStats                `json:"cpu_stats"`
	PreCPUStats cpuStats                `json:"precpu_stats"`
	MemoryStats memoryStats             `json:"memory_stats"`
	Networks    map[string]networkStats `json:"networks"`
}

type roleMetrics struct {
	cpuRatio       float64
	memoryBytes    uint64
	restarts       uint64
	networkRxBytes uint64
	networkTxBytes uint64
	running        uint64
	containers     uint64
	oomKilled      uint64
	exitedNonZero  uint64
}

type snapshot struct {
	roles            map[string]roleMetrics
	oomKills         map[string]uint64
	nonZeroExits     map[string]uint64
	allowlisted      uint64
	scrapeErrors     uint64
	lastSuccess      time.Time
	lastErrorUnix    int64
	lastErrorMessage string
}

type dockerClient struct {
	baseURL      string
	client       *http.Client
	streamClient *http.Client
}

func newDockerClient(rawURL string) (*dockerClient, error) {
	parsed, err := url.Parse(rawURL)
	if err != nil || parsed.Scheme == "" || parsed.Host == "" {
		return nil, fmt.Errorf("invalid Docker API URL")
	}
	return &dockerClient{
		baseURL: strings.TrimRight(parsed.String(), "/"),
		client:  &http.Client{Timeout: 5 * time.Second},
		streamClient: &http.Client{
			Transport: &http.Transport{
				ResponseHeaderTimeout: 10 * time.Second,
			},
		},
	}, nil
}

func (c *dockerClient) get(ctx context.Context, path string, target any) error {
	request, err := http.NewRequestWithContext(ctx, http.MethodGet, c.baseURL+path, nil)
	if err != nil {
		return err
	}
	response, err := c.client.Do(request)
	if err != nil {
		return err
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK {
		_, _ = io.Copy(io.Discard, io.LimitReader(response.Body, 512))
		return fmt.Errorf("Docker API returned status %d", response.StatusCode)
	}
	body := io.LimitReader(response.Body, maxResponseBytes)
	if err := json.NewDecoder(body).Decode(target); err != nil {
		return fmt.Errorf("decode Docker API response: %w", err)
	}
	return nil
}

func (c *dockerClient) openEvents(ctx context.Context) (io.ReadCloser, error) {
	eventsPath := `/events?filters=` + url.QueryEscape(`{"type":["container"]}`)
	request, err := http.NewRequestWithContext(ctx, http.MethodGet, c.baseURL+eventsPath, nil)
	if err != nil {
		return nil, err
	}
	client := c.streamClient
	if client == nil {
		client = c.client
	}
	response, err := client.Do(request)
	if err != nil {
		return nil, err
	}
	if response.StatusCode != http.StatusOK {
		_, _ = io.Copy(io.Discard, io.LimitReader(response.Body, 512))
		_ = response.Body.Close()
		return nil, fmt.Errorf("Docker events API returned status %d", response.StatusCode)
	}
	return response.Body, nil
}

func (c *dockerClient) list(ctx context.Context) ([]containerSummary, error) {
	var containers []containerSummary
	if err := c.get(ctx, "/containers/json?all=1", &containers); err != nil {
		return nil, err
	}
	return containers, nil
}

func (c *dockerClient) inspect(ctx context.Context, id string) (containerInspect, error) {
	var inspect containerInspect
	err := c.get(ctx, "/containers/"+id+"/json", &inspect)
	return inspect, err
}

func (c *dockerClient) stats(ctx context.Context, id string) (containerStats, error) {
	var stats containerStats
	err := c.get(ctx, "/containers/"+id+"/stats?stream=false", &stats)
	return stats, err
}

func classifyNameAndLabels(names []string, labels map[string]string) (string, string, bool) {
	if labels != nil && labels["com.ifritah.observability"] == "dashboard" {
		return "dashboard", "", true
	}
	if labels != nil {
		appName := labels["com.dokku.app-name"]
		if matches := tenantContainerPattern.FindStringSubmatch(appName); len(matches) == 3 {
			return matches[2], matches[1], true
		}
	}
	for _, rawName := range names {
		name := strings.TrimPrefix(rawName, "/")
		if matches := tenantContainerPattern.FindStringSubmatch(name); len(matches) == 3 {
			return matches[2], matches[1], true
		}
		if zatcaContainerPattern.MatchString(name) {
			return "zatca", "", true
		}
		if natsContainerPattern.MatchString(name) {
			return "nats", "", true
		}
		if dokkuContainerPattern.MatchString(name) {
			return "dokku", "", true
		}
	}
	return "", "", false
}

func roleForContainer(container containerSummary) (string, bool) {
	role, _, ok := classifyNameAndLabels(container.Names, container.Labels)
	return role, ok
}

func emptyRolesMap() map[string]roleMetrics {
	roles := make(map[string]roleMetrics, len(approvedRoles))
	for _, role := range approvedRoles {
		roles[role] = roleMetrics{}
	}
	return roles
}

func emptyRoleCounters() map[string]uint64 {
	counts := make(map[string]uint64, len(approvedRoles))
	for _, role := range approvedRoles {
		counts[role] = 0
	}
	return counts
}

func cloneRolesMap(src map[string]roleMetrics) map[string]roleMetrics {
	roles := emptyRolesMap()
	for role, metrics := range src {
		roles[role] = metrics
	}
	return roles
}

func cloneRoleCounters(src map[string]uint64) map[string]uint64 {
	counts := emptyRoleCounters()
	for role, value := range src {
		counts[role] = value
	}
	return counts
}

func cloneSnapshot(src snapshot) snapshot {
	copied := src
	copied.roles = cloneRolesMap(src.roles)
	copied.oomKills = cloneRoleCounters(src.oomKills)
	copied.nonZeroExits = cloneRoleCounters(src.nonZeroExits)
	return copied
}

type exporter struct {
	client       *dockerClient
	listenAddr   string
	pollInterval time.Duration
	eventOut     io.Writer
	eventMu      sync.Mutex

	mu            sync.RWMutex
	snapshot      snapshot
	observed      map[string]observedState
	eventRecorded map[string]time.Time
}

func newExporter() (*exporter, error) {
	client, err := newDockerClient(envOrDefault("DOCKER_API_URL", defaultDockerAPIURL))
	if err != nil {
		return nil, err
	}
	pollInterval, err := time.ParseDuration(envOrDefault("POLL_INTERVAL", defaultPollInterval.String()))
	if err != nil || pollInterval < time.Second {
		return nil, fmt.Errorf("POLL_INTERVAL must be at least 1s")
	}
	return &exporter{
		client:       client,
		listenAddr:   envOrDefault("LISTEN_ADDR", defaultListenAddr),
		pollInterval: pollInterval,
		eventOut:     os.Stdout,
		snapshot: snapshot{
			roles:        emptyRolesMap(),
			oomKills:     emptyRoleCounters(),
			nonZeroExits: emptyRoleCounters(),
		},
		observed:      make(map[string]observedState),
		eventRecorded: make(map[string]time.Time),
	}, nil
}

func (e *exporter) emitEvent(ev lifecycleEvent) {
	if ev.EventTime == "" {
		ev.EventTime = time.Now().UTC().Format(time.RFC3339Nano)
	}
	encoded, err := json.Marshal(ev)
	if err != nil {
		return
	}
	out := e.eventOut
	if out == nil {
		out = os.Stdout
	}
	e.eventMu.Lock()
	_, _ = out.Write(append(encoded, '\n'))
	e.eventMu.Unlock()
}

func (e *exporter) markEventRecordedLocked(key string, now time.Time) {
	if e.eventRecorded == nil {
		e.eventRecorded = make(map[string]time.Time)
	}
	e.eventRecorded[key] = now
	if len(e.eventRecorded) > 2048 {
		cutoff := now.Add(-2 * time.Minute)
		for k, ts := range e.eventRecorded {
			if ts.Before(cutoff) {
				delete(e.eventRecorded, k)
			}
		}
	}
}

func (e *exporter) recentlyRecordedLocked(key string, now time.Time) bool {
	if e.eventRecorded == nil {
		return false
	}
	ts, ok := e.eventRecorded[key]
	return ok && now.Sub(ts) < 2*time.Minute
}

func (e *exporter) handleDockerEvent(ev dockerEvent) {
	if ev.Type != "container" {
		return
	}
	var names []string
	if ev.Actor.Attributes != nil {
		if name := strings.TrimSpace(ev.Actor.Attributes["name"]); name != "" {
			names = append(names, name)
		}
	}
	role, tenant, ok := classifyNameAndLabels(names, ev.Actor.Attributes)
	if !ok {
		return
	}
	now := time.Now().UTC()
	eventTime := now.Format(time.RFC3339Nano)
	if ev.Time > 0 {
		eventTime = time.Unix(ev.Time, 0).UTC().Format(time.RFC3339Nano)
	}

	switch {
	case ev.Action == "oom":
		e.mu.Lock()
		nextOOM := cloneRoleCounters(e.snapshot.oomKills)
		nextOOM[role]++
		e.snapshot.oomKills = nextOOM
		e.markEventRecordedLocked("oom:"+ev.Actor.ID, now)
		e.mu.Unlock()
		e.emitEvent(lifecycleEvent{
			EventTime:    eventTime,
			EventType:    "container.oom_killed",
			Severity:     "error",
			Component:    "docker",
			Operation:    "container.lifecycle",
			Outcome:      "failure",
			ErrorCode:    "container_oom_killed",
			ErrorType:    "oom_killed",
			ResourceType: role,
			Tenant:       tenant,
		})
	case ev.Action == "die":
		rawCode := ""
		if ev.Actor.Attributes != nil {
			rawCode = strings.TrimSpace(ev.Actor.Attributes["exitCode"])
		}
		if rawCode == "" || rawCode == "0" || !exitCodePattern.MatchString(rawCode) {
			return
		}
		e.mu.Lock()
		nextExits := cloneRoleCounters(e.snapshot.nonZeroExits)
		nextExits[role]++
		e.snapshot.nonZeroExits = nextExits
		e.markEventRecordedLocked("die:"+ev.Actor.ID, now)
		e.mu.Unlock()
		e.emitEvent(lifecycleEvent{
			EventTime:    eventTime,
			EventType:    "container.exited_nonzero",
			Severity:     "error",
			Component:    "docker",
			Operation:    "container.lifecycle",
			Outcome:      "failure",
			ErrorCode:    "container_exit_nonzero",
			ErrorType:    "exit_code_" + rawCode,
			ResourceType: role,
			Tenant:       tenant,
		})
	case ev.Action == "health_status: unhealthy":
		e.emitEvent(lifecycleEvent{
			EventTime:    eventTime,
			EventType:    "container.unhealthy",
			Severity:     "warn",
			Component:    "docker",
			Operation:    "container.lifecycle",
			Outcome:      "degraded",
			ErrorCode:    "container_unhealthy",
			ErrorType:    "health_unhealthy",
			ResourceType: role,
			Tenant:       tenant,
		})
	}
}

func (e *exporter) watchEvents(ctx context.Context) {
	backoff := 2 * time.Second
	for {
		select {
		case <-ctx.Done():
			return
		default:
		}

		stream, err := e.client.openEvents(ctx)
		if err != nil {
			select {
			case <-ctx.Done():
				return
			case <-time.After(backoff):
			}
			if backoff < 30*time.Second {
				backoff *= 2
				if backoff > 30*time.Second {
					backoff = 30 * time.Second
				}
			}
			continue
		}

		backoff = 2 * time.Second
		scanner := bufio.NewScanner(stream)
		scanner.Buffer(make([]byte, 0, 16*1024), 256*1024)
		for scanner.Scan() {
			var ev dockerEvent
			if err := json.Unmarshal(scanner.Bytes(), &ev); err != nil {
				continue
			}
			e.handleDockerEvent(ev)
		}
		_ = stream.Close()

		select {
		case <-ctx.Done():
			return
		case <-time.After(backoff):
		}
	}
}

func (e *exporter) collect(ctx context.Context) snapshot {
	roles := emptyRolesMap()
	containers, err := e.client.list(ctx)
	if err != nil {
		e.mu.Lock()
		e.snapshot.scrapeErrors++
		e.snapshot.lastErrorUnix = time.Now().Unix()
		e.snapshot.lastErrorMessage = "docker_list_failed"
		current := cloneSnapshot(e.snapshot)
		e.mu.Unlock()
		return current
	}

	now := time.Now().UTC()
	var allowlisted uint64
	var pollErrors uint64
	seenIDs := make(map[string]struct{}, len(containers))
	var pendingEvents []lifecycleEvent
	newOOMKills := make(map[string]uint64)
	newNonZeroExits := make(map[string]uint64)
	nextObserved := make(map[string]observedState, len(containers))

	e.mu.RLock()
	prevObserved := make(map[string]observedState, len(e.observed))
	for k, v := range e.observed {
		prevObserved[k] = v
	}
	e.mu.RUnlock()

	for _, container := range containers {
		role, tenant, ok := classifyNameAndLabels(container.Names, container.Labels)
		if !ok {
			continue
		}
		allowlisted++
		seenIDs[container.ID] = struct{}{}
		current := roles[role]
		current.containers++

		inspect, inspectErr := e.client.inspect(ctx, container.ID)
		if inspectErr == nil {
			current.restarts += uint64(maxInt(inspect.RestartCount, 0))
			if inspect.State.Running {
				current.running++
			}
			if inspect.State.OOMKilled {
				current.oomKilled++
			}
			exitedNonZero := !inspect.State.Running && inspect.State.ExitCode != 0
			if exitedNonZero {
				current.exitedNonZero++
			}

			prev, hadPrev := prevObserved[container.ID]
			stateNow := observedState{
				restartCount: inspect.RestartCount,
				oomKilled:    inspect.State.OOMKilled,
				exitCode:     inspect.State.ExitCode,
				finishedAt:   inspect.State.FinishedAt,
				exited:       exitedNonZero,
			}
			nextObserved[container.ID] = stateNow

			e.mu.RLock()
			oomAlreadyLogged := e.recentlyRecordedLocked("oom:"+container.ID, now)
			dieAlreadyLogged := e.recentlyRecordedLocked("die:"+container.ID, now)
			e.mu.RUnlock()

			if inspect.State.OOMKilled && (!hadPrev || !prev.oomKilled || (inspect.State.FinishedAt != "" && inspect.State.FinishedAt != prev.finishedAt)) && !oomAlreadyLogged {
				newOOMKills[role]++
				pendingEvents = append(pendingEvents, lifecycleEvent{
					EventTime:    now.Format(time.RFC3339Nano),
					EventType:    "container.oom_killed",
					Severity:     "error",
					Component:    "docker",
					Operation:    "container.lifecycle",
					Outcome:      "failure",
					ErrorCode:    "container_oom_killed",
					ErrorType:    "oom_killed",
					ResourceType: role,
					Tenant:       tenant,
				})
			}
			if exitedNonZero && (!hadPrev || !prev.exited || (inspect.State.FinishedAt != "" && inspect.State.FinishedAt != prev.finishedAt)) && !dieAlreadyLogged {
				newNonZeroExits[role]++
				pendingEvents = append(pendingEvents, lifecycleEvent{
					EventTime:    now.Format(time.RFC3339Nano),
					EventType:    "container.exited_nonzero",
					Severity:     "error",
					Component:    "docker",
					Operation:    "container.lifecycle",
					Outcome:      "failure",
					ErrorCode:    "container_exit_nonzero",
					ErrorType:    "exit_code_" + strconv.Itoa(inspect.State.ExitCode),
					ResourceType: role,
					Tenant:       tenant,
				})
			}
			if hadPrev && inspect.RestartCount > prev.restartCount {
				pendingEvents = append(pendingEvents, lifecycleEvent{
					EventTime:    now.Format(time.RFC3339Nano),
					EventType:    "container.restarted",
					Severity:     "warn",
					Component:    "docker",
					Operation:    "container.lifecycle",
					Outcome:      "degraded",
					ErrorCode:    "container_restart_detected",
					ErrorType:    "restart_detected",
					ResourceType: role,
					Tenant:       tenant,
				})
			}
		} else {
			pollErrors++
			if strings.EqualFold(container.State, "running") {
				current.running++
			}
		}

		if !strings.EqualFold(container.State, "running") {
			roles[role] = current
			continue
		}
		stats, statsErr := e.client.stats(ctx, container.ID)
		if statsErr != nil {
			pollErrors++
			roles[role] = current
			continue
		}
		current.cpuRatio += cpuRatio(stats)
		current.memoryBytes += workingSetBytes(stats.MemoryStats)
		for _, network := range stats.Networks {
			current.networkRxBytes += network.RxBytes
			current.networkTxBytes += network.TxBytes
		}
		roles[role] = current
	}

	e.mu.Lock()
	oomCopy := cloneRoleCounters(e.snapshot.oomKills)
	for role, delta := range newOOMKills {
		oomCopy[role] += delta
	}
	nonZeroCopy := cloneRoleCounters(e.snapshot.nonZeroExits)
	for role, delta := range newNonZeroExits {
		nonZeroCopy[role] += delta
	}
	current := snapshot{
		roles:            roles,
		oomKills:         oomCopy,
		nonZeroExits:     nonZeroCopy,
		allowlisted:      allowlisted,
		lastSuccess:      now,
		scrapeErrors:     e.snapshot.scrapeErrors,
		lastErrorUnix:    e.snapshot.lastErrorUnix,
		lastErrorMessage: e.snapshot.lastErrorMessage,
	}
	if pollErrors > 0 {
		current.scrapeErrors += pollErrors
		current.lastErrorUnix = now.Unix()
		current.lastErrorMessage = "docker_container_collection_failed"
	}
	e.snapshot = current
	e.observed = nextObserved
	returned := cloneSnapshot(current)
	e.mu.Unlock()

	for _, ev := range pendingEvents {
		e.emitEvent(ev)
	}
	return returned
}

func cpuRatio(stats containerStats) float64 {
	if stats.CPUStats.CPUUsage.TotalUsage < stats.PreCPUStats.CPUUsage.TotalUsage ||
		stats.CPUStats.SystemCPUUsage < stats.PreCPUStats.SystemCPUUsage {
		return 0
	}
	cpuDelta := float64(stats.CPUStats.CPUUsage.TotalUsage - stats.PreCPUStats.CPUUsage.TotalUsage)
	systemDelta := float64(stats.CPUStats.SystemCPUUsage - stats.PreCPUStats.SystemCPUUsage)
	if cpuDelta <= 0 || systemDelta <= 0 {
		return 0
	}
	cpus := stats.CPUStats.OnlineCPUs
	if cpus == 0 {
		cpus = 1
	}
	return (cpuDelta / systemDelta) * float64(cpus)
}

func workingSetBytes(stats memoryStats) uint64 {
	cache := stats.Stats["cache"]
	if cache >= stats.Usage {
		return 0
	}
	return stats.Usage - cache
}

func maxInt(left, right int) int {
	if left > right {
		return left
	}
	return right
}

func (e *exporter) poll(ctx context.Context) {
	e.collect(ctx)
	ticker := time.NewTicker(e.pollInterval)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			pollCtx, cancel := context.WithTimeout(ctx, 10*time.Second)
			e.collect(pollCtx)
			cancel()
		}
	}
}

func (e *exporter) metricsHandler(w http.ResponseWriter, _ *http.Request) {
	e.mu.RLock()
	current := cloneSnapshot(e.snapshot)
	e.mu.RUnlock()

	var builder strings.Builder
	builder.WriteString("# HELP ifritah_resource_exporter_up Whether the resource exporter is running.\n")
	builder.WriteString("# TYPE ifritah_resource_exporter_up gauge\nifritah_resource_exporter_up 1\n")
	builder.WriteString("# HELP ifritah_resource_exporter_allowlisted_containers Number of explicitly allow-listed containers seen in the last poll.\n")
	builder.WriteString("# TYPE ifritah_resource_exporter_allowlisted_containers gauge\n")
	fmt.Fprintf(&builder, "ifritah_resource_exporter_allowlisted_containers %d\n", current.allowlisted)
	builder.WriteString("# HELP ifritah_resource_exporter_scrape_errors_total Docker API collection failures.\n")
	builder.WriteString("# TYPE ifritah_resource_exporter_scrape_errors_total counter\n")
	fmt.Fprintf(&builder, "ifritah_resource_exporter_scrape_errors_total %d\n", current.scrapeErrors)
	builder.WriteString("# HELP ifritah_resource_exporter_last_success_timestamp_seconds Last successful Docker API collection time.\n")
	builder.WriteString("# TYPE ifritah_resource_exporter_last_success_timestamp_seconds gauge\n")
	if !current.lastSuccess.IsZero() {
		fmt.Fprintf(&builder, "ifritah_resource_exporter_last_success_timestamp_seconds %d\n", current.lastSuccess.Unix())
	}
	builder.WriteString("# HELP ifritah_container_cpu_usage_ratio Aggregate Docker CPU usage ratio by approved container role.\n")
	builder.WriteString("# TYPE ifritah_container_cpu_usage_ratio gauge\n")
	builder.WriteString("# HELP ifritah_container_memory_working_set_bytes Aggregate Docker working set by approved container role.\n")
	builder.WriteString("# TYPE ifritah_container_memory_working_set_bytes gauge\n")
	builder.WriteString("# HELP ifritah_container_restarts_total Aggregate Docker restart count by approved container role.\n")
	builder.WriteString("# TYPE ifritah_container_restarts_total counter\n")
	builder.WriteString("# HELP ifritah_container_network_receive_bytes_total Aggregate Docker received bytes by approved container role.\n")
	builder.WriteString("# TYPE ifritah_container_network_receive_bytes_total counter\n")
	builder.WriteString("# HELP ifritah_container_network_transmit_bytes_total Aggregate Docker transmitted bytes by approved container role.\n")
	builder.WriteString("# TYPE ifritah_container_network_transmit_bytes_total counter\n")
	builder.WriteString("# HELP ifritah_container_running Number of running allow-listed containers by approved role.\n")
	builder.WriteString("# TYPE ifritah_container_running gauge\n")
	builder.WriteString("# HELP ifritah_container_count Number of allow-listed containers by approved role.\n")
	builder.WriteString("# TYPE ifritah_container_count gauge\n")
	builder.WriteString("# HELP ifritah_container_oom_killed Number of allow-listed containers whose last state reported OOMKilled.\n")
	builder.WriteString("# TYPE ifritah_container_oom_killed gauge\n")
	builder.WriteString("# HELP ifritah_container_exited_nonzero Number of allow-listed containers currently exited with a non-zero exit code.\n")
	builder.WriteString("# TYPE ifritah_container_exited_nonzero gauge\n")
	builder.WriteString("# HELP ifritah_container_oom_kills_total Cumulative OOM kills observed across allow-listed containers by approved role.\n")
	builder.WriteString("# TYPE ifritah_container_oom_kills_total counter\n")
	builder.WriteString("# HELP ifritah_container_nonzero_exits_total Cumulative non-zero container exits observed across allow-listed containers by approved role.\n")
	builder.WriteString("# TYPE ifritah_container_nonzero_exits_total counter\n")
	for _, role := range approvedRoles {
		values := current.roles[role]
		label := fmt.Sprintf(`{container_role=%q}`, role)
		fmt.Fprintf(&builder, "ifritah_container_cpu_usage_ratio%s %.6f\n", label, values.cpuRatio)
		fmt.Fprintf(&builder, "ifritah_container_memory_working_set_bytes%s %d\n", label, values.memoryBytes)
		fmt.Fprintf(&builder, "ifritah_container_restarts_total%s %d\n", label, values.restarts)
		fmt.Fprintf(&builder, "ifritah_container_network_receive_bytes_total%s %d\n", label, values.networkRxBytes)
		fmt.Fprintf(&builder, "ifritah_container_network_transmit_bytes_total%s %d\n", label, values.networkTxBytes)
		fmt.Fprintf(&builder, "ifritah_container_running%s %d\n", label, values.running)
		fmt.Fprintf(&builder, "ifritah_container_count%s %d\n", label, values.containers)
		fmt.Fprintf(&builder, "ifritah_container_oom_killed%s %d\n", label, values.oomKilled)
		fmt.Fprintf(&builder, "ifritah_container_exited_nonzero%s %d\n", label, values.exitedNonZero)
		fmt.Fprintf(&builder, "ifritah_container_oom_kills_total%s %d\n", label, current.oomKills[role])
		fmt.Fprintf(&builder, "ifritah_container_nonzero_exits_total%s %d\n", label, current.nonZeroExits[role])
	}

	w.Header().Set("Content-Type", "text/plain; version=0.0.4")
	_, _ = w.Write([]byte(builder.String()))
}

func healthHandler(w http.ResponseWriter, _ *http.Request) {
	w.Header().Set("Content-Type", "application/json")
	_, _ = w.Write([]byte(`{"status":"ok"}`))
}

func (e *exporter) run(ctx context.Context) error {
	mux := http.NewServeMux()
	mux.HandleFunc("/metrics", e.metricsHandler)
	mux.HandleFunc("/healthz", healthHandler)
	mux.HandleFunc("/readyz", healthHandler)
	server := &http.Server{
		Addr:              e.listenAddr,
		Handler:           mux,
		ReadHeaderTimeout: 5 * time.Second,
		IdleTimeout:       30 * time.Second,
	}

	go e.poll(ctx)
	go e.watchEvents(ctx)
	errCh := make(chan error, 1)
	go func() { errCh <- server.ListenAndServe() }()

	select {
	case <-ctx.Done():
	case err := <-errCh:
		if err != nil && err != http.ErrServerClosed {
			return err
		}
	}
	shutdownCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	return server.Shutdown(shutdownCtx)
}

func envOrDefault(name, fallback string) string {
	if value := strings.TrimSpace(os.Getenv(name)); value != "" {
		return value
	}
	return fallback
}

func main() {
	if len(os.Args) > 1 && os.Args[1] == "--healthcheck" {
		response, err := http.Get("http://127.0.0.1:8080/healthz")
		if err != nil || response.StatusCode != http.StatusOK {
			os.Exit(1)
		}
		_ = response.Body.Close()
		return
	}

	exporter, err := newExporter()
	if err != nil {
		log.Fatal(err)
	}
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	if err := exporter.run(ctx); err != nil {
		log.Fatal(err)
	}
}
