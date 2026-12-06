package web

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/abdul-mohsen/deployment/dashboard/internal/logbuf"
)

func TestTenantActivityClearRequiresAuth(t *testing.T) {
	h := activityTestRouter(t, logbuf.New(10))
	req := httptest.NewRequest(http.MethodPost, "/api/tenants/acme/activity/clear", nil)
	rr := httptest.NewRecorder()
	h.ServeHTTP(rr, req)

	if rr.Code < http.StatusMultipleChoices || rr.Code >= http.StatusBadRequest {
		t.Fatalf("expected auth redirect, got %d", rr.Code)
	}
}

func TestTenantActivityClearRejectsInvalidName(t *testing.T) {
	h := activityTestRouter(t, logbuf.New(10))
	cookie := authenticate(t, h)
	if cookie == nil {
		t.Fatal("could not obtain session cookie")
	}
	req := httptest.NewRequest(http.MethodPost, "/api/tenants/not%20a%20tenant/activity/clear", nil)
	req.AddCookie(cookie)
	rr := httptest.NewRecorder()
	h.ServeHTTP(rr, req)

	if rr.Code != http.StatusBadRequest {
		t.Fatalf("expected 400, got %d: %s", rr.Code, rr.Body.String())
	}
}

func TestTenantActivityClearRemovesPersistedEntries(t *testing.T) {
	dir := t.TempDir()
	store, err := logbuf.NewPersistent(20, dir)
	if err != nil {
		t.Fatalf("create persistent store: %v", err)
	}
	if err := store.Append(activityKey("tenant", "anime8"), "old stale log line"); err != nil {
		t.Fatalf("append anime8: %v", err)
	}
	if err := store.Append(activityKey("tenant", "other"), "keep other tenant"); err != nil {
		t.Fatalf("append other: %v", err)
	}

	h := activityTestRouter(t, store)
	cookie := authenticate(t, h)
	if cookie == nil {
		t.Fatal("could not obtain session cookie")
	}

	req := httptest.NewRequest(http.MethodPost, "/api/tenants/anime8/activity/clear", nil)
	req.AddCookie(cookie)
	rr := httptest.NewRecorder()
	h.ServeHTTP(rr, req)

	if rr.Code != http.StatusOK {
		t.Fatalf("expected 200, got %d: %s", rr.Code, rr.Body.String())
	}
	var resp struct {
		Cleared bool `json:"cleared"`
	}
	if err := json.Unmarshal(rr.Body.Bytes(), &resp); err != nil {
		t.Fatalf("decode clear response: %v", err)
	}
	if !resp.Cleared {
		t.Fatalf("expected cleared=true, got %+v", resp)
	}

	// GET endpoint immediately returns an empty array.
	getReq := httptest.NewRequest(http.MethodGet, "/api/tenants/anime8/activity", nil)
	getReq.AddCookie(cookie)
	getRR := httptest.NewRecorder()
	h.ServeHTTP(getRR, getReq)
	if getRR.Code != http.StatusOK {
		t.Fatalf("GET after clear returned %d: %s", getRR.Code, getRR.Body.String())
	}
	var getBody struct {
		Entries []logbuf.Entry `json:"entries"`
	}
	if err := json.Unmarshal(getRR.Body.Bytes(), &getBody); err != nil {
		t.Fatalf("decode GET response: %v", err)
	}
	if len(getBody.Entries) != 0 {
		t.Fatalf("expected empty entries after clear, got %+v", getBody.Entries)
	}

	// Fresh reload from disk confirms the cleared tenant log is gone and sibling survives.
	reloaded, err := logbuf.NewPersistent(20, dir)
	if err != nil {
		t.Fatalf("reload persistent store: %v", err)
	}
	if got := reloaded.Snapshot(activityKey("tenant", "anime8")); len(got) != 0 {
		t.Fatalf("reloaded anime8 entries = %+v, want empty", got)
	}
	if got := reloaded.Snapshot(activityKey("tenant", "other")); len(got) != 1 || got[0].Line != "keep other tenant" {
		t.Fatalf("reloaded other entries = %+v, want sibling preserved", got)
	}
}

func TestScriptActivityClearAuthValidationAndPersistence(t *testing.T) {
	dir := t.TempDir()
	store, err := logbuf.NewPersistent(20, dir)
	if err != nil {
		t.Fatalf("create persistent store: %v", err)
	}
	if err := store.Append(activityKey("script", "update-tenant"), "old update line"); err != nil {
		t.Fatalf("append script activity: %v", err)
	}

	h := activityTestRouter(t, store)

	// Unauthenticated request redirects.
	unauthReq := httptest.NewRequest(http.MethodPost, "/api/scripts/update-tenant/activity/clear", nil)
	unauthRR := httptest.NewRecorder()
	h.ServeHTTP(unauthRR, unauthReq)
	if unauthRR.Code < http.StatusMultipleChoices || unauthRR.Code >= http.StatusBadRequest {
		t.Fatalf("expected auth redirect, got %d", unauthRR.Code)
	}

	cookie := authenticate(t, h)
	if cookie == nil {
		t.Fatal("could not obtain session cookie")
	}

	// Unknown script returns 404.
	missingReq := httptest.NewRequest(http.MethodPost, "/api/scripts/does-not-exist/activity/clear", nil)
	missingReq.AddCookie(cookie)
	missingRR := httptest.NewRecorder()
	h.ServeHTTP(missingRR, missingReq)
	if missingRR.Code != http.StatusNotFound {
		t.Fatalf("expected 404 for unknown script, got %d: %s", missingRR.Code, missingRR.Body.String())
	}

	// Valid script slug clears both memory and disk.
	clearReq := httptest.NewRequest(http.MethodPost, "/api/scripts/update-tenant/activity/clear", nil)
	clearReq.AddCookie(cookie)
	clearRR := httptest.NewRecorder()
	h.ServeHTTP(clearRR, clearReq)
	if clearRR.Code != http.StatusOK {
		t.Fatalf("expected 200, got %d: %s", clearRR.Code, clearRR.Body.String())
	}
	var resp struct {
		Cleared bool `json:"cleared"`
	}
	if err := json.Unmarshal(clearRR.Body.Bytes(), &resp); err != nil || !resp.Cleared {
		t.Fatalf("unexpected clear body %q (err=%v)", clearRR.Body.String(), err)
	}

	reloaded, err := logbuf.NewPersistent(20, dir)
	if err != nil {
		t.Fatalf("reload persistent store: %v", err)
	}
	if got := reloaded.Snapshot(activityKey("script", "update-tenant")); len(got) != 0 {
		t.Fatalf("reloaded script entries = %+v, want empty", got)
	}
}

type flushRecorder struct {
	bytes.Buffer
	flushes int
}

func (f *flushRecorder) Flush() {
	f.flushes++
}

func TestWriteSSEEventHandlesMultilinePayloadsAndFlushes(t *testing.T) {
	rec := &flushRecorder{}
	if err := writeSSEEvent(rec, "error", "first line\r\n\x1b[31msecond line\x1b[0m\nthird line"); err != nil {
		t.Fatalf("writeSSEEvent(error): %v", err)
	}
	want := "event: error\ndata: first line\ndata: second line\ndata: third line\n\n"
	if rec.String() != want {
		t.Fatalf("writeSSEEvent() =\n%q\nwant:\n%q", rec.String(), want)
	}
	if rec.flushes != 1 {
		t.Fatalf("expected 1 flush, got %d", rec.flushes)
	}

	rec.Reset()
	if err := writeSSEEvent(rec, "", "plain line 1\nplain line 2"); err != nil {
		t.Fatalf("writeSSEEvent(unnamed): %v", err)
	}
	wantUnnamed := "data: plain line 1\ndata: plain line 2\n\n"
	if rec.String() != wantUnnamed {
		t.Fatalf("unnamed writeSSEEvent() = %q, want %q", rec.String(), wantUnnamed)
	}
}

func TestFinishSSERunRecordsCancelDiagnosticsAndMultilineErrors(t *testing.T) {
	store := logbuf.New(50)
	s := &server{logs: store}

	reqCtx, cancelReq := context.WithCancel(context.Background())
	cancelReq()

	rr := httptest.NewRecorder()
	keys := []string{activityKey("script", "update-tenant"), activityKey("tenant", "anime8")}
	s.finishSSERun(rr, reqCtx, reqCtx, keys, "run update-tenant", time.Now().Add(-2*time.Second), errors.New("line 1\nline 2"))

	body := rr.Body.String()
	wantSSE := "event: error\ndata: line 1\ndata: line 2\n\nevent: done\ndata: end\n\n"
	if body != wantSSE {
		t.Fatalf("SSE body =\n%q\nwant:\n%q", body, wantSSE)
	}

	for _, key := range keys {
		dump := store.Dump(key)
		for _, want := range []string{
			"stream closed by browser or proxy before script completed",
			"ERROR: line 1\nline 2",
			"--- run update-tenant failed (",
		} {
			if !strings.Contains(dump, want) {
				t.Errorf("activity %s missing %q:\n%s", key, want, dump)
			}
		}
	}
}

func TestTenantTemplateExposesClearRefreshControlsAndResilientSSE(t *testing.T) {
	markup := renderTenantTemplateForTest(t)
	for _, want := range []string{
		`id="tenant-refresh-out" type="button" class="btn btn-secondary btn-sm"`,
		`id="tenant-clear-out" type="button" class="btn btn-secondary btn-sm"`,
		`/api/tenants/' + encodeURIComponent(tenant) + '/activity/clear`,
		`Ready — activity log cleared.`,
		`ln.startsWith(':')`,
		`✖ FAILED: `,
		`Operation stream interrupted:`,
		`loadActivity(true`,
		`clearActivityPromise`,
		`activityEpoch`,
		`fromDisconnect: true`,
	} {
		if !strings.Contains(markup, want) {
			t.Errorf("tenant.html missing %q", want)
		}
	}
}

func TestScriptTemplateClearsServerActivityAndCommandRunHandlesKeepalives(t *testing.T) {
	scriptHTML := embeddedTemplate(t, "script.html")
	for _, want := range []string{
		`/api/scripts/{{.Slug}}/activity/clear`,
		`loadScriptActivity(true`,
		`clearPromise`,
		`outputEpoch`,
		`fromDisconnect: true`,
	} {
		if !strings.Contains(scriptHTML, want) {
			t.Errorf("script.html missing %q", want)
		}
	}

	jsBytes, err := staticFS.ReadFile("static/command-run.js")
	if err != nil {
		t.Fatalf("read command-run.js: %v", err)
	}
	js := string(jsBytes)
	for _, want := range []string{
		`line.startsWith(':')`,
		`trailingLines.every(line => line.startsWith(':'))`,
		`errorData = errorData ? errorData + '\n' + data : data`,
	} {
		if !strings.Contains(js, want) {
			t.Errorf("command-run.js missing %q", want)
		}
	}
}
