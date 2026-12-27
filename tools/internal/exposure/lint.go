package exposure

import (
	"path/filepath"
	"sort"
)

// Lint runs every check under root and returns the problems and the number
// of allowlisted findings.
func Lint(root string) ([]Problem, int, error) {
	files, err := ComposeFiles(root)
	if err != nil {
		return nil, 0, err
	}
	var findings []Finding
	var problems []Problem
	for _, f := range files {
		fs, ps := LintCompose(root, f)
		findings = append(findings, fs...)
		problems = append(problems, ps...)
	}
	al, ps := LoadAllowlist(filepath.Join(root, AllowlistPath))
	problems = append(problems, ps...)
	if al != nil {
		problems = append(problems, al.Check(findings)...)
	}
	problems = append(problems, LintZiti(root)...)
	sort.SliceStable(problems, func(i, j int) bool { return problems[i].File < problems[j].File })
	return problems, len(findings), nil
}
