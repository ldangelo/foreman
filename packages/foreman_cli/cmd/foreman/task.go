package main

import (
	"encoding/json"
	"fmt"
	"os"

	"github.com/fortium/foreman/packages/foreman_cli/internal/client"
)

// taskUsage lists every `foreman task` verb.
const taskUsage = `Usage:
  foreman task approve <task-id> [--approved-by <name>]`

func runTask(c *client.Client, args []string) error {
	if len(args) == 0 {
		return usageTextError("foreman task: missing subcommand (approve)", taskUsage)
	}

	switch args[0] {
	case "approve":
		return taskApprove(c, args[1:])
	default:
		return usageTextError(fmt.Sprintf("foreman task: unknown subcommand %q", args[0]), taskUsage)
	}
}

// taskApprove approves (starts) an open task: `foreman task approve <task-id>`.
// Posts a `task.approve` command (operator-only: a seat credential gets 403
// role_forbidden). The server resolves the workflow snapshot, approval id and run
// id; the CLI sends only the task id and who approved it (`approved_by` is
// required by the Task aggregate). Pairs with `foreman run submit
// --auto-approve=false`, which creates the task without approving it.
func taskApprove(c *client.Client, args []string) error {
	fs := newFlagSet("task approve")
	approvedBy := fs.String("approved-by", "operator", "Name recorded as the approver")
	fs.Usage = func() {
		fmt.Fprint(fs.Output(), "Usage of task approve:\n  foreman task approve <task-id> [--approved-by <name>]\n\nApprove (start) an open task. Operator credential only: a seat gets 403 role_forbidden.\nPair with 'foreman run submit --auto-approve=false', which creates the task without approving it.\n\nFlags:\n")
		fs.PrintDefaults()
	}

	positional, rest := prRunID(args)
	if err := fs.parse(rest); err != nil {
		return err
	}
	if fs.NArg() > 0 {
		return usageError(fs, "foreman task approve: unexpected argument %q (expected one argument: <task-id>)", fs.Arg(0))
	}
	if positional == "" {
		return usageError(fs, "foreman task approve: <task-id> is required")
	}
	if *approvedBy == "" {
		return usageError(fs, "foreman task approve: --approved-by must not be empty")
	}

	return postCommand(c, commandEnvelope{
		Type:    "task.approve",
		Payload: map[string]any{"task_id": positional, "approved_by": *approvedBy},
	})
}

// commandEnvelope is the JSON envelope sent to /api/commands.
// The server derives the aggregate_id from the payload.
type commandEnvelope struct {
	Type        string         `json:"type"`
	CommandID   string         `json:"command_id,omitempty"`
	AggregateID string         `json:"aggregate_id,omitempty"`
	Payload     map[string]any `json:"payload"`
}

// postCommandWithResponse centralizes the POST /api/commands path.
// The server returns 201 on success with `{status: "accepted", result: ...}`.
func postCommandWithResponse(c *client.Client, body any) (map[string]any, error) {
	var out map[string]any
	if err := c.PostJSON("/api/commands", body, &out); err != nil {
		return nil, err
	}

	return out, nil
}

func postCommand(c *client.Client, body any) error {
	out, err := postCommandWithResponse(c, body)
	if err != nil {
		return err
	}

	return printJSON(out)
}

// printJSON pretty-prints a value to stdout.
func printJSON(v any) error {
	enc := json.NewEncoder(os.Stdout)
	enc.SetIndent("", "  ")
	return enc.Encode(v)
}

// getStr retrieves a string value from a map, returning empty string if not found or not a string.
func getStr(m map[string]any, key string) string {
	if v, ok := m[key].(string); ok {
		return v
	}
	return ""
}
