package ntfyauth

import (
	"net/http"
	"os"
	"path/filepath"
	"testing"
)

func TestAuthorization(t *testing.T) {
	dir := t.TempDir()
	write := func(name, content string) string {
		p := filepath.Join(dir, name)
		if err := os.WriteFile(p, []byte(content), 0o600); err != nil {
			t.Fatal(err)
		}
		return p
	}
	for _, tc := range []struct {
		name, path, auth, token string
	}{
		{"header file", write("a", "Authorization: Bearer tk_abc\n"), "Bearer tk_abc", "tk_abc"},
		{"empty file", write("b", ""), "", ""},
		{"other header", write("c", "X-Foo: bar\n"), "", ""},
		{"missing", filepath.Join(dir, "missing"), "", ""},
		{"no path", "", "", ""},
	} {
		if got := Authorization(tc.path); got != tc.auth {
			t.Errorf("%s: Authorization = %q, want %q", tc.name, got, tc.auth)
		}
		if got := Token(tc.path); got != tc.token {
			t.Errorf("%s: Token = %q, want %q", tc.name, got, tc.token)
		}
		req, _ := http.NewRequest(http.MethodPost, "http://x", nil)
		Set(req, tc.path)
		if got := req.Header.Get("Authorization"); got != tc.auth {
			t.Errorf("%s: Set header = %q, want %q", tc.name, got, tc.auth)
		}
	}
}
