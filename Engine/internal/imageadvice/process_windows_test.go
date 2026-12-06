package imageadvice

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"testing"
)

func TestWindowsCLIEntryMatchesLaunch(t *testing.T) {
	for _, test := range []struct{ provider, pkg, entry string }{
		{"claude", "@anthropic-ai/claude-code", "bin/claude.exe"},
		{"claude", "@anthropic-ai/claude-code", "cli.js"},
		{"codex", "@openai/codex", "bin/codex.js"},
	} {
		t.Run(test.entry, func(t *testing.T) {
			bin := t.TempDir()
			alternate := t.TempDir()
			if err := os.WriteFile(filepath.Join(alternate, "node.exe"), nil, 0600); err != nil {
				t.Fatal(err)
			}
			t.Setenv("PATH", alternate+string(os.PathListSeparator)+bin)
			t.Setenv("PATHEXT", ".EXE;.CMD")
			pkg := filepath.Join(bin, "node_modules", test.pkg)
			entry := filepath.Join(pkg, test.entry)
			if err := os.MkdirAll(filepath.Dir(entry), 0755); err != nil {
				t.Fatal(err)
			}
			manifest, _ := json.Marshal(map[string]any{"bin": map[string]string{test.provider: test.entry}})
			for path, data := range map[string][]byte{
				filepath.Join(bin, test.provider+".cmd"): nil,
				filepath.Join(bin, "node.exe"):           nil,
				filepath.Join(pkg, "package.json"):       manifest,
				entry:                                    nil,
			} {
				if err := os.WriteFile(path, data, 0600); err != nil {
					t.Fatal(err)
				}
			}
			resolved, err := WindowsCLIEntry(test.provider)
			if err != nil || resolved != entry {
				t.Fatalf("entry = %q, %v; want %q", resolved, err, entry)
			}
			cmd, err := providerCommand(context.Background(), resolved, []string{"--version"})
			if err != nil {
				t.Fatal(err)
			}
			if filepath.Ext(entry) == ".exe" {
				if cmd.Path != entry || len(cmd.Args) != 2 {
					t.Fatalf("native launch: %v", cmd.Args)
				}
			} else if cmd.Path != filepath.Join(bin, "node.exe") || len(cmd.Args) != 3 || cmd.Args[1] != entry {
				t.Fatalf("Node launch: %v", cmd.Args)
			}
		})
	}
}
