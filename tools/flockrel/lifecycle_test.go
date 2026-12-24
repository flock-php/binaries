package main

import (
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"testing"
	"time"
)

func TestLifecycleMergedOverrideWins(t *testing.T) {
	lc := &lifecycle{
		Lines: map[string]map[string]lineInfo{
			"node": {"22": {LTS: true, Codename: "Jod", Support: "2025-10-21", EOL: "2027-04-30"}},
		},
		Overrides: map[string]map[string]lineInfo{
			"node": {"22": {Codename: "Jod", EOL: "2027-05-01"}},
		},
	}
	got := lc.merged()["node"]["22"]
	want := lineInfo{Codename: "Jod", EOL: "2027-05-01"} // the override replaces the whole entry
	if got != want {
		t.Errorf("merged: got %+v, want %+v", got, want)
	}
}

func TestLinesForRestrictedToListed(t *testing.T) {
	lc := &lifecycle{Lines: map[string]map[string]lineInfo{
		"postgres": {
			"17": {EOL: "2029-11-08"},
			"18": {EOL: "2030-11-14"},
			"19": {EOL: "2031-11-19"}, // not built, must not be emitted
		},
		"node": {"22": {}}, // an entry with no data is dropped
	}}
	got := lc.linesFor(map[string]map[string]bool{
		"postgres": {"17": true, "18": true},
		"node":     {"22": true},
	})
	if len(got) != 1 || len(got["postgres"]) != 2 {
		t.Fatalf("linesFor: got %v", got)
	}
	if got["postgres"]["18"].EOL != "2030-11-14" {
		t.Errorf("linesFor: postgres 18 = %+v", got["postgres"]["18"])
	}
	if lc.linesFor(map[string]map[string]bool{}) != nil {
		t.Error("linesFor with nothing listed: want nil, so the field is omitted")
	}
}

func TestLoadLifecycleMissingNamesTheFile(t *testing.T) {
	path := filepath.Join(t.TempDir(), "lifecycle.json")
	if _, err := loadLifecycle(path); err == nil {
		t.Fatal("missing lifecycle.json: want an error")
	} else if !errors.Is(err, os.ErrNotExist) {
		t.Errorf("missing lifecycle.json: error %v doesn't wrap the file error", err)
	}
}

func TestChannelManifestLines(t *testing.T) {
	now := time.Date(2026, 11, 1, 0, 0, 0, 0, time.UTC)
	v := &versions{}
	v.Manifest.ExpiresDays = 30
	lc := &lifecycle{Lines: map[string]map[string]lineInfo{
		"php": {"8.4": {Support: "2026-12-31", EOL: "2028-12-31"}, "8.3": {EOL: "2027-12-31"}},
	}}
	p := placed{published: published{Package: "php", Version: "8.4.26", Platform: "macos-arm64", Build: 1,
		Asset: asset{Name: "a1", BrowserDownloadURL: "u"}}, Level: stable}
	m := channelManifest([]placed{p}, stable, now, v, lc)
	if got := m.Lines["php"]["8.4"]; got.EOL != "2028-12-31" || got.Support != "2026-12-31" {
		t.Errorf("manifest lines for the listed line: got %+v", got)
	}
	if _, ok := m.Lines["php"]["8.3"]; ok {
		t.Error("line 8.3 has no version in this manifest but got a lines entry")
	}
	if got := channelManifest([]placed{p}, stable, now, v, nil).Lines; got != nil {
		t.Errorf("no lifecycle data: lines = %v, want nil", got)
	}
}

// refreshSources serves fixed endoflife.date answers, or an error per product.
type refreshSources struct {
	fakeSources
	errs map[string]error
}

func (s refreshSources) eolCycles(p string) ([]eolCycle, error) {
	if err := s.errs[p]; err != nil {
		return nil, err
	}
	return s.fakeSources.eolCycles(p)
}

func TestRefreshLifecycle(t *testing.T) {
	var v versions
	if err := json.Unmarshal([]byte(`{
	  "php": {"macos": {"minors": ["8.4"]}, "linux": {"minors": ["8.4"]}, "windows": {"minors": ["8.4"]}},
	  "frankenphp": {"minors": ["8.4"]},
	  "packages": {"node": {"lines": ["22", "24"]}, "postgres": {"lines": ["18"]}}
	}`), &v); err != nil {
		t.Fatal(err)
	}
	lc := &lifecycle{Lines: map[string]map[string]lineInfo{
		"node":     {"22": {Codename: "Jod"}},   // the API publishes no codename: it is kept
		"postgres": {"18": {EOL: "1900-01-01"}}, // stale; the fetch below fails, so it stays
	}}
	src := refreshSources{
		fakeSources: fakeSources{cycles: map[string][]eolCycle{
			"php":    {cyc("8.4", "2024-11-21", "2028-12-31", false)},
			"nodejs": {cyc("22", "2024-04-24", "2027-04-30", "2024-10-29"), cyc("24", "2025-05-06", "2028-04-30", "2025-10-28")},
		}},
		errs: map[string]error{"postgresql": errors.New("connection refused")},
	}
	// php cycles in the fixture carry no support; add one to prove Support is parsed.
	src.cycles["php"][0].Support = json.RawMessage(`"2026-12-31"`)
	src.cycles["nodejs"][0].Support = json.RawMessage(`"2025-10-21"`)

	problems := refreshLifecycle(&v, src, lc)
	if len(problems) != 1 {
		t.Fatalf("problems: %v", problems)
	}
	if got := lc.Lines["php"]["8.4"]; got.Support != "2026-12-31" || got.EOL != "2028-12-31" || got.LTS {
		t.Errorf("php 8.4: got %+v", got)
	}
	if got := lc.Lines["node"]["22"]; got != (lineInfo{LTS: true, Codename: "Jod", Support: "2025-10-21", EOL: "2027-04-30"}) {
		t.Errorf("node 22: got %+v", got)
	}
	if got := lc.Lines["node"]["24"]; !got.LTS || got.EOL != "2028-04-30" {
		t.Errorf("node 24: got %+v", got)
	}
	if got := lc.Lines["postgres"]["18"]; got.EOL != "1900-01-01" {
		t.Errorf("postgres 18 after a failed fetch: got %+v, want the previous data kept", got)
	}
	if _, ok := lc.Lines["frankenphp"]; ok {
		t.Error("frankenphp is overrides-only and must not be refreshed")
	}
}
