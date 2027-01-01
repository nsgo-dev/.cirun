// Command budget-guard moves nsgo-dev's jobs off a Google Cloud project's Cirun runners once the project has spent its monthly budget, and back when a new month starts.
//
// Each project's budget publishes its spend to a Pub/Sub topic several times a day; a push subscription delivers every message here. Workflows pick a Cirun runner through repository variables such as NSGO_WINDOWS_RUNNER=cirun-windows and fall back to GitHub's hosted runners when the variable is unset. While a project is over budget, every variable naming one of its runners is renamed to NAME_OVER_BUDGET, so new jobs run on hosted runners and jobs already on a VM finish there; once the spend is under the budget again, the variables get their names back.
package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net/http"
	"net/url"
	"os"
	"slices"
	"strconv"
	"strings"
	"time"
)

// parkedSuffix marks a variable budget-guard renamed; only such variables are ever renamed back.
const parkedSuffix = "_OVER_BUDGET"

// notification is the JSON a Cloud Billing budget publishes (schema version 1.0).
type notification struct {
	BudgetDisplayName string  `json:"budgetDisplayName"`
	CostAmount        float64 `json:"costAmount"`
	BudgetAmount      float64 `json:"budgetAmount"`
	CurrencyCode      string  `json:"currencyCode"`
	CostIntervalStart string  `json:"costIntervalStart"`
}

// pushRequest is the body of a Pub/Sub push delivery.
type pushRequest struct {
	Message struct {
		Data       []byte            `json:"data"`
		Attributes map[string]string `json:"attributes"`
	} `json:"message"`
}

type guard struct {
	org     string
	runners map[string][]string // budget ID -> labels of its project's runners
	gh      *github
}

func main() {
	runners, err := parseRunners(os.Getenv("BUDGET_RUNNERS"))
	if err != nil {
		log.Fatal(err)
	}
	g := &guard{
		org:     mustEnv("GITHUB_ORG"),
		runners: runners,
		gh:      &github{api: "https://api.github.com", token: mustEnv("GITHUB_TOKEN"), client: &http.Client{Timeout: 30 * time.Second}},
	}
	port := os.Getenv("PORT")
	if port == "" {
		port = "8080"
	}
	log.Fatal(http.ListenAndServe(":"+port, g))
}

func mustEnv(name string) string {
	v := os.Getenv(name)
	if v == "" {
		log.Fatalf("%s is not set", name)
	}
	return v
}

// parseRunners reads "budgetID=label+label,budgetID=label".
func parseRunners(s string) (map[string][]string, error) {
	m := map[string][]string{}
	for _, pair := range strings.Split(s, ",") {
		id, list, ok := strings.Cut(strings.TrimSpace(pair), "=")
		labels := strings.Split(list, "+")
		if !ok || id == "" || slices.Contains(labels, "") {
			return nil, fmt.Errorf("BUDGET_RUNNERS entry %q is not budgetID=label+label", pair)
		}
		m[id] = labels
	}
	return m, nil
}

func (g *guard) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		http.Error(w, "POST only", http.StatusMethodNotAllowed)
		return
	}
	var req pushRequest
	if err := json.NewDecoder(io.LimitReader(r.Body, 1<<20)).Decode(&req); err != nil {
		// A malformed message will not improve on redelivery: acknowledge it.
		log.Printf("ignoring undecodable push: %v", err)
		return
	}
	budgetID := req.Message.Attributes["budgetId"]
	labels, ok := g.runners[budgetID]
	if !ok {
		log.Printf("ignoring budget %q: no runner configured", budgetID)
		return
	}
	var n notification
	if err := json.Unmarshal(req.Message.Data, &n); err != nil {
		log.Printf("ignoring budget %q: undecodable notification: %v", budgetID, err)
		return
	}
	over := n.CostAmount >= n.BudgetAmount
	changed, err := g.reconcile(labels, over)
	for _, c := range changed {
		log.Printf("%s %.2f/%.2f %s since %s: %s", n.BudgetDisplayName, n.CostAmount, n.BudgetAmount, n.CurrencyCode, n.CostIntervalStart, c)
	}
	if err != nil {
		// Pub/Sub redelivers on a non-2xx answer; reconcile is idempotent.
		log.Printf("%s: %v", n.BudgetDisplayName, err)
		http.Error(w, err.Error(), http.StatusInternalServerError)
	}
}

// reconcile parks every variable naming one of labels when over is true and restores every parked one otherwise, returning what it changed.
func (g *guard) reconcile(labels []string, over bool) ([]string, error) {
	repos, err := g.gh.repos(g.org)
	if err != nil {
		return nil, err
	}
	var changed []string
	var errs []error
	for _, repo := range repos {
		vars, err := g.gh.variables(g.org, repo)
		if err != nil {
			errs = append(errs, err)
			continue
		}
		values := map[string]string{}
		for _, v := range vars {
			values[v.Name] = v.Value
		}
		for _, v := range vars {
			if !slices.Contains(labels, v.Value) {
				continue
			}
			from, to := v.Name, v.Name+parkedSuffix
			if !over {
				base, parked := strings.CutSuffix(v.Name, parkedSuffix)
				if !parked {
					continue
				}
				from, to = v.Name, base
			} else if strings.HasSuffix(v.Name, parkedSuffix) {
				continue
			}
			parkedValue, toExists := values[to]
			if over && toExists && parkedValue != v.Value {
				// The variable already stands in for another runner that went over budget first (a repository moved from it to this one), so that parked name keeps the original runner, the one to come back to, and this one is only removed.
				if err := g.gh.remove(g.org, repo, from); err != nil {
					errs = append(errs, err)
					continue
				}
				changed = append(changed, fmt.Sprintf("%s: %s=%s removed, %s keeps %s", repo, from, v.Value, to, parkedValue))
				continue
			}
			if err := g.gh.rename(g.org, repo, from, to, v.Value, toExists); err != nil {
				errs = append(errs, err)
				continue
			}
			changed = append(changed, fmt.Sprintf("%s: %s=%s -> %s", repo, from, v.Value, to))
		}
	}
	return changed, errors.Join(errs...)
}

type variable struct {
	Name  string `json:"name"`
	Value string `json:"value"`
}

type github struct {
	api    string
	token  string
	client *http.Client
}

func (c *github) do(method, path string, body any, out any) error {
	var rd io.Reader
	if body != nil {
		b, err := json.Marshal(body)
		if err != nil {
			return err
		}
		rd = bytes.NewReader(b)
	}
	req, err := http.NewRequest(method, c.api+path, rd)
	if err != nil {
		return err
	}
	req.Header.Set("Authorization", "Bearer "+c.token)
	req.Header.Set("Accept", "application/vnd.github+json")
	req.Header.Set("X-GitHub-Api-Version", "2022-11-28")
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	resp, err := c.client.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode/100 != 2 {
		msg, _ := io.ReadAll(io.LimitReader(resp.Body, 512))
		return fmt.Errorf("%s %s: %s: %s", method, path, resp.Status, bytes.TrimSpace(msg))
	}
	if out != nil {
		return json.NewDecoder(resp.Body).Decode(out)
	}
	return nil
}

// repos lists the organization's repositories that are not archived.
func (c *github) repos(org string) ([]string, error) {
	var names []string
	for page := 1; ; page++ {
		var batch []struct {
			Name     string `json:"name"`
			Archived bool   `json:"archived"`
		}
		if err := c.do(http.MethodGet, "/orgs/"+url.PathEscape(org)+"/repos?per_page=100&page="+strconv.Itoa(page), nil, &batch); err != nil {
			return nil, err
		}
		for _, r := range batch {
			if !r.Archived {
				names = append(names, r.Name)
			}
		}
		if len(batch) < 100 {
			return names, nil
		}
	}
}

func (c *github) variables(org, repo string) ([]variable, error) {
	var all []variable
	for page := 1; ; page++ {
		var batch struct {
			Variables []variable `json:"variables"`
		}
		if err := c.do(http.MethodGet, "/repos/"+url.PathEscape(org)+"/"+url.PathEscape(repo)+"/actions/variables?per_page=30&page="+strconv.Itoa(page), nil, &batch); err != nil {
			return nil, err
		}
		all = append(all, batch.Variables...)
		if len(batch.Variables) < 30 {
			return all, nil
		}
	}
}

func (c *github) remove(org, repo, name string) error {
	return c.do(http.MethodDelete, "/repos/"+url.PathEscape(org)+"/"+url.PathEscape(repo)+"/actions/variables/"+url.PathEscape(name), nil, nil)
}

// rename gives a variable a new name: it writes the new one first, so a failure in between leaves the variable under both names rather than under neither.
func (c *github) rename(org, repo, from, to, value string, toExists bool) error {
	base := "/repos/" + url.PathEscape(org) + "/" + url.PathEscape(repo) + "/actions/variables"
	if toExists {
		if err := c.do(http.MethodPatch, base+"/"+url.PathEscape(to), variable{Name: to, Value: value}, nil); err != nil {
			return err
		}
	} else if err := c.do(http.MethodPost, base, variable{Name: to, Value: value}, nil); err != nil {
		return err
	}
	return c.do(http.MethodDelete, base+"/"+url.PathEscape(from), nil, nil)
}
