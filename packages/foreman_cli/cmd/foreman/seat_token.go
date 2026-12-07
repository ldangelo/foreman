package main

import (
	"crypto/rand"
	"encoding/hex"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"path/filepath"
)

// seatTokenBytes is the entropy of a generated seat token (hex-encoded to 64 characters).
const seatTokenBytes = 32

// seatTokenPath is where `foreman-seat` reads the seat token: FOREMAN_SEAT_TOKEN_FILE, else
// ~/.foreman/seat-token (the same default as ops/openrig/foreman-team/bin/foreman-seat).
func seatTokenPath() (string, error) {
	if p := os.Getenv("FOREMAN_SEAT_TOKEN_FILE"); p != "" {
		return p, nil
	}
	home, err := os.UserHomeDir()
	if err != nil {
		return "", fmt.Errorf("cannot resolve the seat token path: %w (set FOREMAN_SEAT_TOKEN_FILE)", err)
	}
	return filepath.Join(home, ".foreman", "seat-token"), nil
}

// runSeatToken implements `foreman seat-token generate`: it writes a fresh random seat token to
// the seat token file (mode 600) and never prints the value, so it cannot land in a log or a
// transcript. The server reads FOREMAN_API_SEAT_TOKEN at boot, so it must be restarted afterwards.
func runSeatToken(args []string) error {
	if len(args) == 0 {
		return usageTextError("foreman seat-token: missing subcommand", usage)
	}
	switch args[0] {
	case "generate":
		return runSeatTokenGenerate(args[1:])
	default:
		return usageTextError(fmt.Sprintf("foreman seat-token: unknown subcommand %q", args[0]), usage)
	}
}

func runSeatTokenGenerate(args []string) error {
	fs := flag.NewFlagSet("seat-token generate", flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	force := fs.Bool("force", false, "replace an existing seat token file")
	if err := fs.Parse(args); err != nil {
		return usageTextError(fmt.Sprintf("foreman seat-token generate: %v", err), usage)
	}

	path, err := seatTokenPath()
	if err != nil {
		return err
	}

	raw := make([]byte, seatTokenBytes)
	if _, err := rand.Read(raw); err != nil {
		return fmt.Errorf("generate seat token: %w", err)
	}
	token := hex.EncodeToString(raw)

	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return fmt.Errorf("create %s: %w", filepath.Dir(path), err)
	}

	flags := os.O_WRONLY | os.O_CREATE | os.O_EXCL
	if *force {
		flags = os.O_WRONLY | os.O_CREATE | os.O_TRUNC
	}
	f, err := os.OpenFile(path, flags, 0o600)
	if err != nil {
		if errors.Is(err, os.ErrExist) {
			return fmt.Errorf("%s already exists: pass --force to rotate it", path)
		}
		return fmt.Errorf("write %s: %w", path, err)
	}
	if _, err := f.WriteString(token + "\n"); err != nil {
		f.Close()
		return fmt.Errorf("write %s: %w", path, err)
	}
	if err := f.Close(); err != nil {
		return fmt.Errorf("write %s: %w", path, err)
	}
	// O_CREATE only applies the mode to a new file; --force over an existing one keeps its old mode.
	if err := os.Chmod(path, 0o600); err != nil {
		return fmt.Errorf("chmod %s: %w", path, err)
	}

	fmt.Printf("wrote a new seat token to %s (mode 600); restart the server so it picks up FOREMAN_API_SEAT_TOKEN\n", path)
	return nil
}
