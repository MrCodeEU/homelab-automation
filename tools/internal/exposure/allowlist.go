package exposure

import (
	"fmt"
	"os"
	"sort"
	"strings"

	"gopkg.in/yaml.v3"
)

// AllowlistPath is the reviewed list of exposures, relative to the repo root.
const AllowlistPath = "services/exposure-allowlist.yml"

// Entry allows one feature of one service: "<stack>/<service>", or for
// external_network the network name.
type Entry struct {
	Service string `yaml:"service"`
	Network string `yaml:"network"`
	Reason  string `yaml:"reason"`
}

// Allowlist maps a feature to its entries.
type Allowlist map[string][]Entry

var features = map[string]bool{
	HostNetwork: true, HostPID: true, Privileged: true,
	DockerSocket: true, NonLoopbackPort: true, ExternalNetwork: true,
}

// LoadAllowlist reads and checks the allowlist: known features, one target
// and a reason per entry, no duplicates.
func LoadAllowlist(path string) (Allowlist, []Problem) {
	content, err := os.ReadFile(path)
	if err != nil {
		return nil, []Problem{{AllowlistPath, err.Error()}}
	}
	var al Allowlist
	if err := yaml.Unmarshal(content, &al); err != nil {
		return nil, []Problem{{AllowlistPath, "not valid YAML: " + err.Error()}}
	}
	var problems []Problem
	seen := map[string]bool{}
	for feature, entries := range al {
		if !features[feature] {
			problems = append(problems, Problem{AllowlistPath, fmt.Sprintf("unknown feature %q", feature)})
			continue
		}
		for _, e := range entries {
			target := e.target(feature)
			switch {
			case target == "":
				problems = append(problems, Problem{AllowlistPath, fmt.Sprintf("%s: an entry without %s", feature, map[bool]string{true: "network", false: "service"}[feature == ExternalNetwork])})
			case strings.TrimSpace(e.Reason) == "":
				problems = append(problems, Problem{AllowlistPath, fmt.Sprintf("%s %s: no reason", feature, target)})
			case seen[feature+" "+target]:
				problems = append(problems, Problem{AllowlistPath, fmt.Sprintf("%s %s: listed twice", feature, target)})
			}
			seen[feature+" "+target] = true
		}
	}
	return al, problems
}

func (e Entry) target(feature string) string {
	if feature == ExternalNetwork {
		return e.Network
	}
	return e.Service
}

// Check compares the findings with the allowlist: a finding without an
// entry, and an entry without a finding, are both problems.
func (al Allowlist) Check(findings []Finding) []Problem {
	allowed := map[string]bool{}
	for feature, entries := range al {
		for _, e := range entries {
			allowed[feature+" "+e.target(feature)] = true
		}
	}
	used := map[string]bool{}
	var problems []Problem
	for _, f := range findings {
		target := f.Stack + "/" + f.Service
		if f.Feature == ExternalNetwork {
			target = f.Service
		}
		key := f.Feature + " " + target
		used[key] = true
		if !allowed[key] {
			problems = append(problems, Problem{f.File, fmt.Sprintf("%s: %s (%s) is not in %s; add it there with a reason, or remove it", target, f.Feature, f.Detail, AllowlistPath)})
		}
	}
	var stale []string
	for key := range allowed {
		if !used[key] {
			stale = append(stale, key)
		}
	}
	sort.Strings(stale)
	for _, key := range stale {
		problems = append(problems, Problem{AllowlistPath, fmt.Sprintf("%s: nothing uses this entry any more; remove it", key)})
	}
	return problems
}
