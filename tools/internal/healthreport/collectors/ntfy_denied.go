// Watches Caddy's access log for denied ntfy requests. ntfy's server.yml
// sets auth-default-access: deny-all and only grants read-write to the
// topics in ntfy_topic_whitelist (openvox/data/common.yaml) - a topic
// missing from that list otherwise fails silently for whoever publishes or
// subscribes to it. This surfaces the denial instead, so a forgotten topic
// gets caught rather than just quietly stopping.
package collectors

import (
	"encoding/json"
	"fmt"
	"regexp"
	"sort"
	"strings"

	hr "github.com/MrCodeEU/homelab-automation/tools/internal/healthreport"
)

const ntfyHost = "ntfy.mljr.eu"

// 403: no grant for the topic. 401: credentials ntfy does not accept (a
// revoked or mistyped token).
var ntfyDenied = fmt.Sprintf(`{job="caddy"} | json | request_host="%s" and (status = 403 or status = 401)`, ntfyHost)

// Successful requests without an Authorization header (Caddy logs the header
// redacted, so its presence still shows). While the clients move to tokens
// (#810) these are the ones still to move; after the cutover anonymous
// requests fail and show up as denials instead. GET / is the web app and
// Kuma's availability check, not a topic.
var ntfyAnonymous = fmt.Sprintf(`{job="caddy"} != "\"Authorization\"" | json | request_host="%s" and status < 400 and (request_method != "GET" or request_uri != "/")`, ntfyHost)

// Denied subscribes and path-based publishes carry the topic in the URL
// (e.g. /docker-updates/json); ntfy also accepts JSON-body publishes to
// "/" (Uptime-Kuma, diun both do this), where the topic lives in the body,
// not the path - Caddy's access log never sees it. Those denials still
// count toward ntfy_denied_unknown below, just without a topic name.
var ntfyTopicFromURI = regexp.MustCompile(`^/([^/?]+)`)

// `| json` in the LogQL query only adds extracted labels for filtering; the
// stream's line text stays the original raw Caddy access-log JSON object,
// so the topic still has to be pulled out of it here.
type caddyAccessLine struct {
	Request struct {
		URI      string              `json:"uri"`
		Method   string              `json:"method"`
		RemoteIP string              `json:"remote_ip"`
		Headers  map[string][]string `json:"headers"`
	} `json:"request"`
}

// ntfySubscribeEndpoints are the second path segments of a subscription;
// ntfyPublishEndpoints those of a publish besides POST/PUT /<topic>.
var ntfySubscribeEndpoints = map[string]bool{"json": true, "sse": true, "raw": true, "ws": true, "auth": true}
var ntfyPublishEndpoints = map[string]bool{"publish": true, "send": true, "trigger": true}

// anonymousTopicUse returns the topic and "publish" or "subscribe" for a
// request that used a topic, or ok=false for the web app, the /v1 API,
// static files and probes. A JSON-body publish to / has its topic in the
// body; it is reported as topic "(json body)".
func anonymousTopicUse(line caddyAccessLine) (topics []string, use string, ok bool) {
	if isScannerNoise(line) {
		return nil, "", false
	}
	path, _, _ := strings.Cut(line.Request.URI, "?")
	segments := strings.Split(strings.Trim(path, "/"), "/")
	publish := line.Request.Method == "POST" || line.Request.Method == "PUT"
	// The apps subscribe to all their topics in one request
	// (/a,b,c/ws), so a subscribe counts once for each topic.
	switch {
	case segments[0] == "":
		if publish {
			return []string{"(json body)"}, "publish", true
		}
		return nil, "", false
	case segments[0] == "v1" || segments[0] == "static" || strings.Contains(segments[0], "."):
		return nil, "", false
	case len(segments) == 1 && publish:
		return []string{segments[0]}, "publish", true
	case len(segments) == 2 && ntfyPublishEndpoints[segments[1]]:
		return []string{segments[0]}, "publish", true
	case len(segments) == 2 && ntfySubscribeEndpoints[segments[1]]:
		return strings.Split(segments[0], ","), "subscribe", true
	}
	return nil, "", false
}

// clientLabel names a client by source IP and the product part of its
// User-Agent ("ntfy/1.25.2 (play; Android 17; ...)" -> "ntfy/1.25.2").
func clientLabel(line caddyAccessLine) string {
	ua := "-"
	if v := line.Request.Headers["User-Agent"]; len(v) > 0 && v[0] != "" {
		ua, _, _ = strings.Cut(v[0], " ")
	}
	return line.Request.RemoteIP + " " + ua
}

// isScannerNoise reports whether a denied request looks like an internet
// scanner rather than a forgotten publisher or subscriber. ntfy.mljr.eu is
// public, so /api, /_session, /cgi-bin and friends get probed all day (30 days
// of Loki: ~100% of the 403s). Scanners fake a browser User-Agent or send
// none; real clients (curl, ntfy app, Go/axios/python publishers) don't.
// A topic denied in a browser tab is the owner testing the web UI.
//
// Nuclei (our own nightly scan, from the home WAN IP) also sends
// browser-like agents that do not start with Mozilla/ ("Moz111a/5.0 (1Pad;
// ... like Mac OS X)", "WMS/5.0 (Macintosh; ...)", "MSIE") and paths like
// /cgi-bin/supportInstaller or /CDGServer3/SystemConfig. ntfy's API never
// has a second path segment other than its own endpoints, so any other one
// is a probe, whatever the agent. Native ntfy apps send "ntfy/x.y (...)",
// which none of the browser tokens match.
var browserLikeUA = regexp.MustCompile(`MSIE|Macintosh|Windows NT|like Mac OS X|like Gecko`)

var ntfyEndpoints = map[string]bool{
	"json": true, "sse": true, "raw": true, "ws": true, "auth": true,
	"publish": true, "send": true, "trigger": true,
}

func isScannerNoise(line caddyAccessLine) bool {
	ua := ""
	if v := line.Request.Headers["User-Agent"]; len(v) > 0 {
		ua = v[0]
	}
	if ua == "" || strings.HasPrefix(ua, "Mozilla/") || browserLikeUA.MatchString(ua) {
		return true
	}
	path, _, _ := strings.Cut(line.Request.URI, "?")
	segments := strings.Split(strings.Trim(path, "/"), "/")
	return len(segments) > 1 && !ntfyEndpoints[segments[1]]
}

func init() {
	hr.RegisterCollector("ntfy_access", collectNtfyDenied)
}

func collectNtfyDenied(cfg hr.Config, rules hr.RulesFile) *hr.CollectorResult {
	result := hr.NewCollectorResult("ntfy_access")

	streams, err := lokiQueryRange(cfg, ntfyDenied, cfg.LookbackHours, 1000)
	if err != nil {
		panic(err)
	}

	byTopic := map[string]int{}
	var topicOrder []string
	unknown := 0
	for _, stream := range streams {
		for _, pair := range stream.Values {
			var parsed caddyAccessLine
			if json.Unmarshal([]byte(pair[1]), &parsed) == nil && isScannerNoise(parsed) {
				continue
			}
			topic := topicFromDeniedLine(pair[1])
			if topic == "" {
				unknown++
				continue
			}
			if _, ok := byTopic[topic]; !ok {
				topicOrder = append(topicOrder, topic)
			}
			byTopic[topic]++
		}
	}

	for _, topic := range topicOrder {
		count := byTopic[topic]
		result.Observations = append(result.Observations, &hr.Observation{
			ID: "ntfy_denied_topic." + topic, Collector: "ntfy_access", Subject: topic, Kind: "ntfy_denied_topic",
			Value: count, Unit: "denied_requests",
			Message:  fmt.Sprintf("ntfy topic %q was denied %d time(s) - missing from ntfy_topic_whitelist?", topic, count),
			Evidence: map[string]any{"topic": topic}, Severity: "info",
		})
	}
	if unknown > 0 {
		result.Observations = append(result.Observations, &hr.Observation{
			ID: "ntfy_denied_unknown..", Collector: "ntfy_access", Subject: ntfyHost, Kind: "ntfy_denied_unknown",
			Value: unknown, Unit: "denied_requests",
			Message: fmt.Sprintf("%d ntfy request(s) denied without a topic in the URL (JSON-body publish) - "+
				"check `docker logs ntfy` on mljr for the topic name", unknown),
			Evidence: map[string]any{}, Severity: "info",
		})
	}

	collectNtfyAnonymous(cfg, result)
	return result
}

func collectNtfyAnonymous(cfg hr.Config, result *hr.CollectorResult) {
	streams, err := lokiQueryRange(cfg, ntfyAnonymous, cfg.LookbackHours, 5000)
	if err != nil {
		panic(err)
	}
	// topic -> "publish|subscribe client" -> requests
	uses := map[string]map[string]int{}
	for _, stream := range streams {
		for _, pair := range stream.Values {
			var parsed caddyAccessLine
			if json.Unmarshal([]byte(pair[1]), &parsed) != nil {
				continue
			}
			topics, use, ok := anonymousTopicUse(parsed)
			if !ok {
				continue
			}
			for _, topic := range topics {
				if uses[topic] == nil {
					uses[topic] = map[string]int{}
				}
				uses[topic][use+" "+clientLabel(parsed)]++
			}
		}
	}
	topics := make([]string, 0, len(uses))
	for t := range uses {
		topics = append(topics, t)
	}
	sort.Strings(topics)
	for _, topic := range topics {
		clients := make([]string, 0, len(uses[topic]))
		total := 0
		for c, n := range uses[topic] {
			clients = append(clients, fmt.Sprintf("%s (%d)", c, n))
			total += n
		}
		sort.Strings(clients)
		result.Observations = append(result.Observations, &hr.Observation{
			ID: "ntfy_anonymous." + topic + ".", Collector: "ntfy_access", Subject: topic, Kind: "ntfy_anonymous",
			Value: total, Unit: "requests",
			Message: fmt.Sprintf("ntfy topic %q used without a token %d time(s): %s", topic, total,
				strings.Join(clients, ", ")),
			Evidence: map[string]any{"topic": topic, "clients": clients}, Severity: "info",
		})
	}
}

func topicFromDeniedLine(line string) string {
	var parsed caddyAccessLine
	if err := json.Unmarshal([]byte(line), &parsed); err != nil {
		return ""
	}
	m := ntfyTopicFromURI.FindStringSubmatch(parsed.Request.URI)
	if m == nil {
		return ""
	}
	return m[1]
}
