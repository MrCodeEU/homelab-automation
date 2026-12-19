package collectors

import (
	"reflect"
	"testing"
)

func TestLogCoverageFindsContainerWithoutLogs(t *testing.T) {
	running := []hostContainer{{"nuc", "app"}, {"nuc", "db"}, {"nas", "web"}}
	logged := map[hostContainer]bool{{"nuc", "app"}: true, {"nas", "web"}: true}
	hosts, missing := logCoverageGaps(running, logged, map[string]bool{"nuc": true, "nas": true})
	if len(hosts) != 0 {
		t.Fatalf("silent hosts = %v, want none", hosts)
	}
	if want := []hostContainer{{"nuc", "db"}}; !reflect.DeepEqual(missing, want) {
		t.Fatalf("missing = %v, want %v", missing, want)
	}
}

func TestLogCoverageHostDownIsOneFinding(t *testing.T) {
	running := []hostContainer{{"ugreen", "a"}, {"ugreen", "b"}, {"nuc", "app"}}
	logged := map[hostContainer]bool{{"nuc", "app"}: true}
	hosts, missing := logCoverageGaps(running, logged, map[string]bool{"nuc": true})
	if want := []string{"ugreen"}; !reflect.DeepEqual(hosts, want) {
		t.Fatalf("silent hosts = %v, want %v", hosts, want)
	}
	if len(missing) != 0 {
		t.Fatalf("containers of a silent host must not be listed one by one, got %v", missing)
	}
}

func TestLogCoverageSkipsSilentAndEphemeral(t *testing.T) {
	running := []hostContainer{{"nas", "Photon"}, {"nuc", "trivy-run-1a2b3c"}}
	hosts, missing := logCoverageGaps(running, map[hostContainer]bool{}, map[string]bool{"nas": true, "nuc": true})
	if len(hosts) != 0 || len(missing) != 0 {
		t.Fatalf("got hosts %v missing %v, want none", hosts, missing)
	}
}
