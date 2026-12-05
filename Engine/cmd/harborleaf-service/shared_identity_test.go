package main

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"os"
	"strings"
	"testing"

	"github.com/Sigurd-git/harborleaf/engine/internal/remote"
	"github.com/Sigurd-git/harborleaf/engine/internal/store"
)

func TestSharedDirectoryRecoveryRequiresGuardedSFTP(t *testing.T) {
	valid := func() configuration {
		return configuration{Remote: remote.Config{Kind: "sftp", Options: map[string]string{"ssh": "ssh blhc3"}, SSHIdentity: map[string]string{"hostname": "compute", "user": "user", "port": "22"}}}
	}
	if err := valid().validateSharedDirectoryRecovery(); err != nil {
		t.Fatal(err)
	}
	for _, kind := range []string{"kind", "ssh", "snapshot", "hostname", "user", "port"} {
		t.Run(kind, func(t *testing.T) {
			config := valid()
			switch kind {
			case "kind":
				config.Remote.Kind = "webdav"
			case "ssh":
				delete(config.Remote.Options, "ssh")
			case "snapshot":
				config.Remote.SSHIdentity = nil
			default:
				delete(config.Remote.SSHIdentity, kind)
			}
			if err := config.validateSharedDirectoryRecovery(); !errors.Is(err, store.ErrRebindInvalidState) {
				t.Fatalf("unguarded recovery allowed: %v", err)
			}
		})
	}
}

func TestSharedDirectoryFailureCodesNeverExposeDiagnostics(t *testing.T) {
	for _, test := range []struct {
		err  error
		code string
	}{
		{store.ErrRebindInvalidState, "invalid_state"},
		{store.ErrRebindInsufficientCache, "insufficient_cache"},
		{store.ErrRebindPendingWrites, "pending_writes"},
		{store.ErrRebindContentMismatch, "content_mismatch"},
		{&store.RebindMismatchError{Path: "private/name", Reason: "different_content"}, "content_mismatch"},
		{store.ErrRebindMostlyMissing, "mostly_missing"},
		{remote.ErrNotFound, "content_mismatch"},
		{remote.ErrConflict, "content_mismatch"},
		{context.Canceled, "unavailable"},
		{errors.New("private SSH diagnostic"), "unavailable"},
	} {
		if got := sharedDirectoryFailureCode(test.err); got != test.code {
			t.Errorf("code=%q want=%q", got, test.code)
		}
	}
}

func TestSharedDirectoryMaintenanceRunsWithoutPortsAndReturnsPrivateJSON(t *testing.T) {
	// This idle, fresh store cannot be rebound, so the factory must never dial.
	// Reaching invalid_state rather than invalid ports exercises the actual mode.
	config := configuration{Version: 2, VolumeID: "00112233-4455-4677-8899-aabbccddeeff", Identity: "fresh", StorePath: t.TempDir(), Token: strings.Repeat("x", 32),
		Remote: remote.Config{Kind: "sftp", Options: map[string]string{"ssh": "ssh invalid.example"}, SSHIdentity: map[string]string{"hostname": "invalid.example", "user": "private-user", "port": "22"}}}
	input, err := os.CreateTemp(t.TempDir(), "input")
	if err != nil {
		t.Fatal(err)
	}
	defer input.Close()
	output, err := os.CreateTemp(t.TempDir(), "output")
	if err != nil {
		t.Fatal(err)
	}
	defer output.Close()
	if err := json.NewEncoder(input).Encode(config); err != nil {
		t.Fatal(err)
	}
	if _, err := input.Seek(0, 0); err != nil {
		t.Fatal(err)
	}
	previousArgs, previousFlags, previousInput, previousOutput := os.Args, flag.CommandLine, os.Stdin, os.Stdout
	defer func() {
		os.Args = previousArgs
		flag.CommandLine = previousFlags
		os.Stdin = previousInput
		os.Stdout = previousOutput
	}()
	os.Args = []string{"harborleaf-service", "--rebind-shared-directory"}
	flag.CommandLine = flag.NewFlagSet("maintenance-test", flag.ContinueOnError)
	os.Stdin, os.Stdout = input, output
	err = run()
	if err == nil || err.Error() != "shared directory recovery failed: invalid_state" {
		t.Fatalf("unexpected run error: %v", err)
	}
	if _, err := output.Seek(0, 0); err != nil {
		t.Fatal(err)
	}
	var result struct {
		OK   bool   `json:"ok"`
		Code string `json:"code"`
	}
	if err := json.NewDecoder(output).Decode(&result); err != nil {
		t.Fatal(err)
	}
	if result.OK || result.Code != "invalid_state" {
		t.Fatalf("unexpected result: %+v", result)
	}
}
