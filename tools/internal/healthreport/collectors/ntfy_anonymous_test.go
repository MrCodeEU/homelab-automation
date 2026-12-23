package collectors

import (
	"encoding/json"
	"strings"
	"testing"
)

func TestAnonymousTopicUse(t *testing.T) {
	for _, tc := range []struct {
		method, uri, ua string
		topic, use      string
	}{
		{"GET", "/home/json?poll=1", "ntfy/1.25.2 (play; Android 17)", "home", "subscribe"},
		{"GET", "/home/ws", "HomeAssistant/2026.12.3 aiohttp/3.12", "home", "subscribe"},
		{"POST", "/deployment", "Go-http-client/2.0", "deployment", "publish"},
		{"PUT", "/backup", "curl/8.20.0", "backup", "publish"},
		{"POST", "/", "Uptime-Kuma/2.5.13", "(json body)", "publish"},
		{"GET", "/backup/publish?message=x", "curl/8.12.1", "backup", "publish"},
		{"GET", "/home,uptime/ws?since=x", "ntfy/1.25.2 (play)", "home,uptime", "subscribe"},
		// not topic use
		{"GET", "/", "Uptime-Kuma/2.5.13", "", ""},
		{"GET", "/v1/health", "curl/8.20.0", "", ""},
		{"GET", "/static/js/app.js", "curl/8.20.0", "", ""},
		{"GET", "/home", "curl/8.20.0", "", ""},
		{"POST", "/home/download", "Mozilla/5.0 (X11; Linux x86_64)", "", ""},
		{"POST", "/home/download", "Go-http-client/2.0", "", ""},
		{"GET", "/favicon.ico", "curl/8.20.0", "", ""},
	} {
		var line caddyAccessLine
		raw := `{"request":{"method":"` + tc.method + `","uri":"` + tc.uri + `","remote_ip":"192.0.2.1","headers":{"User-Agent":["` + tc.ua + `"]}}}`
		if err := json.Unmarshal([]byte(raw), &line); err != nil {
			t.Fatal(err)
		}
		topics, use, ok := anonymousTopicUse(line)
		topic := strings.Join(topics, ",")
		if ok != (tc.topic != "") || topic != tc.topic || use != tc.use {
			t.Errorf("%s %s (%s) = %q %q %v, want %q %q", tc.method, tc.uri, tc.ua, topic, use, ok, tc.topic, tc.use)
		}
		if ok && clientLabel(line) != "192.0.2.1 "+tc.ua[:indexOrLen(tc.ua, ' ')] {
			t.Errorf("clientLabel = %q", clientLabel(line))
		}
	}
}

func indexOrLen(s string, c byte) int {
	for i := 0; i < len(s); i++ {
		if s[i] == c {
			return i
		}
	}
	return len(s)
}
