package main

import (
	"encoding/json"
	"fmt"
	"os"
	"sort"
	"time"
)

// lineInfo is the lifecycle of one release line of a package, as carried in lifecycle.json and
// in the manifests' top-level "lines" object. Every field is optional: a line only carries what
// upstream publishes for it.
type lineInfo struct {
	LTS      bool   `json:"lts,omitempty"`
	Codename string `json:"codename,omitempty"`
	Support  string `json:"support,omitempty"` // end of active support, a date
	EOL      string `json:"eol,omitempty"`     // end of security fixes, a date
}

func (i lineInfo) empty() bool { return i == lineInfo{} }

// lifecycle is lifecycle.json, committed at the repository root: the last lifecycle data the
// weekly check fetched from endoflife.date, per package and release line, plus overrides for
// the packages endoflife.date doesn't cover. The manifest build reads only this file, so it
// never depends on endoflife.date being reachable; when the API is down the weekly check keeps
// the previous data (and reports the problem), which is the issue's "fails clearly or keeps the
// previous data" clause.
type lifecycle struct {
	Lines     map[string]map[string]lineInfo `json:"lines"`
	Overrides map[string]map[string]lineInfo `json:"overrides,omitempty"`
}

// loadLifecycle reads lifecycle.json. A missing file is a build failure naming the file: the
// file is committed, so its absence is a repository error, not a network one.
func loadLifecycle(path string) (*lifecycle, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, fmt.Errorf("lifecycle data: %w", err)
	}
	var lc lifecycle
	if err := json.Unmarshal(data, &lc); err != nil {
		return nil, fmt.Errorf("%s: %w", path, err)
	}
	if lc.Lines == nil {
		lc.Lines = map[string]map[string]lineInfo{}
	}
	return &lc, nil
}

func (lc *lifecycle) save(path string) error {
	data, err := json.MarshalIndent(lc, "", "  ")
	if err != nil {
		return err
	}
	return os.WriteFile(path, append(data, '\n'), 0o644)
}

// merged is the effective lifecycle data: an override replaces the fetched entry for the same
// package and line whole (the override is the repository's word on that line).
func (lc *lifecycle) merged() map[string]map[string]lineInfo {
	out := map[string]map[string]lineInfo{}
	for pkg, lines := range lc.Lines {
		out[pkg] = map[string]lineInfo{}
		for line, info := range lines {
			out[pkg][line] = info
		}
	}
	for pkg, lines := range lc.Overrides {
		if out[pkg] == nil {
			out[pkg] = map[string]lineInfo{}
		}
		for line, info := range lines {
			out[pkg][line] = info
		}
	}
	return out
}

// linesFor is the merged data restricted to the package lines in listed (the lines a manifest
// actually lists versions for), with empty entries dropped. Returns nil when nothing remains,
// so manifests without lifecycle data carry no "lines" field at all.
func (lc *lifecycle) linesFor(listed map[string]map[string]bool) map[string]map[string]lineInfo {
	var out map[string]map[string]lineInfo
	for pkg, lines := range lc.merged() {
		for line, info := range lines {
			if !listed[pkg][line] || info.empty() {
				continue
			}
			if out == nil {
				out = map[string]map[string]lineInfo{}
			}
			if out[pkg] == nil {
				out[pkg] = map[string]lineInfo{}
			}
			out[pkg][line] = info
		}
	}
	return out
}

// lifecycleProducts is where each package's lifecycle data comes from on endoflife.date, for
// the packages the manifests carry lines of. FrankenPHP, Typesense, RustFS and the PostgreSQL
// extensions have no endoflife.date product: they get lines only through overrides in
// lifecycle.json (the FrankenPHP overrides mirror PHP's dates - a FrankenPHP line is a PHP
// minor - and are the repository's to keep current).
var lifecycleProducts = map[string]string{
	"php":      "php",
	"postgres": "postgresql",
	"mariadb":  "mariadb",
	"mysql":    "mysql",
	"mongodb":  "mongodb",
	"redis":    "redis",
	"valkey":   "valkey",
	"rabbitmq": "rabbitmq",
	"node":     "nodejs",
}

// builtLines is every release line of pkg that versions.json builds, at the granularity the
// manifest lists them (PHP and FrankenPHP: minors; packages: their lines arrays).
func builtLines(v *versions, pkg string) []string {
	switch pkg {
	case "php":
		seen := map[string]bool{}
		var out []string
		for _, minors := range [][]string{v.PHP.MacOS.Minors, v.PHP.Linux.Minors, v.PHP.Windows.Minors} {
			for _, m := range minors {
				if !seen[m] {
					seen[m] = true
					out = append(out, m)
				}
			}
		}
		sort.Slice(out, func(i, j int) bool { return cmpVersion(out[i], out[j]) < 0 })
		return out
	case "frankenphp":
		return v.FrankenPHP.Minors
	}
	if p, ok := v.Packages[pkg]; ok {
		return p.Lines
	}
	return nil
}

// dateField reads an endoflife.date field that is a date, true, false or absent (support, eol):
// the date, or "" when it isn't one.
func dateField(raw json.RawMessage) string {
	var date string
	if json.Unmarshal(raw, &date) == nil {
		if _, err := time.Parse(time.DateOnly, date); err == nil {
			return date
		}
	}
	return ""
}

// lineInfoFromCycle converts one endoflife.date cycle. A codename the API doesn't publish
// (Node.js's aren't in its API) is kept from the previous data: codenames don't change.
func lineInfoFromCycle(c eolCycle, previous lineInfo) lineInfo {
	info := lineInfo{
		LTS:      c.isLTS(),
		Codename: c.Codename,
		Support:  dateField(c.Support),
		EOL:      dateField(c.EOL),
	}
	if info.Codename == "" {
		info.Codename = previous.Codename
	}
	return info
}

// refreshLifecycle rebuilds the fetched part of lc from endoflife.date, for every package in
// lifecycleProducts, restricted to the lines versions.json builds. A product that can't be
// fetched keeps its previous data and is reported as a problem. Overrides are never touched.
func refreshLifecycle(v *versions, src sources, lc *lifecycle) (problems []string) {
	byProduct := map[string][]eolCycle{}
	failed := map[string]bool{}
	for _, pkg := range sortedKeys(lifecycleProducts) {
		product := lifecycleProducts[pkg]
		cycles, ok := byProduct[product]
		if !ok && !failed[product] {
			var err error
			cycles, err = src.eolCycles(product)
			if err != nil {
				failed[product] = true
				problems = append(problems, fmt.Sprintf("lifecycle %s: %s", product, err))
			}
			byProduct[product] = cycles
		}
		if failed[product] {
			continue // keep the previous data for this package
		}
		lines := map[string]lineInfo{}
		for _, line := range builtLines(v, pkg) {
			for _, c := range byProduct[product] {
				if c.Cycle == line {
					if info := lineInfoFromCycle(c, lc.Lines[pkg][line]); !info.empty() {
						lines[line] = info
					}
					break
				}
			}
		}
		if len(lines) > 0 {
			lc.Lines[pkg] = lines
		} else {
			delete(lc.Lines, pkg)
		}
	}
	return problems
}
