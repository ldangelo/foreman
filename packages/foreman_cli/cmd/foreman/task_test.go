package main

import (
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/fortium/foreman/packages/foreman_cli/internal/client"
)

func TestTaskApprovePostsTaskApproveCommand(t *testing.T) {
	var captured []byte
	var seenPath, seenMethod string

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		seenPath, seenMethod = r.URL.Path, r.Method
		captured, _ = io.ReadAll(r.Body)
		w.WriteHeader(http.StatusCreated)
		_, _ = w.Write([]byte(`{"status":"accepted"}`))
	}))
	defer srv.Close()

	c := &client.Client{BaseURL: srv.URL, HTTP: srv.Client()}
	if err := runTask(c, []string{"approve", "adhoc-123"}); err != nil {
		t.Fatalf("runTask: %v", err)
	}

	if seenPath != "/api/commands" || seenMethod != http.MethodPost {
		t.Fatalf("request: got %s %s, want POST /api/commands", seenMethod, seenPath)
	}
	var env commandEnvelope
	if err := json.Unmarshal(captured, &env); err != nil {
		t.Fatalf("decode: %v", err)
	}
	if env.Type != "task.approve" {
		t.Fatalf("type: got %q, want task.approve", env.Type)
	}
	if env.Payload["task_id"] != "adhoc-123" {
		t.Fatalf("task_id: got %v", env.Payload["task_id"])
	}
	// The Task aggregate rejects a task.approve without approved_by.
	if env.Payload["approved_by"] != "operator" {
		t.Fatalf("approved_by: got %v, want operator", env.Payload["approved_by"])
	}
}

func TestTaskApproveApprovedByFlagAfterID(t *testing.T) {
	var captured []byte
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		captured, _ = io.ReadAll(r.Body)
		w.WriteHeader(http.StatusCreated)
		_, _ = w.Write([]byte(`{"status":"accepted"}`))
	}))
	defer srv.Close()

	c := &client.Client{BaseURL: srv.URL, HTTP: srv.Client()}
	if err := runTask(c, []string{"approve", "t-1", "--approved-by", "alice"}); err != nil {
		t.Fatalf("runTask: %v", err)
	}

	var env commandEnvelope
	if err := json.Unmarshal(captured, &env); err != nil {
		t.Fatalf("decode: %v", err)
	}
	if env.Payload["task_id"] != "t-1" || env.Payload["approved_by"] != "alice" {
		t.Fatalf("payload: got %v", env.Payload)
	}
}

// A seat credential is refused by the server; the CLI surfaces the body and exits non-zero.
func TestTaskApproveSurfacesRoleForbidden(t *testing.T) {
	const body = `{"error":"role_forbidden","role":"seat","type":"task.approve"}`
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusForbidden)
		_, _ = w.Write([]byte(body))
	}))
	defer srv.Close()

	c := &client.Client{BaseURL: srv.URL, HTTP: srv.Client()}
	err := runTask(c, []string{"approve", "adhoc-123"})
	if err == nil {
		t.Fatal("expected an error for a 403")
	}
	var httpErr *client.Error
	if !errors.As(err, &httpErr) || httpErr.Status != http.StatusForbidden {
		t.Fatalf("error: got %v, want a 403 client.Error", err)
	}
	if !strings.Contains(err.Error(), "role_forbidden") {
		t.Fatalf("error text should carry the body, got %q", err.Error())
	}
	if code := client.ExitCode(err); code == 0 {
		t.Fatalf("exit code: got %d, want non-zero", code)
	}
}

func TestTaskApproveRequiresTaskID(t *testing.T) {
	hit := false
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		hit = true
		w.WriteHeader(http.StatusCreated)
	}))
	defer srv.Close()

	c := &client.Client{BaseURL: srv.URL, HTTP: srv.Client()}
	for _, args := range [][]string{{"approve"}, {"approve", "--approved-by", "x"}, {"approve", "a", "b"}} {
		err := runTask(c, args)
		if err == nil {
			t.Fatalf("%v: expected a usage error", args)
		}
		var usageErr *client.UsageError
		if !errors.As(err, &usageErr) || client.ExitCode(err) == 0 {
			t.Fatalf("%v: got %v, want a non-zero usage error", args, err)
		}
	}
	if hit {
		t.Fatal("a usage error must not reach the server")
	}
}

func TestTaskUnknownOrMissingSubcommandIsUsageError(t *testing.T) {
	c := &client.Client{BaseURL: "http://127.0.0.1:0"}
	for _, args := range [][]string{{}, {"retry"}} {
		var usageErr *client.UsageError
		if err := runTask(c, args); !errors.As(err, &usageErr) {
			t.Fatalf("%v: got %v, want usage error", args, err)
		}
	}
}
