package main

import (
	"encoding/json"
	"maps"
	"net/http"
	"net/http/httptest"
	"reflect"
	"sort"
	"strings"
	"sync"
	"testing"
)

// fakeGitHub keeps repository variables in memory and serves the endpoints budget-guard calls.
type fakeGitHub struct {
	mu       sync.Mutex
	vars     map[string]map[string]string // repo -> name -> value
	archived map[string]bool
	failOn   string // "METHOD path" that answers 500
}

func (f *fakeGitHub) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if r.Header.Get("Authorization") != "Bearer test-token" {
		http.Error(w, "bad token", http.StatusUnauthorized)
		return
	}
	if f.failOn == r.Method+" "+r.URL.Path {
		http.Error(w, "boom", http.StatusInternalServerError)
		return
	}
	parts := strings.Split(strings.Trim(r.URL.Path, "/"), "/")
	switch {
	case r.Method == http.MethodGet && len(parts) == 3 && parts[0] == "orgs" && parts[2] == "repos":
		var out []map[string]any
		if r.URL.Query().Get("page") == "1" {
			var names []string
			for repo := range f.vars {
				names = append(names, repo)
			}
			for repo := range f.archived {
				names = append(names, repo)
			}
			sort.Strings(names)
			for _, n := range names {
				out = append(out, map[string]any{"name": n, "archived": f.archived[n]})
			}
		}
		json.NewEncoder(w).Encode(out)
	case len(parts) >= 5 && parts[0] == "repos" && parts[3] == "actions" && parts[4] == "variables":
		repo := parts[2]
		vars := f.vars[repo]
		switch {
		case r.Method == http.MethodGet && len(parts) == 5:
			list := []variable{}
			if r.URL.Query().Get("page") == "1" {
				for n, v := range vars {
					list = append(list, variable{n, v})
				}
			}
			json.NewEncoder(w).Encode(map[string]any{"variables": list})
		case r.Method == http.MethodPost && len(parts) == 5:
			var v variable
			json.NewDecoder(r.Body).Decode(&v)
			if _, ok := vars[v.Name]; ok {
				http.Error(w, "exists", http.StatusConflict)
				return
			}
			vars[v.Name] = v.Value
			w.WriteHeader(http.StatusCreated)
		case r.Method == http.MethodPatch && len(parts) == 6:
			var v variable
			json.NewDecoder(r.Body).Decode(&v)
			vars[parts[5]] = v.Value
			w.WriteHeader(http.StatusNoContent)
		case r.Method == http.MethodDelete && len(parts) == 6:
			delete(vars, parts[5])
			w.WriteHeader(http.StatusNoContent)
		default:
			http.NotFound(w, r)
		}
	default:
		http.NotFound(w, r)
	}
}

func newTestGuard(t *testing.T, f *fakeGitHub) *guard {
	t.Helper()
	srv := httptest.NewServer(f)
	t.Cleanup(srv.Close)
	return &guard{
		org:     "nsgo-dev",
		runners: map[string][]string{"budget-hz": {"cirun-android", "cirun-linux-hz"}, "budget-qq": {"cirun-windows", "cirun-linux-qq"}},
		gh:      &github{api: srv.URL, token: "test-token", client: srv.Client()},
	}
}

func push(t *testing.T, g *guard, budgetID string, cost, budget float64) int {
	t.Helper()
	data, _ := json.Marshal(notification{BudgetDisplayName: "test", CostAmount: cost, BudgetAmount: budget, CurrencyCode: "JPY", CostIntervalStart: "2026-12-01T00:00:00Z"})
	body, _ := json.Marshal(map[string]any{"message": map[string]any{"data": data, "attributes": map[string]string{"budgetId": budgetID}}})
	rec := httptest.NewRecorder()
	g.ServeHTTP(rec, httptest.NewRequest(http.MethodPost, "/", strings.NewReader(string(body))))
	return rec.Code
}

func TestParksOnlyTheOverBudgetRunnerAndRestoresItNextMonth(t *testing.T) {
	f := &fakeGitHub{
		vars: map[string]map[string]string{
			"nsgo":        {"NSGO_TEST_RUNNER": "cirun-linux-hz", "NSGO_CHECK_RUNNER": "cirun-linux-qq", "OTHER": "x"},
			"nsgo-game":   {"NSGO_LINUX_RUNNER": "cirun-linux-hz"},
			"aether-game": {"LINUX_RUNNER": "cirun-linux-qq"},
		},
		archived: map[string]bool{"old": true},
	}
	g := newTestGuard(t, f)

	if code := push(t, g, "budget-hz", 14999, 15000); code != http.StatusOK {
		t.Fatalf("under budget: status %d", code)
	}
	want := map[string]map[string]string{
		"nsgo":        {"NSGO_TEST_RUNNER": "cirun-linux-hz", "NSGO_CHECK_RUNNER": "cirun-linux-qq", "OTHER": "x"},
		"nsgo-game":   {"NSGO_LINUX_RUNNER": "cirun-linux-hz"},
		"aether-game": {"LINUX_RUNNER": "cirun-linux-qq"},
	}
	if !reflect.DeepEqual(f.vars, want) {
		t.Fatalf("under budget changed variables: %v", f.vars)
	}

	for range 2 { // a second notification while over budget changes nothing more
		if code := push(t, g, "budget-hz", 15000, 15000); code != http.StatusOK {
			t.Fatalf("over budget: status %d", code)
		}
	}
	want = map[string]map[string]string{
		"nsgo":        {"NSGO_TEST_RUNNER_OVER_BUDGET": "cirun-linux-hz", "NSGO_CHECK_RUNNER": "cirun-linux-qq", "OTHER": "x"},
		"nsgo-game":   {"NSGO_LINUX_RUNNER_OVER_BUDGET": "cirun-linux-hz"},
		"aether-game": {"LINUX_RUNNER": "cirun-linux-qq"},
	}
	if !reflect.DeepEqual(f.vars, want) {
		t.Fatalf("over budget: got %v, want %v", f.vars, want)
	}

	if code := push(t, g, "budget-hz", 120, 15000); code != http.StatusOK {
		t.Fatalf("new month: status %d", code)
	}
	want = map[string]map[string]string{
		"nsgo":        {"NSGO_TEST_RUNNER": "cirun-linux-hz", "NSGO_CHECK_RUNNER": "cirun-linux-qq", "OTHER": "x"},
		"nsgo-game":   {"NSGO_LINUX_RUNNER": "cirun-linux-hz"},
		"aether-game": {"LINUX_RUNNER": "cirun-linux-qq"},
	}
	if !reflect.DeepEqual(f.vars, want) {
		t.Fatalf("new month: got %v, want %v", f.vars, want)
	}
}

// A budget covers every runner of its project: qq's parks the Windows and the Linux variables and leaves hz's Android and Linux ones, and hz's the other way around.
func TestOneBudgetParksAllItsRunnersAndNoOthers(t *testing.T) {
	start := map[string]string{
		"NSGO_WINDOWS_RUNNER": "cirun-windows", "NSGO_TEST_RUNNER": "cirun-linux-qq",
		"NSGO_ANDROID_RUNNER": "cirun-android", "NSGO_CHECK_RUNNER": "cirun-linux-hz",
		"NSGO_WEB_RUNNER": "blacksmith-4vcpu-ubuntu-2404",
	}
	for _, c := range []struct {
		budget string
		parked []string
	}{
		{"budget-qq", []string{"NSGO_WINDOWS_RUNNER", "NSGO_TEST_RUNNER"}},
		{"budget-hz", []string{"NSGO_ANDROID_RUNNER", "NSGO_CHECK_RUNNER"}},
	} {
		f := &fakeGitHub{vars: map[string]map[string]string{"nsgo": maps.Clone(start)}}
		g := newTestGuard(t, f)
		want := maps.Clone(start)
		for _, name := range c.parked {
			want[name+"_OVER_BUDGET"] = want[name]
			delete(want, name)
		}
		if code := push(t, g, c.budget, 100, 100); code != http.StatusOK {
			t.Fatalf("%s over budget: status %d", c.budget, code)
		}
		if !reflect.DeepEqual(f.vars["nsgo"], want) {
			t.Errorf("%s over budget: got %v, want %v", c.budget, f.vars["nsgo"], want)
		}
		if code := push(t, g, c.budget, 0, 100); code != http.StatusOK {
			t.Fatalf("%s new month: status %d", c.budget, code)
		}
		if !reflect.DeepEqual(f.vars["nsgo"], start) {
			t.Errorf("%s new month: got %v, want %v", c.budget, f.vars["nsgo"], start)
		}
	}
}

func TestFailedRenameIsRetriedAndFinishesOnRedelivery(t *testing.T) {
	f := &fakeGitHub{
		vars:   map[string]map[string]string{"nsgo": {"NSGO_TEST_RUNNER": "cirun-linux-hz"}},
		failOn: "DELETE /repos/nsgo-dev/nsgo/actions/variables/NSGO_TEST_RUNNER",
	}
	g := newTestGuard(t, f)
	if code := push(t, g, "budget-hz", 20000, 15000); code != http.StatusInternalServerError {
		t.Fatalf("failed delete: status %d, want 500 so Pub/Sub redelivers", code)
	}
	if got := f.vars["nsgo"]; len(got) != 2 {
		t.Fatalf("after failed delete: %v, want both names", got)
	}
	f.failOn = ""
	if code := push(t, g, "budget-hz", 20000, 15000); code != http.StatusOK {
		t.Fatalf("redelivery: status %d", code)
	}
	if want := map[string]string{"NSGO_TEST_RUNNER_OVER_BUDGET": "cirun-linux-hz"}; !reflect.DeepEqual(f.vars["nsgo"], want) {
		t.Fatalf("after redelivery: %v, want %v", f.vars["nsgo"], want)
	}
}

func TestIgnoresUnknownBudgetsAndBadMessages(t *testing.T) {
	f := &fakeGitHub{vars: map[string]map[string]string{"nsgo": {"NSGO_TEST_RUNNER": "cirun-linux-hz"}}}
	g := newTestGuard(t, f)
	if code := push(t, g, "budget-unknown", 99999, 1); code != http.StatusOK {
		t.Fatalf("unknown budget: status %d", code)
	}
	rec := httptest.NewRecorder()
	g.ServeHTTP(rec, httptest.NewRequest(http.MethodPost, "/", strings.NewReader("{")))
	if rec.Code != http.StatusOK {
		t.Fatalf("bad body: status %d, want 200 so Pub/Sub drops it", rec.Code)
	}
	if want := map[string]string{"NSGO_TEST_RUNNER": "cirun-linux-hz"}; !reflect.DeepEqual(f.vars["nsgo"], want) {
		t.Fatalf("variables changed: %v", f.vars["nsgo"])
	}
}

func TestParseRunners(t *testing.T) {
	got, err := parseRunners("a=cirun-windows+cirun-linux-qq, b=cirun-android")
	if err != nil {
		t.Fatal(err)
	}
	if want := map[string][]string{"a": {"cirun-windows", "cirun-linux-qq"}, "b": {"cirun-android"}}; !reflect.DeepEqual(got, want) {
		t.Fatalf("got %v", got)
	}
	for _, bad := range []string{"", "a", "=x", "a=", "a=x+", "a=+x", "a=x++y"} {
		if _, err := parseRunners(bad); err == nil {
			t.Errorf("parseRunners(%q) accepted", bad)
		}
	}
}

// A repository moved to a second runner after the first went over budget: when the second goes over too, the variable is removed and the parked name keeps the first runner, which comes back next month.
func TestSecondRunnerOverBudgetKeepsTheFirstParked(t *testing.T) {
	f := &fakeGitHub{vars: map[string]map[string]string{
		"nsgo": {"NSGO_TEST_RUNNER_OVER_BUDGET": "cirun-linux-hz", "NSGO_TEST_RUNNER": "cirun-linux-qq"},
	}}
	g := newTestGuard(t, f)
	if code := push(t, g, "budget-qq", 120, 100); code != http.StatusOK {
		t.Fatalf("qq over budget: status %d", code)
	}
	if want := map[string]string{"NSGO_TEST_RUNNER_OVER_BUDGET": "cirun-linux-hz"}; !reflect.DeepEqual(f.vars["nsgo"], want) {
		t.Fatalf("qq over budget: %v, want %v", f.vars["nsgo"], want)
	}
	if code := push(t, g, "budget-hz", 10, 15000); code != http.StatusOK {
		t.Fatalf("new month: status %d", code)
	}
	if want := map[string]string{"NSGO_TEST_RUNNER": "cirun-linux-hz"}; !reflect.DeepEqual(f.vars["nsgo"], want) {
		t.Fatalf("new month: %v, want %v", f.vars["nsgo"], want)
	}
}

// At the start of a month the first runner's restore replaces the second runner the repository was moved to.
func TestRestoreReplacesAStandInRunner(t *testing.T) {
	f := &fakeGitHub{vars: map[string]map[string]string{
		"nsgo": {"NSGO_TEST_RUNNER_OVER_BUDGET": "cirun-linux-hz", "NSGO_TEST_RUNNER": "cirun-linux-qq"},
	}}
	g := newTestGuard(t, f)
	if code := push(t, g, "budget-hz", 10, 15000); code != http.StatusOK {
		t.Fatalf("new month: status %d", code)
	}
	if want := map[string]string{"NSGO_TEST_RUNNER": "cirun-linux-hz"}; !reflect.DeepEqual(f.vars["nsgo"], want) {
		t.Fatalf("new month: %v, want %v", f.vars["nsgo"], want)
	}
}
