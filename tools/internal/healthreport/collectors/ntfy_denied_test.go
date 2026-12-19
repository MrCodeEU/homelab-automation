package collectors

import (
	"encoding/json"
	"testing"
)

func TestTopicFromDeniedLineExtractsPathBasedTopic(t *testing.T) {
	line := `{"request":{"uri":"/docker-updates/json?poll=1","method":"GET","host":"ntfy.mljr.eu"},"status":403}`
	got := topicFromDeniedLine(line)
	if got != "docker-updates" {
		t.Fatalf("got %q, want docker-updates", got)
	}
}

func TestTopicFromDeniedLineRootPublishHasNoTopic(t *testing.T) {
	// Uptime-Kuma/diun publish JSON-body to "/" - topic lives in the body,
	// invisible to the access log. Must fall back to unknown, not panic
	// or misreport "/" as a topic name.
	line := `{"request":{"uri":"/","method":"POST","host":"ntfy.mljr.eu"},"status":403}`
	got := topicFromDeniedLine(line)
	if got != "" {
		t.Fatalf("got %q, want empty (undeterminable)", got)
	}
}

func TestTopicFromDeniedLineHandlesGarbage(t *testing.T) {
	if got := topicFromDeniedLine("not json"); got != "" {
		t.Fatalf("got %q, want empty", got)
	}
}

func TestIsScannerNoise(t *testing.T) {
	cases := map[string]bool{
		`{"request":{"uri":"/api","headers":{"User-Agent":["Mozilla/5.0 (X11; Linux x86_64)"]}}}`:                         true,
		`{"request":{"uri":"/cgi/logout","headers":{}}}`:                                                                  true,
		`{"request":{"uri":"/backup","headers":{"User-Agent":["curl/8.6.0"]}}}`:                                           false,
		`{"request":{"uri":"/","headers":{"User-Agent":["axios/1.7.2"]}}}`:                                                false,
		`{"request":{"uri":"/sdk","headers":{"User-Agent":["Moz111a/5.0 (1Pad; CPU 0S 17_2 like Mac OS X)"]}}}`:           true,
		`{"request":{"uri":"/","headers":{"User-Agent":["WMS/5.0 (Macintosh; Intel Mac OS X 10_15_2)"]}}}`:                true,
		`{"request":{"uri":"/cgi-bin/supportInstaller","headers":{"User-Agent":["curl/8.6.0"]}}}`:                         true,
		`{"request":{"uri":"/alerts/json?poll=1","headers":{"User-Agent":["ntfy/1.16.0 (fdroid; Android 14; SDK 34)"]}}}`: false,
		`{"request":{"uri":"/alerts/auth","headers":{"User-Agent":["Go-http-client/2.0"]}}}`:                              false,
	}
	for line, want := range cases {
		var parsed caddyAccessLine
		if err := json.Unmarshal([]byte(line), &parsed); err != nil {
			t.Fatal(err)
		}
		if got := isScannerNoise(parsed); got != want {
			t.Errorf("%s: got %v, want %v", line, got, want)
		}
	}
}
