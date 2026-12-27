// exposure-lint checks the repository's exposure rules (package exposure):
// compose files under services/ against services/exposure-allowlist.yml,
// and the Ziti policy under ziti/tofu/. Run from tools/:
//
//	go run ./cmd/exposure-lint [repo root]
//
// Exit 1 with one line per problem, 0 when clean.
package main

import (
	"fmt"
	"os"
	"path/filepath"

	"github.com/MrCodeEU/homelab-automation/tools/internal/exposure"
)

func main() {
	root := ".."
	if len(os.Args) > 1 {
		root = os.Args[1]
	}
	root, _ = filepath.Abs(root)
	problems, findings, err := exposure.Lint(root)
	if err != nil {
		fmt.Fprintln(os.Stderr, "exposure-lint:", err)
		os.Exit(2)
	}
	for _, p := range problems {
		fmt.Fprintln(os.Stderr, "FAIL  "+p.String())
	}
	if len(problems) > 0 {
		os.Exit(1)
	}
	fmt.Printf("OK  exposure rules: every published port names its host address, %d reviewed exposures in %s, Ziti policies scoped\n", findings, exposure.AllowlistPath)
}
