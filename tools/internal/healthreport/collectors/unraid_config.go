package collectors

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"

	hr "github.com/MrCodeEU/homelab-automation/tools/internal/healthreport"
)

// Drift detection for the Unraid settings the repository does not own:
// plugins, flash configs, share configs and hand-made User Scripts
// (section unraid_config of the facts script, names and content hashes
// only). The repository deliberately does not take them over while
// Unraid 8's config model is unknown (#810), so the healthreport only
// says when one changes.
//
// The last seen items live in a state file per host. The first run only
// records them. After that every added, removed or changed item is a
// warn for unraidConfigChangeWindow, then counts as accepted: a change
// made on purpose needs no action, and an unexpected one has been in a
// week of daily reports.
const unraidConfigChangeWindow = 7 * 24 * time.Hour

type unraidConfigChange struct {
	From string `json:"from"`
	To   string `json:"to"`
	At   string `json:"at"`
}

type unraidConfigState struct {
	Items   map[string]string             `json:"items"`
	Changes map[string]unraidConfigChange `json:"changes"`
}

func unraidConfigStatePath(stateDir, host string) string {
	return filepath.Join(stateDir, "unraid-config-"+host+".json")
}

func unraidConfigObservations(result *hr.CollectorResult, host string, sections map[string]any, stateDir string, now time.Time) {
	data, ok := section(sections, "unraid_config")
	if !ok || stateDir == "" {
		return
	}
	raw, _ := data["items"].(map[string]any)
	if len(raw) == 0 {
		return
	}
	current := make(map[string]string, len(raw))
	for key, value := range raw {
		current[key] = fmt.Sprint(value)
	}

	path := unraidConfigStatePath(stateDir, host)
	var state unraidConfigState
	content, err := os.ReadFile(path)
	firstRun := os.IsNotExist(err)
	if err != nil && !firstRun {
		result.Observations = append(result.Observations, unraidConfigStateError(host, err))
		return
	}
	if !firstRun {
		if err := json.Unmarshal(content, &state); err != nil {
			result.Observations = append(result.Observations, unraidConfigStateError(host, err))
			return
		}
	}
	if state.Changes == nil {
		state.Changes = map[string]unraidConfigChange{}
	}

	stamp := now.UTC().Format(time.RFC3339)
	if !firstRun {
		for _, key := range unionKeys(state.Items, current) {
			before, after := state.Items[key], current[key]
			if before != after {
				state.Changes[key] = unraidConfigChange{From: before, To: after, At: stamp}
			}
		}
	}
	state.Items = current

	keys := make([]string, 0, len(state.Changes))
	for key, change := range state.Changes {
		at, err := time.Parse(time.RFC3339, change.At)
		if err != nil || now.Sub(at) > unraidConfigChangeWindow {
			delete(state.Changes, key)
			continue
		}
		keys = append(keys, key)
	}
	sort.Strings(keys)

	if err := writeUnraidConfigState(path, state); err != nil {
		result.Observations = append(result.Observations, unraidConfigStateError(host, err))
	}

	if firstRun {
		result.Observations = append(result.Observations, &hr.Observation{
			ID: "unraid_config_baseline." + host + ".", Collector: "ssh_facts", Subject: host,
			Kind: "unraid_config_baseline", Value: len(current),
			Message:  fmt.Sprintf("%s: recorded %d Unraid settings as the baseline for drift detection", host, len(current)),
			Severity: "info",
		})
		return
	}
	for _, key := range keys {
		change := state.Changes[key]
		what := "changed"
		switch {
		case change.From == "":
			what = "added"
		case change.To == "":
			what = "removed"
		}
		result.Observations = append(result.Observations, &hr.Observation{
			ID: "unraid_config_change." + host + "." + key, Collector: "ssh_facts", Subject: host,
			Kind: "unraid_config_change", Value: what,
			Message: fmt.Sprintf("%s: Unraid %s %s %s on %s (not managed by the repository; shown for 7 days)",
				host, strings.Replace(key, "/", " ", 1), what, unraidConfigDetail(change), change.At[:10]),
			Evidence: map[string]any{"item": key, "from": change.From, "to": change.To, "at": change.At},
			Severity: "info",
		})
	}
}

// unraidConfigDetail names the visible part of a change: a User Script's
// schedule ("weekly 0a1b..."), never more than the facts script sent.
func unraidConfigDetail(change unraidConfigChange) string {
	if change.From == "" || change.To == "" {
		return ""
	}
	before, after := strings.Fields(change.From), strings.Fields(change.To)
	if len(before) == 2 && len(after) == 2 && before[0] != after[0] {
		return fmt.Sprintf("(schedule %s -> %s)", before[0], after[0])
	}
	return "(content)"
}

func unraidConfigStateError(host string, err error) *hr.Observation {
	return &hr.Observation{
		ID: "unraid_config_state." + host + ".", Collector: "ssh_facts", Subject: host,
		Kind: "unraid_config_state", Value: true,
		Message:  fmt.Sprintf("%s: Unraid drift state unusable: %v", host, err),
		Severity: "info",
	}
}

func writeUnraidConfigState(path string, state unraidConfigState) error {
	payload, err := json.MarshalIndent(state, "", "  ")
	if err != nil {
		return err
	}
	tmp := path + ".tmp"
	if err := os.WriteFile(tmp, payload, 0o644); err != nil {
		return err
	}
	return os.Rename(tmp, path)
}

func unionKeys(a, b map[string]string) []string {
	seen := map[string]bool{}
	keys := []string{}
	for _, m := range []map[string]string{a, b} {
		for key := range m {
			if !seen[key] {
				seen[key] = true
				keys = append(keys, key)
			}
		}
	}
	sort.Strings(keys)
	return keys
}
