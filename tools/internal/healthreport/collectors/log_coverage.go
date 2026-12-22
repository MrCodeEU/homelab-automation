// Log coverage: every running container should have its logs in Loki.
// log_error_rate and log_signature only see what reaches Loki, so a service
// whose logs never arrive also has its errors go unnoticed. Two checks:
//
//   - Per host: no docker log line at all in the last hour means log
//     shipping (Alloy, or nas-alloy) is down on that host.
//   - Per container: a running container (cAdvisor inventory in
//     VictoriaMetrics) with no Loki line in 7 days. 7 days, not 24 h:
//     idle databases and caches are often silent for a day. Containers that
//     log nothing at all by design are listed in silentContainers.
package collectors

import (
	"fmt"
	"sort"

	hr "github.com/MrCodeEU/homelab-automation/tools/internal/healthreport"
)

// silentContainers write nothing to stdout/stderr, checked 2026-12-19 with
// `docker logs --since 168h` (0 lines each). A container listed here is
// still covered by the per-host check. ollama-lan (socat without -v) was
// checked the same way on 2026-12-22.
var silentContainers = map[string]bool{
	"mailcowdockerized-memcached-mailcow-1": true,
	"ollama-lan":                            true,
	"opencloud-thumbnails":                  true,
	"Photon":                                true,
}

type hostContainer struct{ host, name string }

// logCoverageGaps returns the hosts that shipped no docker logs recently and
// the running containers without any Loki stream, both sorted. Hosts are
// taken from the running inventory, so a host without containers is not
// judged.
func logCoverageGaps(running []hostContainer, logged7d map[hostContainer]bool, hostsLogging1h map[string]bool) (silentHosts []string, missing []hostContainer) {
	hosts := map[string]bool{}
	for _, c := range running {
		hosts[c.host] = true
	}
	for h := range hosts {
		if !hostsLogging1h[h] {
			silentHosts = append(silentHosts, h)
		}
	}
	sort.Strings(silentHosts)

	down := map[string]bool{}
	for _, h := range silentHosts {
		down[h] = true
	}
	for _, c := range running {
		// A whole host down is one finding, not one per container.
		if down[c.host] || silentContainers[c.name] || hr.IsEphemeral(c.name) {
			continue
		}
		if !logged7d[c] {
			missing = append(missing, c)
		}
	}
	sort.Slice(missing, func(i, j int) bool {
		if missing[i].host != missing[j].host {
			return missing[i].host < missing[j].host
		}
		return missing[i].name < missing[j].name
	})
	return silentHosts, missing
}

func init() {
	hr.RegisterCollector("log_coverage", collectLogCoverage)
}

func collectLogCoverage(cfg hr.Config, rules hr.RulesFile) *hr.CollectorResult {
	result := hr.NewCollectorResult("log_coverage")

	rows, err := vmQuery(cfg, `count by(instance, name) (container_last_seen{name!=""})`)
	if err != nil {
		panic(err)
	}
	seen := map[hostContainer]bool{}
	var running []hostContainer
	for _, s := range rows {
		c := hostContainer{s.metric["instance"], s.metric["name"]}
		if c.host == "" || c.name == "" || seen[c] {
			continue
		}
		seen[c] = true
		running = append(running, c)
	}

	streams, err := lokiQueryInstant(cfg, `sum by (host, container) (count_over_time({job="docker"}[7d]))`)
	if err != nil {
		panic(err)
	}
	logged := map[hostContainer]bool{}
	for _, s := range streams {
		if s.value > 0 {
			logged[hostContainer{s.metric["host"], s.metric["container"]}] = true
		}
	}

	recent, err := lokiQueryInstant(cfg, `sum by (host) (count_over_time({job="docker"}[1h]))`)
	if err != nil {
		panic(err)
	}
	hostsLogging := map[string]bool{}
	for _, s := range recent {
		if s.value > 0 {
			hostsLogging[s.metric["host"]] = true
		}
	}

	silentHosts, missing := logCoverageGaps(running, logged, hostsLogging)
	result.Data = map[string]any{
		"running":      len(running),
		"silent_hosts": silentHosts,
		"missing":      len(missing),
	}
	for _, h := range silentHosts {
		result.Observations = append(result.Observations, &hr.Observation{
			ID: "log_shipping_stopped." + h + ".", Collector: "log_coverage", Subject: h,
			Kind: "log_shipping_stopped", Value: true, Severity: "info",
			Evidence: map[string]any{"logql": `sum by (host) (count_over_time({job="docker"}[1h]))`},
			Message: fmt.Sprintf("%s: no container logs reached Loki in the last hour - is Alloy running there?", h),
		})
	}
	for _, c := range missing {
		result.Observations = append(result.Observations, &hr.Observation{
			ID: fmt.Sprintf("log_coverage_missing.%s.%s", c.host, c.name), Collector: "log_coverage", Subject: c.host,
			Kind: "log_coverage_missing", Value: c.name, Severity: "info",
			Message: fmt.Sprintf("%s: container %s has no logs in Loki for 7 days - not shipped, or silent by design (then add it to silentContainers)", c.host, c.name),
		})
	}
	return result
}
