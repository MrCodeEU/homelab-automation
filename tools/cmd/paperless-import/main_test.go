package main

import (
	"os"
	"path/filepath"
	"testing"
	"time"

	"golang.org/x/text/unicode/norm"
)

func TestClassifyAndDest(t *testing.T) {
	cases := []struct {
		rel  string
		cls  class
		dest string
	}{
		{"Sync/Persönliches/Wichtige Dokumente/Zeugnise/a.pdf", persoenlich, "Persönlich/Inbox/Wichtige Dokumente/Zeugnise/a.pdf"},
		{"Sync/Persönliches/Bewerben/2024/Ventopay/x/y/a.pdf", persoenlich, "Persönlich/Inbox/Bewerben/2024/a.pdf"},
		{"Fotos/Wichtiges Scans Adressen/Scans Wichtig/s.pdf", persoenlich, "Persönlich/Inbox/Scans Wichtig/s.pdf"},
		{"Sync/JKU Semester 7/Micro Controller/deep/er/f.pptx", wissen, "Wissen/JKU Semester 7/Micro Controller/f.pptx"},
		{"Sync/HTL/f.pdf", wissen, "Wissen/HTL/f.pdf"},
		{"Fotos/Fotos/2020/Trip/t.pdf", unsortiert, "Unsortiert/Inbox/Fotos/2020/t.pdf"},
		{"Sync/MrCode USB Stick/x.pdf", unsortiert, "Unsortiert/Inbox/MrCode USB Stick/x.pdf"},
		{"Sync/Games/manual.pdf", skip, ""},
		{"Fotos/Passwords-Backup.docx", skip, ""},
		{"Fotos/Fotos/Martina 2013 2019 und WAZ/2018/a.pdf", skip, ""},
		{"Sync/HTL/Projekt/texture.TIF", skip, ""},
		{"Sync/Projects/goDrive/var/data/admin/Documents/Finance/2024/invoice-github-feb.pdf", skip, ""},
		{"Sync/Projects/goDrive/docs/design.pdf", unsortiert, "Unsortiert/Inbox/Projects/goDrive/design.pdf"},
		{"opencloud/uploader-test/data/storage/users/users/admin/Android/run1/files/d.pdf", skip, ""},
		{"Sync/JKU Semester 7/CV/figure.tiff", skip, ""},
		{"Fotos/Fotos/2024 2026/2024 05/scan.tif", unsortiert, "Unsortiert/Inbox/Fotos/2024 2026/scan.tif"},
		{"Fotos/Wichtiges Scans Adressen/Scans Wichtig/s.tif", persoenlich, "Persönlich/Inbox/Scans Wichtig/s.tif"},
	}
	for _, c := range cases {
		cls, root := classify(c.rel)
		if cls != c.cls {
			t.Errorf("%s: class %s, want %s", c.rel, cls, c.cls)
			continue
		}
		if cls == skip {
			continue
		}
		if got := destFor(c.rel, cls, root); got != c.dest {
			t.Errorf("%s: dest %q, want %q", c.rel, got, c.dest)
		}
	}
}

func TestClassifyNFD(t *testing.T) {
	rel := norm.NFD.String("Sync/Persönliches/a.pdf")
	if cls, _ := classify(rel); cls != persoenlich {
		t.Fatalf("NFD path classified as %s", cls)
	}
}

func TestPlanDedupePrefersHigherPriority(t *testing.T) {
	root := t.TempDir()
	write := func(rel, content string) {
		p := filepath.Join(root, rel)
		os.MkdirAll(filepath.Dir(p), 0o755)
		os.WriteFile(p, []byte(content), 0o644)
	}
	write("Sync/HTL/copy.pdf", "same-content")
	write("Sync/Persönliches/Dokumente/orig.pdf", "same-content")
	write("Sync/HTL/other.pdf", "other-content!")
	write("Sync/Persönliches/.stversions/old.pdf", "ignored")
	write("cloud/data/admin/files_trashbin/files/x.d1/trashed.pdf", "ignored")
	write("Sync/Games/m.pdf", "game")
	write("Sync/HTL/~$tmp.docx", "lock")
	files, err := walk(root, true)
	if err != nil {
		t.Fatal(err)
	}
	res := buildPlan(root, files)
	if res.dupes != 1 {
		t.Fatalf("dupes = %d, want 1", res.dupes)
	}
	var kept []string
	for _, r := range res.rows {
		kept = append(kept, r.rel)
	}
	want := map[string]bool{"Sync/Persönliches/Dokumente/orig.pdf": true, "Sync/HTL/other.pdf": true}
	if len(kept) != 2 || !want[kept[0]] || !want[kept[1]] {
		t.Fatalf("kept %v", kept)
	}
	if res.stats[skip][0] != 1 {
		t.Fatalf("skip count %d, want 1", res.stats[skip][0])
	}
}

func TestCopyFileCreatesOwnedDirsAndKeepsMtime(t *testing.T) {
	dir := t.TempDir()
	src := filepath.Join(dir, "src.pdf")
	os.WriteFile(src, []byte("data"), 0o644)
	old := time.Date(2019, 3, 4, 5, 6, 7, 0, time.UTC)
	os.Chtimes(src, old, old)
	consume := filepath.Join(dir, "consume")
	os.Mkdir(consume, 0o755)
	dst := filepath.Join(consume, "Wissen", "HTL", "src.pdf")
	if err := copyFile(src, dst, consume, os.Getuid(), os.Getgid()); err != nil {
		t.Fatal(err)
	}
	info, err := os.Stat(dst)
	if err != nil || !info.ModTime().Equal(old) {
		t.Fatalf("copy missing or mtime lost: %v %v", err, info)
	}
	if err := copyFile(src, dst, consume, os.Getuid(), os.Getgid()); err == nil {
		t.Fatal("copy over an existing file must fail (O_EXCL)")
	}
}

func TestQuarantineOwnsItsDirectories(t *testing.T) {
	root := t.TempDir()
	consume := filepath.Join(root, "consume")
	failed := filepath.Join(root, "state", "failed")
	os.MkdirAll(filepath.Join(consume, "Wissen", "HTL"), 0o755)
	os.MkdirAll(filepath.Dir(failed), 0o755)
	os.WriteFile(filepath.Join(consume, "Wissen", "HTL", "bad.pdf"), []byte("x"), 0o644)
	uid, gid := os.Getuid(), os.Getgid()
	if n := quarantine(consume, failed, uid, gid); n != 1 {
		t.Fatalf("quarantined %d files, want 1", n)
	}
	if _, err := os.Stat(filepath.Join(failed, "Wissen", "HTL", "bad.pdf")); err != nil {
		t.Fatalf("file not in quarantine: %v", err)
	}
	if _, err := os.Stat(filepath.Join(consume, "Wissen", "HTL", "bad.pdf")); !os.IsNotExist(err) {
		t.Fatalf("file still in consume: %v", err)
	}
}
