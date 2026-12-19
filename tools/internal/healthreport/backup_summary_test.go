package healthreport

import (
	"strings"
	"testing"
)

func TestBackupSummaryAllGood(t *testing.T) {
	facts := &Facts{Observations: []*Observation{
		{Kind: "backup_age", Subject: "nuc", Value: 2.4, Severity: "info", Message: "nuc last backup ran 2.4 hours ago"},
		{Kind: "backup_age", Subject: "mljr", Value: 3.2, Severity: "info"},
		{Kind: "backup_failures", Subject: "nuc", Value: 0, Severity: "info"},
		{Kind: "backup_verification", Subject: "nuc", Value: "ok", Severity: "info"},
		{Kind: "backup_restore_verification", Subject: "nuc", Value: "ok", Severity: "info"},
		{Kind: "disk_usage", Subject: "nuc", Value: 99.0, Severity: "crit", Message: "unrelated"},
	}}
	got := BackupSummaryText(facts)
	want := "Backups OK - last runs: mljr 3 h ago, nuc 2 h ago; integrity check ok (nuc); restore check ok (nuc)"
	if got != want {
		t.Fatalf("got %q, want %q", got, want)
	}
}

func TestBackupSummaryListsProblems(t *testing.T) {
	facts := &Facts{Observations: []*Observation{
		{Kind: "backup_age", Subject: "nuc", Value: 40.0, Severity: "crit", Message: "nuc last backup ran 40.0 hours ago"},
		{Kind: "backup_service_failed", Subject: "mljr", Value: "mailcow", Severity: "warn", Message: "mljr: backup of mailcow failed"},
		{Kind: "backup_age", Subject: "mljr", Value: 3.0, Severity: "info"},
	}}
	s := BackupSummary(facts)
	if s.Status != "crit" || len(s.Problems) != 2 {
		t.Fatalf("got %+v", s)
	}
	if !strings.HasPrefix(BackupSummaryText(facts), "Backups CRIT - 2 problem(s): mljr: backup of mailcow failed; nuc last backup ran 40.0 hours ago") {
		t.Fatalf("got %q", BackupSummaryText(facts))
	}
}

func TestBackupSummaryWithoutFacts(t *testing.T) {
	if s := BackupSummary(&Facts{}); s.Status != "unknown" {
		t.Fatalf("got %+v", s)
	}
}
