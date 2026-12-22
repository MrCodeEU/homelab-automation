// Reads the nightly Trivy/Nuclei results from SecObserve (services/secobserve)
// so the daily report can say what needs attention without anyone opening
// SecObserve. SecObserve holds everything, including the unfixable noise;
// this collector surfaces only what is actionable:
//
//   - vuln_known_exploited: an open observation is on a KEV list (CISA or
//     VulnCheck). SecObserve also marks CVEs with a public PoC on GitHub as
//     "found in" an exploit source; that is hundreds of routine findings and
//     deliberately not a crit. One observation per CVE, not per scan target:
//     a KEV-listed library sits in many images and must read as one thing.
//   - vuln_high_epss: an open, fixable Critical/High CVE whose EPSS score
//     (probability of exploitation in the next 30 days) is at least
//     soEPSSThreshold. Also per CVE. SecObserve fills EPSS and the exploit
//     sources itself, daily.
//   - vuln_new_fixable: Critical/High observations created within the
//     lookback window that already have a fix available.
//   - vuln_scan_stale: a product group's newest import is old, i.e. a
//     nightly timer stopped. Per group (one per scanned host, plus
//     "external" for Nuclei), not per product: products of removed services
//     are never deleted and would warn forever.
//
// One observation per scan target (product + image), not per finding, so an
// unpatched estate is a few dozen lines, not thousands. Observation IDs are
// the same as the retired DefectDojo collector's, so seen-state carries over.
//
// Account: SecObserve's local superuser `importer` (services/secobserve),
// one login per run - SecObserve rate-limits logins.
package collectors

import (
	"bytes"
	"encoding/json"
	"fmt"
	"net/http"
	"net/url"
	"sort"
	"strconv"
	"strings"
	"time"

	hr "github.com/MrCodeEU/homelab-automation/tools/internal/healthreport"
)

// The timers run nightly; a day and a half without an import means a
// missed run, not just a late one.
const soScanStaleAfter = 36 * time.Hour

// In percent, as SecObserve stores EPSS. A 10% chance of exploitation within
// 30 days is roughly the top few percent of all CVEs; below that a fixable
// finding is routine patching, not a page.
const soEPSSThreshold = 10.0

// The exploit sources in cve_found_in that mean "exploited in the wild".
var soKEVSources = map[string]bool{"CISA KEV": true, "VulnCheck KEV": true}

func init() {
	hr.RegisterCollector("secobserve", collectSecObserve)
}

// soNumber decodes a DRF decimal, which arrives as a string ("99.999"), or
// null.
type soNumber struct {
	Value float64
	Set   bool
}

func (n *soNumber) UnmarshalJSON(raw []byte) error {
	s := strings.Trim(string(raw), `"`)
	if s == "" || s == "null" {
		*n = soNumber{}
		return nil
	}
	v, err := strconv.ParseFloat(s, 64)
	if err != nil {
		return err
	}
	*n = soNumber{Value: v, Set: true}
	return nil
}

type soObservation struct {
	Title           string   `json:"title"`
	Severity        string   `json:"current_severity"`
	VulnerabilityID string   `json:"vulnerability_id"`
	FixAvailable    *bool    `json:"fix_available"`
	EPSS            soNumber `json:"epss_score"`
	Created         string   `json:"created"`
	UploadFilename  string   `json:"upload_filename"`
	Image           string   `json:"origin_docker_image_name_tag"`
	Hostname        string   `json:"origin_endpoint_hostname"`
	CVEFoundIn      []struct {
		Source string `json:"source"`
	} `json:"cve_found_in"`
	Product struct {
		Name  string `json:"name"`
		Group string `json:"product_group_name"`
	} `json:"product_data"`
}

type soProduct struct {
	ID    int    `json:"id"`
	Name  string `json:"name"`
	Group string `json:"product_group_name"`
}

type soCheck struct {
	Product    int    `json:"product"`
	LastImport string `json:"last_import"`
}

type soClient struct {
	base string
	jwt  string
}

func collectSecObserve(cfg hr.Config, rules hr.RulesFile) *hr.CollectorResult {
	result := hr.NewCollectorResult("secobserve")
	if cfg.SecObserveURL == "" || cfg.SecObservePassword == "" {
		result.Status = "unavailable"
		result.Error = "no HEALTHREPORT_SO_URL / HEALTHREPORT_SO_PASSWORD configured"
		return result
	}

	client, err := soLogin(cfg.SecObserveURL, cfg.SecObservePassword)
	if err != nil {
		panic(err)
	}

	var findings, exploited []soObservation
	var products []soProduct
	var checks []soCheck
	soMust(soList(client, "observations", url.Values{
		"current_status": {"Open"}, "current_severity": {"Critical", "High"},
	}, &findings))
	soMust(soList(client, "observations", url.Values{
		"current_status": {"Open"}, "cve_known_exploited": {"true"},
	}, &exploited))
	soMust(soList(client, "products", nil, &products))
	soMust(soList(client, "vulnerability_checks", nil, &checks))

	since := time.Now().Add(-time.Duration(cfg.LookbackHours) * time.Hour)
	result.Observations = append(result.Observations, soFindingObservations(findings, exploited, since)...)
	result.Observations = append(result.Observations, soStaleObservations(products, checks, time.Now())...)
	return result
}

func soMust(err error) {
	if err != nil {
		panic(err)
	}
}

// soTarget names what was scanned: "immich: ghcr.io/immich-app/...:v2",
// "nuc-system: host packages", "public: photos.example".
func soTarget(o soObservation) string {
	what := o.Image
	switch {
	case what != "":
	case o.Hostname != "":
		what = o.Hostname
	case strings.Contains(o.UploadFilename, "host_packages"):
		what = "host packages"
	default:
		what = o.UploadFilename
	}
	return o.Product.Name + ": " + what
}

func soName(o soObservation) string {
	if o.VulnerabilityID != "" {
		return o.VulnerabilityID
	}
	return o.Title
}

func soKnownExploited(o soObservation) bool {
	for _, f := range o.CVEFoundIn {
		if soKEVSources[f.Source] {
			return true
		}
	}
	return false
}

func soFixable(o soObservation) bool { return o.FixAvailable != nil && *o.FixAvailable }

func soFindingObservations(findings, exploited []soObservation, since time.Time) []*hr.Observation {
	type group struct {
		count int
		ids   []string
	}
	fresh := map[string]*group{}
	for _, f := range findings {
		created, err := time.Parse(time.RFC3339Nano, f.Created)
		if err != nil || created.Before(since) || !soFixable(f) {
			continue
		}
		label := soTarget(f)
		g := fresh[label]
		if g == nil {
			g = &group{}
			fresh[label] = g
		}
		g.count++
		g.ids = append(g.ids, soName(f))
	}
	labels := make([]string, 0, len(fresh))
	for label := range fresh {
		labels = append(labels, label)
	}
	sort.Strings(labels)
	var out []*hr.Observation
	for _, label := range labels {
		g := fresh[label]
		sort.Strings(g.ids)
		g.ids = soUnique(g.ids)
		out = append(out, &hr.Observation{
			ID: "vuln_new_fixable." + label + ".", Collector: "secobserve", Subject: label, Kind: "vuln_new_fixable",
			Value: g.count, Unit: "findings",
			Message: fmt.Sprintf("%d new Critical/High finding(s) with a fix available in %s, e.g. %s",
				g.count, label, strings.Join(soFirstN(g.ids, 3), ", ")),
			Evidence: map[string]any{"examples": soFirstN(g.ids, 3)}, Severity: "info",
		})
	}

	var kev []soObservation
	for _, o := range exploited {
		if soKnownExploited(o) {
			kev = append(kev, o)
		}
	}
	out = append(out, soCVEObservations(kev, "vuln_known_exploited", func(soObservation) bool { return true })...)
	out = append(out, soCVEObservations(findings, "vuln_high_epss", func(o soObservation) bool {
		return soFixable(o) && !soKnownExploited(o) && o.EPSS.Set && o.EPSS.Value >= soEPSSThreshold
	})...)
	return out
}

// soCVEObservations emits one observation per CVE over the observations that
// pass keep, counting distinct scan targets.
func soCVEObservations(findings []soObservation, kind string, keep func(soObservation) bool) []*hr.Observation {
	type cve struct {
		targets map[string]bool
		sources map[string]bool
		epss    float64
	}
	groups := map[string]*cve{}
	for _, f := range findings {
		if !keep(f) {
			continue
		}
		name := soName(f)
		g := groups[name]
		if g == nil {
			g = &cve{targets: map[string]bool{}, sources: map[string]bool{}}
			groups[name] = g
		}
		g.targets[soTarget(f)] = true
		for _, s := range f.CVEFoundIn {
			if soKEVSources[s.Source] {
				g.sources[s.Source] = true
			}
		}
		if f.EPSS.Set && f.EPSS.Value > g.epss {
			g.epss = f.EPSS.Value
		}
	}
	names := make([]string, 0, len(groups))
	for name := range groups {
		names = append(names, name)
	}
	sort.Strings(names)

	var out []*hr.Observation
	for _, name := range names {
		g := groups[name]
		targets := soKeys(g.targets)
		examples := strings.Join(soFirstN(targets, 3), ", ")
		var message string
		if kind == "vuln_known_exploited" {
			message = fmt.Sprintf("%s is actively exploited (%s) and affects %d scan target(s), e.g. %s",
				name, strings.Join(soKeys(g.sources), ", "), len(targets), examples)
		} else {
			message = fmt.Sprintf("%s has a %.0f%% exploitation probability (EPSS) with a fix available and affects %d scan target(s), e.g. %s",
				name, g.epss, len(targets), examples)
		}
		evidence := map[string]any{"targets": soFirstN(targets, 10), "target_count": len(targets)}
		if g.epss > 0 {
			evidence["epss_percent"] = g.epss
		}
		if len(g.sources) > 0 {
			evidence["sources"] = soKeys(g.sources)
		}
		out = append(out, &hr.Observation{
			ID: kind + "." + name + ".", Collector: "secobserve", Subject: name, Kind: kind,
			Value: len(targets), Unit: "targets", Message: message, Evidence: evidence, Severity: "info",
		})
	}
	return out
}

func soStaleObservations(products []soProduct, checks []soCheck, now time.Time) []*hr.Observation {
	group := map[int]string{}
	for _, p := range products {
		if p.Group != "" {
			group[p.ID] = p.Group
		}
	}
	newest := map[string]time.Time{}
	for _, c := range checks {
		g, ok := group[c.Product]
		if !ok {
			continue
		}
		last, err := time.Parse(time.RFC3339Nano, c.LastImport)
		if err != nil {
			continue
		}
		if last.After(newest[g]) {
			newest[g] = last
		}
	}
	var out []*hr.Observation
	for _, g := range soKeys(newest) {
		age := now.Sub(newest[g])
		if age <= soScanStaleAfter {
			continue
		}
		out = append(out, &hr.Observation{
			ID: "vuln_scan_stale." + g + ".", Collector: "secobserve", Subject: g, Kind: "vuln_scan_stale",
			Value: int(age.Hours()), Unit: "hours",
			Message:  fmt.Sprintf("last %s scan was %d hours ago - the nightly timer may have stopped", g, int(age.Hours())),
			Evidence: map[string]any{"last_scan": newest[g].Format(time.RFC3339)}, Severity: "info",
		})
	}
	return out
}

func soKeys[V any](m map[string]V) []string {
	out := make([]string, 0, len(m))
	for k := range m {
		out = append(out, k)
	}
	sort.Strings(out)
	return out
}

func soUnique(sorted []string) []string {
	out := sorted[:0]
	for i, s := range sorted {
		if i == 0 || s != sorted[i-1] {
			out = append(out, s)
		}
	}
	return out
}

func soFirstN(in []string, n int) []string {
	if len(in) <= n {
		return in
	}
	return in[:n]
}

func soLogin(base, password string) (*soClient, error) {
	base = strings.TrimRight(base, "/")
	body, _ := json.Marshal(map[string]string{"username": "importer", "password": password})
	client := &http.Client{Timeout: 30 * time.Second}
	resp, err := client.Post(base+"/api/authentication/authenticate/", "application/json", bytes.NewReader(body))
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("secobserve login: HTTP %d", resp.StatusCode)
	}
	var out struct {
		JWT string `json:"jwt"`
	}
	if err := json.NewDecoder(resp.Body).Decode(&out); err != nil || out.JWT == "" {
		return nil, fmt.Errorf("secobserve login: no jwt in response")
	}
	return &soClient{base: base, jwt: out.JWT}, nil
}

// soList pages through a DRF page-number list endpoint by following `next`,
// appending every result to out.
func soList[T any](c *soClient, resource string, filter url.Values, out *[]T) error {
	q := url.Values{}
	for k, v := range filter {
		q[k] = v
	}
	q.Set("page_size", "500")
	next := fmt.Sprintf("%s/api/%s/?%s", c.base, resource, q.Encode())
	for pages := 0; next != ""; pages++ {
		if pages > 200 {
			return fmt.Errorf("secobserve %s: more than 200 pages", resource)
		}
		resp, err := httpGet(next, 120*time.Second,
			func(r *http.Request) { r.Header.Set("Authorization", "JWT "+c.jwt) })
		if err != nil {
			return err
		}
		var page struct {
			Next    *string `json:"next"`
			Results []T     `json:"results"`
		}
		err = json.NewDecoder(resp.Body).Decode(&page)
		resp.Body.Close()
		if err != nil {
			return fmt.Errorf("secobserve %s: %w", resource, err)
		}
		*out = append(*out, page.Results...)
		next = ""
		if page.Next != nil && len(page.Results) > 0 {
			// `next` carries the backend's own host (127.0.0.1:5000 inside
			// the container); keep our base and take only path + query.
			u, err := url.Parse(*page.Next)
			if err != nil {
				return fmt.Errorf("secobserve %s: bad next link: %w", resource, err)
			}
			next = c.base + u.RequestURI()
		}
	}
	return nil
}
