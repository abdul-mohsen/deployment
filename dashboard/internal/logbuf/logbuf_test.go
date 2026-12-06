package logbuf

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestAppendStripsTerminalControls(t *testing.T) {
	store := New(10)
	store.Append("api", "\x1b[31mfailed\x1b[0m \x1b[2K")

	entries := store.Snapshot("api")
	if len(entries) != 1 {
		t.Fatalf("Snapshot() returned %d entries, want 1", len(entries))
	}
	if got, want := entries[0].Line, "failed "; got != want {
		t.Fatalf("stored line = %q, want %q", got, want)
	}

	if got := store.Dump("api"); strings.ContainsAny(got, "\x1b\x00\x07") {
		t.Fatalf("Dump() contains terminal controls: %q", got)
	}
}

func TestAppendPreservesMultilineText(t *testing.T) {
	store := New(10)
	store.Append("api", "first\n\x1b[32msecond\x1b[0m\nthird")

	entries := store.Snapshot("api")
	if got, want := entries[0].Line, "first\nsecond\nthird"; got != want {
		t.Fatalf("stored multiline line = %q, want %q", got, want)
	}
	dump := store.Dump("api")
	if !strings.Contains(dump, " first\nsecond\nthird\n") {
		t.Fatalf("Dump() lost multiline text: %q", dump)
	}
	if strings.ContainsAny(dump, "\x1b\x00\x07") {
		t.Fatalf("Dump() contains terminal controls: %q", dump)
	}
}

func TestPersistentStoreReloadsRingBuffer(t *testing.T) {
	dir := t.TempDir()
	store, err := NewPersistent(2, dir)
	if err != nil {
		t.Fatalf("create store: %v", err)
	}
	for _, line := range []string{"one", "two", "three", "four", "five"} {
		if err := store.Append("activity:tenant:acme", line); err != nil {
			t.Fatalf("append %q: %v", line, err)
		}
	}

	reloaded, err := NewPersistent(2, dir)
	if err != nil {
		t.Fatalf("reload store: %v", err)
	}
	entries := reloaded.Snapshot("activity:tenant:acme")
	if len(entries) != 2 {
		t.Fatalf("got %d entries, want 2", len(entries))
	}
	if entries[0].Line != "four" || entries[1].Line != "five" {
		t.Fatalf("got lines %q, %q; want four, five", entries[0].Line, entries[1].Line)
	}
}

func TestPersistentStoreUsesOpaqueKeyFilename(t *testing.T) {
	dir := t.TempDir()
	store, err := NewPersistent(10, dir)
	if err != nil {
		t.Fatalf("create store: %v", err)
	}
	if err := store.Append("activity:app:acme/blue", "safe"); err != nil {
		t.Fatalf("append: %v", err)
	}
	files, err := filepath.Glob(filepath.Join(dir, "*.jsonl"))
	if err != nil {
		t.Fatalf("glob: %v", err)
	}
	if len(files) != 1 {
		t.Fatalf("got %d persisted files, want 1", len(files))
	}
}

func TestClearRemovesInMemoryEntriesAndIsIdempotent(t *testing.T) {
	store := New(10)
	if err := store.Append("activity:tenant:acme", "first"); err != nil {
		t.Fatalf("append acme: %v", err)
	}
	if err := store.Append("activity:tenant:other", "keep"); err != nil {
		t.Fatalf("append other: %v", err)
	}

	if err := store.Clear("activity:tenant:acme"); err != nil {
		t.Fatalf("Clear(acme): %v", err)
	}
	if got := store.Snapshot("activity:tenant:acme"); len(got) != 0 {
		t.Fatalf("Snapshot(acme) after Clear = %v, want empty", got)
	}
	if got := store.Snapshot("activity:tenant:other"); len(got) != 1 || got[0].Line != "keep" {
		t.Fatalf("Snapshot(other) was affected by Clear(acme): %+v", got)
	}

	// Clearing an already-cleared or never-seen key is idempotent.
	if err := store.Clear("activity:tenant:acme"); err != nil {
		t.Fatalf("second Clear(acme): %v", err)
	}
	if err := store.Clear("activity:tenant:missing"); err != nil {
		t.Fatalf("Clear(missing): %v", err)
	}
}

func TestClearRemovesPersistedFileAcrossReload(t *testing.T) {
	dir := t.TempDir()
	store, err := NewPersistent(10, dir)
	if err != nil {
		t.Fatalf("create store: %v", err)
	}
	if err := store.Append("activity:tenant:acme", "stale line"); err != nil {
		t.Fatalf("append acme: %v", err)
	}
	if err := store.Append("activity:tenant:keep", "keep line"); err != nil {
		t.Fatalf("append keep: %v", err)
	}

	if err := store.Clear("activity:tenant:acme"); err != nil {
		t.Fatalf("Clear(acme): %v", err)
	}
	if got := store.Snapshot("activity:tenant:acme"); len(got) != 0 {
		t.Fatalf("Snapshot(acme) after Clear = %v, want empty", got)
	}
	// Idempotent when file is already removed.
	if err := store.Clear("activity:tenant:acme"); err != nil {
		t.Fatalf("second Clear(acme): %v", err)
	}
	if err := store.Clear("activity:tenant:never-existed"); err != nil {
		t.Fatalf("Clear(never-existed): %v", err)
	}

	files, err := filepath.Glob(filepath.Join(dir, "*.jsonl"))
	if err != nil {
		t.Fatalf("glob: %v", err)
	}
	if len(files) != 1 {
		t.Fatalf("got %d persisted files after Clear, want 1 (%v)", len(files), files)
	}

	reloaded, err := NewPersistent(10, dir)
	if err != nil {
		t.Fatalf("reload store: %v", err)
	}
	if got := reloaded.Snapshot("activity:tenant:acme"); len(got) != 0 {
		t.Fatalf("reloaded Snapshot(acme) = %v, want empty", got)
	}
	if got := reloaded.Snapshot("activity:tenant:keep"); len(got) != 1 || got[0].Line != "keep line" {
		t.Fatalf("reloaded Snapshot(keep) = %+v, want keep line", got)
	}

	// Appending again after Clear persists cleanly.
	if err := reloaded.Append("activity:tenant:acme", "fresh line"); err != nil {
		t.Fatalf("append after clear: %v", err)
	}
	reloaded2, err := NewPersistent(10, dir)
	if err != nil {
		t.Fatalf("second reload: %v", err)
	}
	if got := reloaded2.Snapshot("activity:tenant:acme"); len(got) != 1 || got[0].Line != "fresh line" {
		t.Fatalf("second reloaded Snapshot(acme) = %+v, want fresh line", got)
	}
}

func TestClearPreservesMemoryWhenDiskRemoveFails(t *testing.T) {
	dir := t.TempDir()
	store, err := NewPersistent(10, dir)
	if err != nil {
		t.Fatalf("create store: %v", err)
	}
	const key = "activity:tenant:locked"
	if err := store.Append(key, "must remain"); err != nil {
		t.Fatalf("append: %v", err)
	}
	// Replace the JSONL file with a non-empty directory so os.Remove fails
	// with a non-ErrNotExist error on every platform.
	p := store.filePath(key)
	if err := os.Remove(p); err != nil {
		t.Fatalf("remove original file: %v", err)
	}
	if err := os.MkdirAll(filepath.Join(p, "child"), 0o700); err != nil {
		t.Fatalf("create obstructing dir: %v", err)
	}

	if err := store.Clear(key); err == nil {
		t.Fatal("expected Clear() to fail when persisted file cannot be removed")
	}
	if got := store.Snapshot(key); len(got) != 1 || got[0].Line != "must remain" {
		t.Fatalf("in-memory entries were cleared despite disk remove error: %+v", got)
	}
}
