package main

import (
	"encoding/json"
	"strings"
	"testing"
)

func TestExportNameConfigurationAndCLI(t *testing.T) {
	for _, tc := range []struct {
		name, json, cli, want string
		fail                  bool
	}{
		{"old configuration", `{}`, "", "", false},
		{"friendly name", `{"exportName":"Demo"}`, "", "Demo", false},
		{"CLI name", `{}`, "Demo", "Demo", false},
		{"matching CLI", `{"exportName":"Demo"}`, "Demo", "Demo", false},
		{"mismatched CLI", `{"exportName":"Demo"}`, "Other", "", true},
		{"nested export rejected", `{"exportName":"Demo/child"}`, "", "", true},
		{"CLI traversal rejected", `{}`, "..", "", true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			var c configuration
			if err := json.Unmarshal([]byte(tc.json), &c); err != nil {
				t.Fatal(err)
			}
			err := c.setExportName(tc.cli)
			if (err != nil) != tc.fail || (!tc.fail && c.ExportName != tc.want) {
				t.Fatalf("export=%q err=%v; want %q failure=%v", c.ExportName, err, tc.want, tc.fail)
			}
		})
	}
}

func TestExportNameBoundary(t *testing.T) {
	for _, name := range []string{"", "Demo", "Shared figures", "实验室_2026", strings.Repeat("a", 255)} {
		if !validExportName(name) {
			t.Errorf("valid name rejected: %q", name)
		}
	}
	for _, name := range []string{"/", "..", "a/b", "host:name", "a%20b", "a\x00b", " a", "a ", "a\nb", "\xff", strings.Repeat("a", 256)} {
		if validExportName(name) {
			t.Errorf("invalid name accepted: %q", name)
		}
	}
}
