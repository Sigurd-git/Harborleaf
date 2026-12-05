package main

import (
	"bytes"
	"encoding/json"
	"flag"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"strings"
	"testing"

	"github.com/Sigurd-git/harborleaf/engine/internal/remote"
)

func TestProbePrivateStdin(t *testing.T) {
	if os.Getenv("HARBORLEAF_PROBE_TEST_CHILD") == "1" {
		os.Args = []string{"harborleaf-service", "--probe-connection"}
		flag.CommandLine = flag.NewFlagSet(os.Args[0], flag.ContinueOnError)
		main()
		os.Exit(0)
	}
	for _, tc := range []struct {
		status int
		want   string
	}{{401, "authentication"}, {403, "permission_denied"}, {404, "directory"}, {503, "network"}} {
		t.Run(tc.want, func(t *testing.T) {
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				if r.Method != "PROPFIND" {
					t.Errorf("unexpected probe method %s", r.Method)
				}
				http.Error(w, "private-probe-body", tc.status)
			}))
			defer server.Close()
			config := configuration{Version: 2, Remote: remote.Config{Kind: "webdav", Name: "probe", Options: map[string]string{"url": server.URL + "/private-probe-root"}}}
			input, err := json.Marshal(config)
			if err != nil {
				t.Fatal(err)
			}
			cmd := exec.Command(os.Args[0], "-test.run=^TestProbePrivateStdin$")
			cmd.Env = append(os.Environ(), "HARBORLEAF_PROBE_TEST_CHILD=1")
			cmd.Stdin = bytes.NewReader(input)
			var stderr bytes.Buffer
			cmd.Stderr = &stderr
			out, err := cmd.Output()
			if err == nil {
				t.Fatal("unreachable directory accepted")
			}
			var result struct {
				OK   bool
				Code string
			}
			if err := json.Unmarshal(out, &result); err != nil || result.OK || result.Code != tc.want {
				t.Fatalf("%q %v", out, err)
			}
			for _, secret := range []string{"private-probe", server.URL} {
				if strings.Contains(stderr.String()+string(out), secret) {
					t.Fatalf("private probe data leaked")
				}
			}
		})
	}
}
