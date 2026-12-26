// Package ntfyauth reads the ntfy credentials that roles::ntfy_token_file
// writes for a host: /etc/ntfy-tokens/<user>.header, one line
// "Authorization: Bearer tk_...", root only. The same file serves curl
// (-H @file) and the Go clients.
//
// A missing or empty file means no credentials: the client publishes
// anonymously, which ntfy refuses since ntfy_anonymous_access went false
// (2026-12-26). The file is read on every send, so a rotated token needs no restart.
package ntfyauth

import (
	"net/http"
	"os"
	"strings"
)

// Authorization returns the Authorization header value from path, or ""
// when the file is missing, empty or not an Authorization header.
func Authorization(path string) string {
	if path == "" {
		return ""
	}
	b, err := os.ReadFile(path)
	if err != nil {
		return ""
	}
	name, value, ok := strings.Cut(strings.TrimSpace(string(b)), ":")
	if !ok || !strings.EqualFold(strings.TrimSpace(name), "Authorization") {
		return ""
	}
	return strings.TrimSpace(value)
}

// Token returns the bare token from a "Bearer <token>" header file, or "".
func Token(path string) string {
	scheme, token, ok := strings.Cut(Authorization(path), " ")
	if !ok || !strings.EqualFold(scheme, "Bearer") {
		return ""
	}
	return strings.TrimSpace(token)
}

// Set adds the Authorization header from path to req, if there is one.
func Set(req *http.Request, path string) {
	if v := Authorization(path); v != "" {
		req.Header.Set("Authorization", v)
	}
}
