package main

// Backup coverage: a service that keeps state must either be backed up or
// say why not. "Keeps state" means its production compose file mounts a
// named volume or a writable bind mount. Covered means one of:
//
//   - the service is in a host's roles::backup::services list
//     (openvox/data/nodes/*.yaml), or
//   - it runs on nas and every bind mount sits under a path the Unraid
//     pipeline backs up (unraid_backup_paths, or nasIndirectRoots), or is
//     itself an unraid_backup_watch_dirs entry, whose children the
//     healthreport backup_drift check holds to the same rule.
//
// Everything else needs `backup_exempt: "<reason>"` in its catalog entry.
// Without this, a new service with a database deploys fine and is simply
// never backed up; nothing else notices.

import (
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"

	"gopkg.in/yaml.v3"
)

// nasIndirectRoots are backed up, but not as a plain unraid_backup_paths
// source (see unraid_backup_excluded in common.yaml): appdata through the
// weekly AppData Backup plugin snapshot (allowedSources in its config.json
// lists both appdata roots), cloud through Nextcloud AIO's borg repository.
var nasIndirectRoots = []string{"/mnt/user/appdata", "/mnt/fastpool/appdata", "/mnt/user/cloud"}

// System paths and sockets: mounted for access, not state of the service.
var nonStatePrefixes = []string{"/etc/", "/proc", "/sys", "/dev", "/run", "/var/run", "/var/log", "/usr/", "/lib/", "/boot", "/var/lib/docker", "/hostfs"}

type mount struct {
	source   string
	readOnly bool
}

// composeMounts returns the volume mounts of every service in a compose
// file, short ("src:dst[:ro]") and long ({type, source, read_only}) syntax.
func composeMounts(path string) ([]mount, error) {
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	var compose struct {
		Services map[string]struct {
			Volumes []any `yaml:"volumes"`
		} `yaml:"services"`
	}
	if err := yaml.Unmarshal(raw, &compose); err != nil {
		return nil, err
	}
	var out []mount
	for _, svc := range compose.Services {
		for _, v := range svc.Volumes {
			switch m := v.(type) {
			case string:
				parts := strings.Split(m, ":")
				if len(parts) < 2 {
					continue // anonymous volume: dies with the container anyway
				}
				ro := len(parts) > 2 && strings.Contains(parts[len(parts)-1], "ro")
				out = append(out, mount{parts[0], ro})
			case map[string]any:
				if t, _ := m["type"].(string); t == "tmpfs" {
					continue
				}
				src, _ := m["source"].(string)
				ro, _ := m["read_only"].(bool)
				if src != "" {
					out = append(out, mount{src, ro})
				}
			}
		}
	}
	return out, nil
}

// stateMounts keeps the writable mounts that hold data of the service.
func stateMounts(mounts []mount) []string {
	var out []string
	for _, m := range mounts {
		if m.readOnly || strings.HasSuffix(m.source, ".sock") {
			continue
		}
		skip := false
		for _, p := range nonStatePrefixes {
			if strings.HasPrefix(m.source, p) {
				skip = true
				break
			}
		}
		if !skip {
			out = append(out, m.source)
		}
	}
	return out
}

func underAny(path string, roots []string) bool {
	for _, r := range roots {
		r = strings.TrimRight(r, "/")
		if path == r || strings.HasPrefix(path, r+"/") {
			return true
		}
	}
	return false
}

// backedUpServices reads every host's roles::backup::services list.
func backedUpServices(repoRoot string) (map[string]string, error) {
	files, err := filepath.Glob(filepath.Join(repoRoot, "openvox", "data", "nodes", "*.yaml"))
	if err != nil {
		return nil, err
	}
	out := map[string]string{}
	for _, f := range files {
		raw, err := os.ReadFile(f)
		if err != nil {
			return nil, err
		}
		var node struct {
			Services []string `yaml:"roles::backup::services"`
		}
		if err := yaml.Unmarshal(raw, &node); err != nil {
			return nil, fmt.Errorf("%s: %w", f, err)
		}
		for _, s := range node.Services {
			out[s] = filepath.Base(f)
		}
	}
	return out, nil
}

// backupCoverage checks every enabled, managed catalog service.
func backupCoverage(repoRoot string, services []serviceEntry, unraidSources, watchDirs []string) (errors, warnings []string) {
	backed, err := backedUpServices(repoRoot)
	if err != nil {
		return []string{fmt.Sprintf("backup coverage: %v", err)}, nil
	}
	nasRoots := append(append([]string{}, unraidSources...), nasIndirectRoots...)
	known := map[string]bool{}

	for _, svc := range services {
		known[svc.Name] = true
		if !svc.isEnabled() || !svc.isManaged() || svc.SkipDeploy {
			continue
		}
		_, inBackup := backed[svc.Name]
		if inBackup && svc.BackupExempt != "" {
			errors = append(errors, fmt.Sprintf("Service '%s': has backup_exempt but is in roles::backup::services - drop one of them", svc.Name))
			continue
		}
		if inBackup || svc.BackupExempt != "" {
			continue
		}
		mounts, err := composeMounts(filepath.Join(repoRoot, "services", svc.Name, "docker-compose.yml"))
		if err != nil {
			continue // a missing compose file is reported by the main checks
		}
		state := stateMounts(mounts)
		if len(state) == 0 {
			continue
		}
		var uncovered []string
		for _, s := range state {
			if svc.Host == "nas" && strings.HasPrefix(s, "/") && (underAny(s, nasRoots) || contains(watchDirs, s)) {
				continue
			}
			uncovered = append(uncovered, s)
		}
		if len(uncovered) == 0 {
			continue
		}
		sort.Strings(uncovered)
		errors = append(errors, fmt.Sprintf(
			"Service '%s': keeps state (%s) but is not backed up - add it to roles::backup::services in openvox/data/nodes/<host>.yaml, or set backup_exempt: \"<reason>\" in its catalog entry",
			svc.Name, strings.Join(uncovered, ", ")))
	}

	var stale []string
	for name, file := range backed {
		if !known[name] {
			stale = append(stale, fmt.Sprintf("%s (%s)", name, file))
		}
	}
	sort.Strings(stale)
	for _, s := range stale {
		warnings = append(warnings, fmt.Sprintf("roles::backup::services lists %s, which is not in services_catalog", s))
	}
	return errors, warnings
}

func contains(list []string, v string) bool {
	for _, x := range list {
		if strings.TrimRight(x, "/") == strings.TrimRight(v, "/") {
			return true
		}
	}
	return false
}
