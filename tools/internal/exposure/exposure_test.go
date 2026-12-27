package exposure

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// repo builds a fake repository: files maps a path to its content.
func repo(t *testing.T, files map[string]string) string {
	t.Helper()
	root := t.TempDir()
	base := map[string]string{
		"ziti/tofu/lan-breakglass.tf": `resource "ziti_service" "lan_breakglass" {
  role_attributes = ["lan-breakglass"]
}
resource "ziti_service_policy" "lan_breakglass_dial" {
  type          = "Dial"
  identityroles = ["#lan-breakglass"]
  serviceroles  = ["@${ziti_service.lan_breakglass.id}"]
}
`,
		"ziti/tofu/policies.tf": `resource "ziti_service_edge_router_policy" "all" {
  serviceroles    = ["#all"]
  edgerouterroles = ["#all"]
}
`,
		AllowlistPath: "{}\n",
	}
	for k, v := range files {
		base[k] = v
	}
	for path, content := range base {
		full := filepath.Join(root, path)
		if err := os.MkdirAll(filepath.Dir(full), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(full, []byte(content), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	return root
}

func lint(t *testing.T, root string) []string {
	t.Helper()
	problems, _, err := Lint(root)
	if err != nil {
		t.Fatal(err)
	}
	var out []string
	for _, p := range problems {
		out = append(out, p.String())
	}
	return out
}

func wantOne(t *testing.T, got []string, substr string) {
	t.Helper()
	if len(got) != 1 || !strings.Contains(got[0], substr) {
		t.Fatalf("want one problem containing %q, got %q", substr, got)
	}
}

func TestClean(t *testing.T) {
	root := repo(t, map[string]string{
		"services/web/docker-compose.yml": `services:
  web:
    ports:
      - "${BIND_ADDR:-127.0.0.1}:8080:80"
      - "127.0.0.1:9090:9090/tcp"
      - target: 80
        published: 8081
        host_ip: 127.0.0.1
    expose: ["80"]
    command: ["serve", "--listen", "tcp://0.0.0.0:2375"]
    environment:
      ADDR: "0.0.0.0:8121"
`,
	})
	if got := lint(t, root); len(got) != 0 {
		t.Fatalf("want clean, got %q", got)
	}
}

func TestPortsWithoutSafeHost(t *testing.T) {
	for name, port := range map[string]string{
		"no host":        `"8080:80"`,
		"bare port":      `"80"`,
		"other variable": `"${LAN_IP}:8080:80"`,
		"long, no ip":    "\n        target: 80\n        published: 8080",
	} {
		t.Run(name, func(t *testing.T) {
			root := repo(t, map[string]string{
				"services/web/docker-compose.yml": "services:\n  web:\n    ports:\n      - " + strings.TrimPrefix(port, "\n") + "\n",
			})
			if strings.HasPrefix(port, "\n") {
				root = repo(t, map[string]string{
					"services/web/docker-compose.yml": "services:\n  web:\n    ports:\n      -" + port + "\n",
				})
			}
			wantOne(t, lint(t, root), "web: published port")
		})
	}
}

func TestEscapeHatchesNeedAnEntry(t *testing.T) {
	compose := `services:
  agent:
    network_mode: host
    pid: host
    privileged: true
    volumes:
      - /var/run/docker.sock:/var/run/docker.sock:ro
    ports:
      - "0.0.0.0:22000:22000"
networks:
  shared:
    external: true
    name: other_net
`
	root := repo(t, map[string]string{"services/mon/docker-compose.yml": compose})
	got := lint(t, root)
	for _, f := range []string{HostNetwork, HostPID, Privileged, DockerSocket, NonLoopbackPort, ExternalNetwork} {
		found := false
		for _, g := range got {
			found = found || strings.Contains(g, " "+f+" ")
		}
		if !found {
			t.Errorf("%s not reported: %q", f, got)
		}
	}
	if len(got) != 6 {
		t.Fatalf("want 6 problems, got %q", got)
	}

	allow := `host_network: [{service: mon/agent, reason: r}]
host_pid: [{service: mon/agent, reason: r}]
privileged: [{service: mon/agent, reason: r}]
docker_socket: [{service: mon/agent, reason: r}]
non_loopback_port: [{service: mon/agent, reason: r}]
external_network: [{network: other_net, reason: r}]
`
	root = repo(t, map[string]string{"services/mon/docker-compose.yml": compose, AllowlistPath: allow})
	if got := lint(t, root); len(got) != 0 {
		t.Fatalf("allowlisted, want clean, got %q", got)
	}
}

func TestAllowlistHygiene(t *testing.T) {
	root := repo(t, map[string]string{AllowlistPath: "host_network: [{service: gone/svc, reason: r}]\n"})
	wantOne(t, lint(t, root), "nothing uses this entry")

	root = repo(t, map[string]string{
		"services/mon/docker-compose.yml": "services:\n  agent:\n    network_mode: host\n",
		AllowlistPath:                     "host_network: [{service: mon/agent}]\n",
	})
	wantOne(t, lint(t, root), "no reason")

	root = repo(t, map[string]string{AllowlistPath: "root_access: []\n"})
	wantOne(t, lint(t, root), `unknown feature "root_access"`)
}

func TestZitiPolicies(t *testing.T) {
	cases := map[string]struct{ file, content, want string }{
		"identityroles #all": {"ziti/tofu/x.tf", `resource "ziti_service_policy" "x" {
  identityroles = ["#all"]
  serviceroles  = ["#admin-services"]
}
`, "identityroles contains #all"},
		"dial every service": {"ziti/tofu/x.tf", `resource "ziti_service_policy" "x" {
  type          = "Dial"
  identityroles = ["#admin"]
  serviceroles  = ["#all"]
}
`, "serviceroles contains #all"},
		"break-glass attribute elsewhere": {"ziti/tofu/x.tf", `resource "ziti_identity" "x" {
  role_attributes = ["admin", "lan-breakglass"]
}
`, "lan-breakglass attribute belongs only"},
		"break-glass as admin service": {"ziti/tofu/lan-breakglass.tf", `resource "ziti_service" "lan_breakglass" {
  role_attributes = ["lan-breakglass", "admin-services"]
}
resource "ziti_service_policy" "lan_breakglass_dial" {
  type          = "Dial"
  identityroles = ["#lan-breakglass"]
}
`, "must not be an #admin-service"},
		"break-glass dialed by admins": {"ziti/tofu/lan-breakglass.tf", `resource "ziti_service_policy" "lan_breakglass_dial" {
  type          = "Dial"
  identityroles = sort(["#lan-breakglass", "#admin"])
}
`, "dialed only by"},
		"break-glass policy elsewhere": {"ziti/tofu/x.tf", `resource "ziti_service_policy" "x" {
  type          = "Dial"
  identityroles = ["#admin"]
  serviceroles  = ["@${ziti_service.lan_breakglass.id}"]
}
`, "outside lan-breakglass.tf"},
	}
	for name, c := range cases {
		t.Run(name, func(t *testing.T) {
			wantOne(t, lint(t, repo(t, map[string]string{c.file: c.content})), c.want)
		})
	}
	// A commented-out #all does not count.
	root := repo(t, map[string]string{"ziti/tofu/x.tf": `resource "ziti_service_policy" "x" {
  # identityroles = ["#all"]
  identityroles = ["#admin"]
}
`})
	if got := lint(t, root); len(got) != 0 {
		t.Fatalf("comment counted: %q", got)
	}
}
