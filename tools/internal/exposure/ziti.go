package exposure

import (
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
)

// Ziti policy rules on ziti/tofu/*.tf (default deny by role attribute,
// docs/ZERO_TRUST_PLAN.md). Narrow text checks on the top-level blocks, no
// HCL parser:
//
//   - no identityroles contains #all: every policy names its identities;
//   - #all in serviceroles only in a service edge router policy (which
//     routers carry a service, not who may dial it);
//   - the break-glass LAN service (lan-breakglass.tf) is dialed only by
//     #lan-breakglass, is not an #admin-service, and no identity outside
//     that file has the lan-breakglass attribute.

type tfBlock struct {
	file, kind, name, body string
	line                   int
}

var blockStart = regexp.MustCompile(`^resource "([a-z0-9_]+)" "([a-z0-9_]+)" \{`)

func tfBlocks(path, rel string) ([]tfBlock, error) {
	content, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	var blocks []tfBlock
	var cur *tfBlock
	var body []string
	for i, line := range strings.Split(string(content), "\n") {
		if cur == nil {
			if m := blockStart.FindStringSubmatch(line); m != nil {
				cur = &tfBlock{file: rel, kind: m[1], name: m[2], line: i + 1}
				body = nil
			}
			continue
		}
		if line == "}" {
			cur.body = strings.Join(body, "\n")
			blocks = append(blocks, *cur)
			cur = nil
			continue
		}
		// Comments do not count.
		if j := strings.Index(line, "#"); j >= 0 && strings.TrimSpace(line[:j]) == "" {
			continue
		}
		body = append(body, line)
	}
	return blocks, nil
}

// attr returns the value text of `name = ...` on one line, or "".
func attr(body, name string) string {
	re := regexp.MustCompile(`(?m)^\s*` + regexp.QuoteMeta(name) + `\s*=\s*(.*)$`)
	if m := re.FindStringSubmatch(body); m != nil {
		return m[1]
	}
	return ""
}

func hasRole(value, role string) bool {
	return regexp.MustCompile(`"` + regexp.QuoteMeta(role) + `"`).MatchString(value)
}

// LintZiti checks every *.tf file under root/ziti/tofu.
func LintZiti(root string) []Problem {
	dir := filepath.Join(root, "ziti", "tofu")
	files, err := filepath.Glob(filepath.Join(dir, "*.tf"))
	if err != nil || len(files) == 0 {
		return []Problem{{"ziti/tofu", "no *.tf files found"}}
	}
	sort.Strings(files)
	var problems []Problem
	var all []tfBlock
	for _, f := range files {
		rel, _ := filepath.Rel(root, f)
		blocks, err := tfBlocks(f, rel)
		if err != nil {
			problems = append(problems, Problem{rel, err.Error()})
			continue
		}
		all = append(all, blocks...)
	}
	at := func(b tfBlock) string { return fmt.Sprintf("%s:%d", b.file, b.line) }
	breakglassDial := 0
	for _, b := range all {
		id := b.kind + "." + b.name
		ids, svcs := attr(b.body, "identityroles"), attr(b.body, "serviceroles")
		if hasRole(ids, "#all") {
			problems = append(problems, Problem{at(b), id + ": identityroles contains #all; name the identities by role attribute"})
		}
		if hasRole(svcs, "#all") && b.kind != "ziti_service_edge_router_policy" {
			problems = append(problems, Problem{at(b), id + ": serviceroles contains #all; only a service edge router policy may"})
		}
		inBreakglass := filepath.Base(b.file) == "lan-breakglass.tf"
		if b.kind == "ziti_identity" && !inBreakglass && hasRole(attr(b.body, "role_attributes"), "lan-breakglass") {
			problems = append(problems, Problem{at(b), id + ": the lan-breakglass attribute belongs only to the identities in lan-breakglass.tf"})
		}
		if !inBreakglass {
			if strings.Contains(svcs, "ziti_service.lan_breakglass") {
				problems = append(problems, Problem{at(b), id + ": a policy for the break-glass LAN service outside lan-breakglass.tf"})
			}
			continue
		}
		switch {
		case b.kind == "ziti_service" && hasRole(attr(b.body, "role_attributes"), "admin-services"):
			problems = append(problems, Problem{at(b), id + ": the break-glass LAN service must not be an #admin-service"})
		case b.kind == "ziti_service_policy" && strings.Contains(b.body, `"Dial"`):
			breakglassDial++
			if strings.TrimSpace(ids) != `["#lan-breakglass"]` {
				problems = append(problems, Problem{at(b), id + `: the break-glass LAN service is dialed only by ["#lan-breakglass"], got ` + ids})
			}
		}
	}
	if breakglassDial == 0 && len(all) > 0 {
		problems = append(problems, Problem{"ziti/tofu/lan-breakglass.tf", "no Dial policy found for the break-glass LAN service; update this check if it moved"})
	}
	return problems
}
