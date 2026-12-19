package healthreport

import (
	"fmt"
	"sort"
	"strings"
)

// backupKinds are the observations that together say whether last night's
// backups worked: the run itself (ssh_facts backup section), the weekly
// integrity and monthly restore verification, and ugreen's history target.
// Their severity comes from rules.yml like everything else; this only
// condenses them into one line at the top of the report, so "did the
// backups work?" does not need a scroll through the info notices.
var backupKinds = map[string]bool{
	"backup_age": true, "backup_failures": true, "backup_service_failed": true,
	"backup_incomplete": true, "backup_missing": true, "backup_in_progress": true,
	"backup_verification": true, "backup_verification_stale": true,
	"backup_restore_verification": true, "backup_restore_verification_stale": true,
	"backup_verification_failed": true, "backup_history": true, "backup_history_failed": true,
}

type BackupSummaryState struct {
	Status   string   // ok | warn | crit | unknown
	Line     string   // one-line summary
	Problems []string // messages of warn/crit backup observations
}

func BackupSummary(facts *Facts) BackupSummaryState {
	var ages []string
	var problems []string
	worst := "info"
	seen := false
	// check -> hosts with a passing result; only some hosts verify at all,
	// so the line names them instead of implying fleet-wide coverage.
	verified := map[string][]string{}
	for _, obs := range facts.Observations {
		if !backupKinds[obs.Kind] {
			continue
		}
		seen = true
		if SeverityRank(obs.Severity) > SeverityRank(worst) {
			worst = obs.Severity
		}
		if obs.Severity == "warn" || obs.Severity == "crit" {
			problems = append(problems, obs.Message)
		}
		switch obs.Kind {
		case "backup_age":
			if v, ok := numeric(obs.Value); ok {
				ages = append(ages, fmt.Sprintf("%s %.0f h ago", obs.Subject, v))
			}
		case "backup_verification", "backup_restore_verification":
			if fmt.Sprint(obs.Value) == "ok" {
				k := strings.TrimPrefix(obs.Kind, "backup_")
				verified[k] = append(verified[k], obs.Subject)
			}
		}
	}
	if !seen {
		return BackupSummaryState{Status: "unknown", Line: "no backup facts collected (ssh_facts did not run?)"}
	}
	sort.Strings(ages)
	sort.Strings(problems)

	status := "ok"
	if worst == "warn" || worst == "crit" {
		status = worst
	}
	var parts []string
	if len(ages) > 0 {
		parts = append(parts, "last runs: "+strings.Join(ages, ", "))
	}
	for _, c := range []struct{ key, label string }{{"verification", "integrity"}, {"restore_verification", "restore"}} {
		if hosts := verified[c.key]; len(hosts) > 0 {
			sort.Strings(hosts)
			parts = append(parts, fmt.Sprintf("%s check ok (%s)", c.label, strings.Join(hosts, ", ")))
		}
	}
	line := strings.Join(parts, "; ")
	if status != "ok" {
		line = fmt.Sprintf("%d problem(s): %s", len(problems), strings.Join(problems, "; "))
	}
	return BackupSummaryState{Status: status, Line: line, Problems: problems}
}

// BackupSummaryText is the Markdown/ntfy form.
func BackupSummaryText(facts *Facts) string {
	s := BackupSummary(facts)
	label := map[string]string{"ok": "OK", "warn": "WARN", "crit": "CRIT", "unknown": "UNKNOWN"}[s.Status]
	return fmt.Sprintf("Backups %s - %s", label, s.Line)
}
