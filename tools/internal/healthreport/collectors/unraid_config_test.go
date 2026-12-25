package collectors

import (
	"strings"
	"testing"
	"time"

	hr "github.com/MrCodeEU/homelab-automation/tools/internal/healthreport"
)

func unraidConfigSections(items map[string]any) map[string]any {
	return map[string]any{"unraid_config": map[string]any{
		"status": "ok", "data": map[string]any{"items": items},
	}}
}

func runUnraidConfig(t *testing.T, dir string, items map[string]any, now time.Time) []*hr.Observation {
	t.Helper()
	result := &hr.CollectorResult{}
	unraidConfigObservations(result, "nas", unraidConfigSections(items), dir, now)
	return result.Observations
}

func TestUnraidConfigDrift(t *testing.T) {
	dir := t.TempDir()
	day := 24 * time.Hour
	start := time.Date(2026, 12, 26, 6, 0, 0, 0, time.UTC)
	base := map[string]any{
		"plugin/rclone":                      "installed",
		"share/Sync":                         "aaaa",
		"user_script/delete_dangling_images": "weekly 1111",
	}

	obs := runUnraidConfig(t, dir, base, start)
	if len(obs) != 1 || obs[0].Kind != "unraid_config_baseline" || obs[0].Value != 3 {
		t.Fatalf("first run: want one baseline observation for 3 items, got %+v", obs)
	}

	if obs := runUnraidConfig(t, dir, base, start.Add(day)); len(obs) != 0 {
		t.Fatalf("unchanged: want no observations, got %+v", obs)
	}

	changed := map[string]any{
		"plugin/tailscale":                   "installed", // added
		"share/Sync":                         "bbbb",      // content changed
		"user_script/delete_dangling_images": "daily 1111",
		// plugin/rclone removed
	}
	obs = runUnraidConfig(t, dir, changed, start.Add(2*day))
	got := map[string]string{}
	for _, o := range obs {
		if o.Kind != "unraid_config_change" {
			t.Fatalf("unexpected kind %q", o.Kind)
		}
		got[o.Evidence["item"].(string)] = o.Value.(string) + " " + o.Message
	}
	want := map[string]string{
		"plugin/tailscale":                   "added",
		"plugin/rclone":                      "removed",
		"share/Sync":                         "changed",
		"user_script/delete_dangling_images": "changed",
	}
	if len(got) != len(want) {
		t.Fatalf("want %d changes, got %v", len(want), got)
	}
	for item, what := range want {
		if !strings.HasPrefix(got[item], what+" ") {
			t.Errorf("%s: want %s, got %q", item, what, got[item])
		}
	}
	if !strings.Contains(got["user_script/delete_dangling_images"], "schedule weekly -> daily") {
		t.Errorf("schedule change not named: %q", got["user_script/delete_dangling_images"])
	}
	if !strings.Contains(got["share/Sync"], "(content)") || strings.Contains(got["share/Sync"], "bbbb") {
		t.Errorf("share change must not show hashes: %q", got["share/Sync"])
	}

	// Still reported during the window, gone after it.
	if obs := runUnraidConfig(t, dir, changed, start.Add(8*day)); len(obs) != 4 {
		t.Fatalf("inside window: want 4, got %d", len(obs))
	}
	if obs := runUnraidConfig(t, dir, changed, start.Add(10*day)); len(obs) != 0 {
		t.Fatalf("after window: want none, got %+v", obs)
	}
}

func TestUnraidConfigSkipsFailedSection(t *testing.T) {
	dir := t.TempDir()
	result := &hr.CollectorResult{}
	sections := map[string]any{"unraid_config": map[string]any{"status": "error", "error": "boom"}}
	unraidConfigObservations(result, "nas", sections, dir, time.Now())
	if len(result.Observations) != 0 {
		t.Fatalf("failed section must not touch the baseline, got %+v", result.Observations)
	}
	if obs := runUnraidConfig(t, dir, map[string]any{"plugin/a": "installed"}, time.Now()); len(obs) != 1 || obs[0].Kind != "unraid_config_baseline" {
		t.Fatalf("baseline must still be first-run after a failed section, got %+v", obs)
	}
}
