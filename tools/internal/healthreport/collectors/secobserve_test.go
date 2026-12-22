package collectors

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	hr "github.com/MrCodeEU/homelab-automation/tools/internal/healthreport"
)

// soObs builds one observation as SecObserve serialises it (decimals as
// strings).
func soObs(cve, product, image, created string, fix bool, epss any, sources ...string) map[string]any {
	found := []map[string]string{}
	for _, s := range sources {
		found = append(found, map[string]string{"source": s})
	}
	return map[string]any{
		"title": cve, "vulnerability_id": cve, "current_severity": "Critical",
		"fix_available": fix, "epss_score": epss, "created": created,
		"origin_docker_image_name_tag": image, "upload_filename": "trivy-x.cdx.json",
		"cve_found_in": found,
		"product_data": map[string]string{"name": product, "product_group_name": "nas host"},
	}
}

// fakeSecObserve serves the endpoints the collector reads. The first page of
// observations links to a second one on the backend's own host, as
// SecObserve does behind a proxy.
func fakeSecObserve(t *testing.T, now, lastImport time.Time) *httptest.Server {
	t.Helper()
	fresh := now.Add(-time.Hour).Format(time.RFC3339Nano)
	old := now.AddDate(0, 0, -10).Format(time.RFC3339Nano)
	page := func(w http.ResponseWriter, next string, results ...map[string]any) {
		body := map[string]any{"next": nil, "results": results}
		if next != "" {
			body["next"] = next
		}
		_ = json.NewEncoder(w).Encode(body)
	}
	return httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/api/authentication/authenticate/" {
			var body map[string]string
			_ = json.NewDecoder(r.Body).Decode(&body)
			if body["username"] != "importer" || body["password"] != "secret" {
				w.WriteHeader(http.StatusUnauthorized)
				return
			}
			_, _ = w.Write([]byte(`{"jwt":"tok"}`))
			return
		}
		if r.Header.Get("Authorization") != "JWT tok" {
			w.WriteHeader(http.StatusUnauthorized)
			return
		}
		q := r.URL.Query()
		switch strings.TrimPrefix(r.URL.Path, "/api/") {
		case "observations/":
			if q.Get("current_status") != "Open" {
				t.Errorf("observations without current_status=Open: %s", r.URL.RawQuery)
			}
			if q.Get("cve_known_exploited") == "true" {
				page(w, "",
					soObs("CVE-2026-0001", "paperless", "gotenberg:8.40", old, true, "99.9", "CISA KEV", "PoC GitHub"),
					soObs("CVE-2026-0001", "immich", "gotenberg:8.40", old, true, "99.9", "CISA KEV"),
					// a public PoC alone is not "exploited in the wild"
					soObs("CVE-2026-0002", "immich", "redis:7", old, true, "1.0", "PoC GitHub"))
				return
			}
			if got := q["current_severity"]; len(got) != 2 {
				t.Errorf("want Critical and High, got %v", got)
			}
			if q.Get("page") == "" {
				page(w, "http://127.0.0.1:5000/api/observations/?page=2&"+r.URL.RawQuery,
					soObs("CVE-2026-0003", "immich", "immich-server:v2", fresh, true, "42.5"),
					soObs("CVE-2026-0004", "immich", "immich-server:v2", fresh, false, "80"),
					soObs("CVE-2026-0005", "sure", "sure:1", old, true, nil))
				return
			}
			page(w, "",
				soObs("CVE-2026-0006", "sure", "sure:1", old, true, "9.9"),
				soObs("CVE-2026-0001", "paperless", "gotenberg:8.40", old, true, "99.9", "CISA KEV"))
		case "products/":
			page(w, "", map[string]any{"id": 1, "name": "immich", "product_group_name": "nas host"},
				map[string]any{"id": 2, "name": "public", "product_group_name": "external"},
				map[string]any{"id": 3, "name": "nas host", "product_group_name": ""})
		case "vulnerability_checks/":
			page(w, "", map[string]any{"product": 1, "last_import": lastImport.Format(time.RFC3339Nano)},
				map[string]any{"product": 2, "last_import": now.Add(-2 * time.Hour).Format(time.RFC3339Nano)})
		default:
			w.WriteHeader(http.StatusNotFound)
		}
	}))
}

func soByKind(obs []*hr.Observation) map[string][]*hr.Observation {
	out := map[string][]*hr.Observation{}
	for _, o := range obs {
		out[o.Kind] = append(out[o.Kind], o)
	}
	return out
}

func TestSecObserveCollector(t *testing.T) {
	now := time.Now()
	srv := fakeSecObserve(t, now, now.Add(-50*time.Hour))
	defer srv.Close()

	res := collectSecObserve(hr.Config{SecObserveURL: srv.URL, SecObservePassword: "secret", LookbackHours: 24}, hr.RulesFile{})
	if res.Status == "unavailable" {
		t.Fatalf("collector unavailable: %s", res.Error)
	}
	kinds := soByKind(res.Observations)

	kev := kinds["vuln_known_exploited"]
	if len(kev) != 1 || kev[0].ID != "vuln_known_exploited.CVE-2026-0001." || kev[0].Value != 2 {
		t.Fatalf("want one KEV observation for CVE-2026-0001 over 2 targets, got %+v", kev)
	}
	if !strings.Contains(kev[0].Message, "(CISA KEV)") || !strings.Contains(kev[0].Message, "immich: gotenberg:8.40") {
		t.Errorf("KEV message: %s", kev[0].Message)
	}

	// 0003 (42.5%, fixable) only: 0004 has no fix, 0005 no EPSS, 0006 is
	// under the threshold, 0001 is already a KEV line. Page 2 was read.
	epss := kinds["vuln_high_epss"]
	if len(epss) != 1 || epss[0].Subject != "CVE-2026-0003" || !strings.Contains(epss[0].Message, "42%") {
		t.Fatalf("want one EPSS observation for CVE-2026-0003 at 42%%, got %+v", epss)
	}

	fresh := kinds["vuln_new_fixable"]
	if len(fresh) != 1 || fresh[0].Subject != "immich: immich-server:v2" || fresh[0].Value != 1 {
		t.Fatalf("want one new-fixable line for immich-server, got %+v", fresh)
	}

	stale := kinds["vuln_scan_stale"]
	if len(stale) != 1 || stale[0].Subject != "nas host" {
		t.Fatalf("want nas host stale (50h), external fresh, got %+v", stale)
	}
}

func TestSecObserveUnconfigured(t *testing.T) {
	res := collectSecObserve(hr.Config{}, hr.RulesFile{})
	if res.Status != "unavailable" {
		t.Fatalf("want unavailable without URL/password, got %q", res.Status)
	}
}

func TestSoTarget(t *testing.T) {
	var o soObservation
	o.Product.Name = "nuc-system"
	o.UploadFilename = "trivy-host_packages.cdx.json"
	if got := soTarget(o); got != "nuc-system: host packages" {
		t.Errorf("host packages: %q", got)
	}
	o.Product.Name, o.Hostname = "public", "photos.example"
	if got := soTarget(o); got != "public: photos.example" {
		t.Errorf("nuclei: %q", got)
	}
}
