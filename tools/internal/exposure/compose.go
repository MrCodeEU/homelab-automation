// Package exposure lints what the repository exposes (docs/ZERO_TRUST_PLAN.md
// Phase 7, "CI compliance gate lints exposure rules"): Docker compose files
// under services/ and the Ziti policy under ziti/tofu/.
//
// Compose: every published port names a safe host address, and every escape
// hatch (host network or PID namespace, privileged, the Docker socket, a LAN
// publish on any address but loopback, a network shared between stacks) is listed with a
// reason in services/exposure-allowlist.yml. A new one fails CI until it is
// reviewed there; an allowlist entry nothing uses any more fails too.
package exposure

import (
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"

	"gopkg.in/yaml.v3"
)

// Feature kinds an allowlist entry can name.
const (
	HostNetwork     = "host_network"
	HostPID         = "host_pid"
	Privileged      = "privileged"
	DockerSocket    = "docker_socket"
	NonLoopbackPort = "non_loopback_port"
	ExternalNetwork = "external_network"
)

// Finding is one exposure in a compose file: Stack/Service (or the network
// name for ExternalNetwork) and the feature.
type Finding struct {
	File, Stack, Service, Feature, Detail string
}

func (f Finding) Key() string { return f.Stack + "/" + f.Service + " " + f.Feature }

// Problem is a lint failure.
type Problem struct{ File, Msg string }

func (p Problem) String() string { return p.File + ": " + p.Msg }

type composeFile struct {
	Services map[string]composeService `yaml:"services"`
	Networks map[string]*struct {
		External any    `yaml:"external"`
		Name     string `yaml:"name"`
	} `yaml:"networks"`
}

type composeService struct {
	NetworkMode string      `yaml:"network_mode"`
	PID         string      `yaml:"pid"`
	Privileged  any         `yaml:"privileged"`
	Ports       []yaml.Node `yaml:"ports"`
	Volumes     []yaml.Node `yaml:"volumes"`
}

// Host addresses a published port may name. Docker binds a port without
// one, or with an empty variable, on 0.0.0.0 and [::], and its iptables
// rules bypass the host firewall. Loopback passes; a literal address
// (0.0.0.0, a LAN or public IP, the docker0 gateway) needs an allowlist
// entry; anything else, such as another variable, fails.
var (
	loopbackHost = regexp.MustCompile(`^(\$\{BIND_ADDR:-127\.0\.0\.1\}|127\.0\.0\.1|\[::1\])$`)
	literalHost  = regexp.MustCompile(`^([0-9]{1,3}(\.[0-9]{1,3}){3}|\[[0-9a-fA-F:]+\])$`)
)

// ComposeFiles lists the compose files under root/services.
func ComposeFiles(root string) ([]string, error) {
	var files []string
	err := filepath.WalkDir(filepath.Join(root, "services"), func(path string, d os.DirEntry, err error) error {
		if err != nil {
			return err
		}
		name := d.Name()
		if !d.IsDir() && strings.HasPrefix(name, "docker-compose") && (strings.HasSuffix(name, ".yml") || strings.HasSuffix(name, ".yaml")) {
			files = append(files, path)
		}
		return nil
	})
	sort.Strings(files)
	return files, err
}

// stackName is the directory below services/: services/forgejo/docker-compose.yml
// is forgejo, services/homepage/dev/docker-compose.yml is homepage/dev.
func stackName(root, file string) string {
	rel, err := filepath.Rel(filepath.Join(root, "services"), filepath.Dir(file))
	if err != nil {
		return filepath.Dir(file)
	}
	return filepath.ToSlash(rel)
}

// LintCompose parses one compose file and returns its findings, and the
// problems no allowlist entry can excuse (unparsable file, a published port
// with no or an unsafe host address).
func LintCompose(root, file string) ([]Finding, []Problem) {
	rel, _ := filepath.Rel(root, file)
	content, err := os.ReadFile(file)
	if err != nil {
		return nil, []Problem{{rel, err.Error()}}
	}
	var cf composeFile
	if err := yaml.Unmarshal(content, &cf); err != nil {
		return nil, []Problem{{rel, "not valid YAML: " + err.Error()}}
	}
	stack := stackName(root, file)
	var findings []Finding
	var problems []Problem
	add := func(svc, feature, detail string) {
		findings = append(findings, Finding{rel, stack, svc, feature, detail})
	}
	names := make([]string, 0, len(cf.Services))
	for name := range cf.Services {
		names = append(names, name)
	}
	sort.Strings(names)
	for _, name := range names {
		svc := cf.Services[name]
		if svc.NetworkMode == "host" {
			add(name, HostNetwork, "network_mode: host")
		}
		if svc.PID == "host" {
			add(name, HostPID, "pid: host")
		}
		if b, ok := svc.Privileged.(bool); ok && b {
			add(name, Privileged, "privileged: true")
		}
		for _, v := range svc.Volumes {
			if src := volumeSource(&v); strings.Contains(src, "docker.sock") {
				add(name, DockerSocket, src)
			}
		}
		for _, p := range svc.Ports {
			host, text, ok := portHost(&p)
			switch {
			case !ok:
				problems = append(problems, Problem{rel, fmt.Sprintf("%s: published port %q names no host address (Docker binds 0.0.0.0). Use \"${BIND_ADDR:-127.0.0.1}:...\", or an explicit address plus a non_loopback_port entry in services/exposure-allowlist.yml", name, text)})
			case loopbackHost.MatchString(host):
			case literalHost.MatchString(host):
				add(name, NonLoopbackPort, text)
			default:
				problems = append(problems, Problem{rel, fmt.Sprintf("%s: published port %q: host address %q is neither loopback (${BIND_ADDR:-127.0.0.1}, 127.0.0.1) nor a literal address; an unset variable binds 0.0.0.0", name, text, host)})
			}
		}
	}
	nets := make([]string, 0, len(cf.Networks))
	for key := range cf.Networks {
		nets = append(nets, key)
	}
	sort.Strings(nets)
	for _, key := range nets {
		n := cf.Networks[key]
		if n == nil || !truthy(n.External) {
			continue
		}
		name := key
		if n.Name != "" {
			name = n.Name
		}
		add(name, ExternalNetwork, "external network "+name)
	}
	return findings, problems
}

func truthy(v any) bool {
	switch t := v.(type) {
	case bool:
		return t
	case map[string]any:
		return true // external: {name: ...}, the old syntax
	}
	return false
}

func volumeSource(n *yaml.Node) string {
	switch n.Kind {
	case yaml.ScalarNode:
		return strings.SplitN(n.Value, ":", 2)[0]
	case yaml.MappingNode:
		var v struct {
			Source string `yaml:"source"`
		}
		_ = n.Decode(&v)
		return v.Source
	}
	return ""
}

// portHost returns the host address of a published port, its text for
// messages, and false when it has none. "8080:80" and "80" have none;
// "${BIND_ADDR:-127.0.0.1}:8080:80" has ${BIND_ADDR:-127.0.0.1};
// "[::1]:8080:80" has [::1]. Long syntax uses host_ip.
func portHost(n *yaml.Node) (host, text string, ok bool) {
	if n.Kind == yaml.MappingNode {
		var v struct {
			HostIP    string `yaml:"host_ip"`
			Published any    `yaml:"published"`
			Target    any    `yaml:"target"`
		}
		_ = n.Decode(&v)
		text = fmt.Sprintf("host_ip=%s published=%v target=%v", v.HostIP, v.Published, v.Target)
		if v.Published == nil {
			return "", text, true // not published on the host
		}
		return v.HostIP, text, v.HostIP != ""
	}
	text = n.Value
	s := text
	if i := strings.Index(s, "/"); i >= 0 && !strings.Contains(s[i:], "}") {
		s = s[:i] // drop /tcp, /udp
	}
	// Split on the colons outside ${...} and [...].
	var parts []string
	depth, start := 0, 0
	for i, r := range s {
		switch r {
		case '{', '[':
			depth++
		case '}', ']':
			depth--
		case ':':
			if depth == 0 {
				parts = append(parts, s[start:i])
				start = i + 1
			}
		}
	}
	parts = append(parts, s[start:])
	if len(parts) < 3 {
		// "8080:80", or "80" (a random host port): both on 0.0.0.0.
		return "", text, false
	}
	return parts[0], text, true
}
