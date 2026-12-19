package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func writeFile(t *testing.T, path, content string) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(content), 0o644); err != nil {
		t.Fatal(err)
	}
}

func boolPtr(b bool) *bool { return &b }

func TestBackupCoverage(t *testing.T) {
	root := t.TempDir()
	writeFile(t, filepath.Join(root, "openvox/data/nodes/nuc.yaml"), "roles::backup::services:\n  - db-app\n  - gone\n")
	writeFile(t, filepath.Join(root, "services/db-app/docker-compose.yml"), "services:\n  a:\n    volumes:\n      - data:/var/lib/x\n")
	writeFile(t, filepath.Join(root, "services/new-app/docker-compose.yml"), "services:\n  a:\n    volumes:\n      - pgdata:/var/lib/postgresql/data\n      - /etc/localtime:/etc/localtime:ro\n")
	writeFile(t, filepath.Join(root, "services/stateless/docker-compose.yml"), "services:\n  a:\n    volumes:\n      - ./config.yml:/c.yml:ro\n      - /var/run/docker.sock:/var/run/docker.sock\n")
	writeFile(t, filepath.Join(root, "services/cache/docker-compose.yml"), "services:\n  a:\n    volumes:\n      - type: volume\n        source: cache\n        target: /cache\n")
	writeFile(t, filepath.Join(root, "services/nas-app/docker-compose.yml"), "services:\n  a:\n    volumes:\n      - /mnt/user/appdata/x:/x\n      - /mnt/user/Fotos:/fotos\n      - /mnt/user/Media/Movies:/m\n")
	writeFile(t, filepath.Join(root, "services/both/docker-compose.yml"), "services:\n  a:\n    volumes:\n      - d:/d\n")
	writeFile(t, filepath.Join(root, "openvox/data/nodes/mljr.yaml"), "roles::backup::services:\n  - both\n")

	services := []serviceEntry{
		{Name: "db-app", Host: "nuc"},
		{Name: "new-app", Host: "nuc"},
		{Name: "stateless", Host: "nuc"},
		{Name: "cache", Host: "nuc", BackupExempt: "cache only"},
		{Name: "nas-app", Host: "nas"},
		{Name: "both", Host: "mljr", BackupExempt: "stale"},
		{Name: "off", Host: "nuc", Enabled: boolPtr(false)},
	}
	errs, warns := backupCoverage(root, services, []string{"/mnt/user/Media/Movies"}, []string{"/mnt/user", "/mnt/user/Fotos"})

	joined := strings.Join(errs, "\n")
	if len(errs) != 2 {
		t.Fatalf("want 2 errors, got %d:\n%s", len(errs), joined)
	}
	if !strings.Contains(joined, "'new-app': keeps state (pgdata)") {
		t.Errorf("new-app with an unlisted volume must fail:\n%s", joined)
	}
	if !strings.Contains(joined, "'both': has backup_exempt but is in roles::backup::services") {
		t.Errorf("exempt and backed up at once must fail:\n%s", joined)
	}
	if len(warns) != 1 || !strings.Contains(warns[0], "gone (nuc.yaml)") {
		t.Errorf("want a warning for the unknown backup entry, got %v", warns)
	}
}
