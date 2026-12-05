package main

import (
	"encoding/json"
	"os"
	"path/filepath"
	"testing"
)

func TestStandaloneProfileCreation(t *testing.T) {
	file := filepath.Join(t.TempDir(), "profile.json")
	args := []string{"init", "--type", "ftps", "--port", "2121", "--read-only", file, "ftp.example.org"}
	if err := profileCommand(args); err != nil {
		t.Fatal(err)
	}
	info, err := os.Stat(file)
	if err != nil {
		t.Fatal(err)
	}
	if info.Mode().Perm() != 0600 {
		t.Fatalf("profile permissions = %v", info.Mode())
	}
	data, err := os.ReadFile(file)
	if err != nil {
		t.Fatal(err)
	}
	var p profile
	if err := json.Unmarshal(data, &p); err != nil {
		t.Fatal(err)
	}
	if p.Remote.Kind != "ftp" || p.Remote.Options["explicit_tls"] != "true" || p.Remote.Options["port"] != "2121" || !p.ReadOnly || len(p.Token) != 64 || len(p.VolumeID) != 32 {
		t.Fatal("incorrect transport, identity or access mode")
	}
	if err := profileCommand(args); !os.IsExist(err) {
		t.Fatalf("second init: %v", err)
	}
	unchanged, err := os.ReadFile(file)
	if err != nil || string(unchanged) != string(data) {
		t.Fatal("second init changed existing profile")
	}
	if err := os.Chmod(file, 0644); err != nil {
		t.Fatal(err)
	}
	if err := profileCommand([]string{"serve", file}); err == nil || err.Error() != "profile must be a private regular file (chmod 600)" {
		t.Fatal("expected permission diagnostic")
	}
}
