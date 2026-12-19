package collectors

import (
	"encoding/json"
	"strings"
	"testing"
)

func alertsFixture(t *testing.T, raw string) []any {
	t.Helper()
	var out []any
	if err := json.Unmarshal([]byte(raw), &out); err != nil {
		t.Fatal(err)
	}
	return out
}

func TestDependabotRollupOneObservationPerRepo(t *testing.T) {
	alerts := alertsFixture(t, `[
	  {"number": 1, "security_advisory": {"severity": "medium"}, "dependency": {"package": {"name": "webpack"}}},
	  {"number": 2, "security_advisory": {"severity": "HIGH"}, "dependency": {"package": {"name": "webpack"}}},
	  {"number": 3, "security_advisory": {"severity": "low"}, "dependency": {"package": {"name": "ws"}}}
	]`)
	obs := dependabotRollup("o/r", "r", alerts, false)
	if obs == nil || obs.ID != "dependabot_alerts.r." || obs.Value != "high" {
		t.Fatalf("got %+v", obs)
	}
	want := "o/r: 3 open runtime Dependabot alert(s) (1 high, 1 medium, 1 low) - most in webpack (2), ws (1)"
	if obs.Message != want {
		t.Fatalf("message\n got %q\nwant %q", obs.Message, want)
	}
	if !strings.HasSuffix(obs.Evidence["url"].(string), "/o/r/security/dependabot") {
		t.Fatalf("url %v", obs.Evidence["url"])
	}
}

func TestDependabotRollupNoAlerts(t *testing.T) {
	if obs := dependabotRollup("o/r", "r", nil, false); obs != nil {
		t.Fatalf("want nil, got %+v", obs)
	}
}

func TestDependabotRollupFullPageIsLowerBound(t *testing.T) {
	alerts := alertsFixture(t, `[{"number": 1, "security_advisory": {"severity": "low"}, "dependency": {"package": {"name": "x"}}}]`)
	if obs := dependabotRollup("o/r", "r", alerts, true); !strings.HasPrefix(obs.Message, "o/r: 1+ open") {
		t.Fatalf("got %q", obs.Message)
	}
}
