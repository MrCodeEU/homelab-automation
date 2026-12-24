package deployagent

import (
	"context"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"
)

func TestNtfySendsHeaderFile(t *testing.T) {
	header := filepath.Join(t.TempDir(), "deploy.header")
	if err := os.WriteFile(header, []byte("Authorization: Bearer tk_test\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	for _, tc := range []struct{ file, want string }{
		{header, "Bearer tk_test"},
		{filepath.Join(t.TempDir(), "missing"), ""},
	} {
		var got string
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			got = r.Header.Get("Authorization")
		}))
		err := Ntfy{URL: srv.URL, HeaderFile: tc.file}.Notify(context.Background(), Result{Host: "nuc", Outcome: "success"})
		srv.Close()
		if err != nil {
			t.Fatalf("%s: %v", tc.file, err)
		}
		if got != tc.want {
			t.Errorf("%s: Authorization = %q, want %q", tc.file, got, tc.want)
		}
	}
}
