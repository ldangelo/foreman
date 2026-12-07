package main

import (
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"testing"
)

var seatTokenShape = regexp.MustCompile(`^[0-9a-f]{64}\n$`)

func TestSeatTokenGenerateWritesMode600TokenAndNeverPrintsIt(t *testing.T) {
	path := filepath.Join(t.TempDir(), "nested", "seat-token")
	t.Setenv("FOREMAN_SEAT_TOKEN_FILE", path)

	var err error
	out := captureStdout(t, func() { err = runSeatToken([]string{"generate"}) })
	if err != nil {
		t.Fatalf("generate: %v", err)
	}

	body, readErr := os.ReadFile(path)
	if readErr != nil {
		t.Fatal(readErr)
	}
	if !seatTokenShape.Match(body) {
		t.Fatalf("token file is not 64 hex characters plus a newline: %q", body)
	}
	info, _ := os.Stat(path)
	if mode := info.Mode().Perm(); mode != 0o600 {
		t.Fatalf("seat token file mode = %o, want 600", mode)
	}
	if strings.Contains(out, strings.TrimSpace(string(body))) {
		t.Fatalf("the token value was printed to stdout: %q", out)
	}
}

func TestSeatTokenGenerateRefusesToOverwriteWithoutForce(t *testing.T) {
	path := filepath.Join(t.TempDir(), "seat-token")
	t.Setenv("FOREMAN_SEAT_TOKEN_FILE", path)
	if err := os.WriteFile(path, []byte("existing\n"), 0o600); err != nil {
		t.Fatal(err)
	}

	err := runSeatToken([]string{"generate"})
	if err == nil || !strings.Contains(err.Error(), "--force") {
		t.Fatalf("expected an error naming --force, got %v", err)
	}
	if body, _ := os.ReadFile(path); string(body) != "existing\n" {
		t.Fatalf("the existing token was changed without --force: %q", body)
	}
}

func TestSeatTokenGenerateForceRotatesAndRestoresMode(t *testing.T) {
	path := filepath.Join(t.TempDir(), "seat-token")
	t.Setenv("FOREMAN_SEAT_TOKEN_FILE", path)
	// an existing file with a loose mode: --force must tighten it, not keep it
	if err := os.WriteFile(path, []byte("old\n"), 0o644); err != nil {
		t.Fatal(err)
	}

	captureStdout(t, func() {
		if err := runSeatToken([]string{"generate", "--force"}); err != nil {
			t.Fatalf("generate --force: %v", err)
		}
	})

	body, _ := os.ReadFile(path)
	if !seatTokenShape.Match(body) {
		t.Fatalf("token was not rotated to a fresh value: %q", body)
	}
	info, _ := os.Stat(path)
	if mode := info.Mode().Perm(); mode != 0o600 {
		t.Fatalf("seat token file mode after --force = %o, want 600", mode)
	}
}

func TestSeatTokenRejectsUnknownSubcommand(t *testing.T) {
	if err := runSeatToken([]string{"rotate"}); err == nil {
		t.Fatal("expected a usage error for an unknown subcommand")
	}
	if err := runSeatToken(nil); err == nil {
		t.Fatal("expected a usage error with no subcommand")
	}
}
