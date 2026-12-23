package main

import "testing"

func TestNtfyDetails(t *testing.T) {
	if d := ntfyDetails(""); d.AuthenticationMethod != "none" || d.AccessToken != "" {
		t.Errorf("no token: %+v", d)
	}
	d := ntfyDetails("tk_test")
	if d.AuthenticationMethod != "accessToken" || d.AccessToken != "tk_test" || d.Topic != "uptime" {
		t.Errorf("token: %+v", d)
	}
}
