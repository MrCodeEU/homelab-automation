package collectors

import (
	"net/http"
	"net/http/httptest"
	"testing"

	hr "github.com/MrCodeEU/homelab-automation/tools/internal/healthreport"
)

func TestCollectUpdatesSendsToken(t *testing.T) {
	for _, tc := range []struct{ token, want string }{
		{"tk_test", "Bearer tk_test"},
		{"", ""},
	} {
		var got string
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			got = r.Header.Get("Authorization")
		}))
		collectUpdates(hr.Config{NtfyURL: srv.URL, NtfyToken: tc.token, LookbackHours: 24}, hr.RulesFile{})
		srv.Close()
		if got != tc.want {
			t.Errorf("token %q: Authorization = %q, want %q", tc.token, got, tc.want)
		}
	}
}
