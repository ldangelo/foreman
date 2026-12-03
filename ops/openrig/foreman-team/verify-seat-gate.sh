#!/usr/bin/env bash
# Prove the seat credential is bounded on YOUR Foreman. Read-only: every check targets a project
# or run that does not exist, so nothing is created or changed. Prints one line per check and
# exits non-zero if any expectation is unmet.
#   FOREMAN_API_URL        server (default http://127.0.0.1:4766)
#   FOREMAN_SEAT           the wrapper to test (default: foreman-seat on PATH)
# A 401 on a check that expects 403/422 means wiring (token missing, wrong, or server without
# FOREMAN_API_SEAT_TOKEN), not the gate firing.
set -uo pipefail
URL="${FOREMAN_API_URL:-http://127.0.0.1:4766}"; export FOREMAN_API_URL="$URL"
SEAT="${FOREMAN_SEAT:-foreman-seat}"
fail=0
code() { curl -s -m 8 -o /dev/null -w '%{http_code}' "$@"; }
check() { # name expected actual
  if [[ "$3" == "$2" ]]; then printf 'ok    %s (%s)\n' "$1" "$3"; else printf 'FAIL  %s: expected %s, got %s\n' "$1" "$2" "$3"; fail=1; fi
}
cli() { "$SEAT" "$@" 2>&1 | grep -o 'HTTP [0-9]*' | head -1 | cut -d' ' -f2; }
cli_err() { "$SEAT" "$@" 2>&1 | grep -o '"type":"[^"]*"' | head -1; }

check "no credential, /api"            401 "$(code "$URL/api/runs")"
check "no credential, /mcp"            401 "$(code -X POST "$URL/mcp")"
check "wrong bearer, /api"             401 "$(code -H 'Authorization: Bearer wrong' "$URL/api/runs")"
check "seat reads (run list)"          ok "$("$SEAT" run list --limit 1 >/dev/null 2>&1 && echo ok || echo fail)"
check "seat run merge refused"         403 "$(cli run merge --id verify-no-such-run)"
check "seat approve-merge refused"     403 "$(cli run approve-merge --id verify-no-such-run --approver seat --identity github:seat --head-sha 0000000)"
check "seat waive-evidence refused"    403 "$(cli run waive-evidence --id verify-no-such-run --approver seat --identity github:seat --head-sha 0000000 --waive x --reason verify)"
check "seat auto-approve refused"      403 "$(cli run submit --project-id verify-no-such-project --workflow fix --prompt x --work-id verify-x)"
check "  ...and it names task.approve" '"type":"task.approve"' "$(cli_err run submit --project-id verify-no-such-project --workflow fix --prompt x --work-id verify-x)"
check "seat dispatch path is live"     422 "$(cli run submit --project-id verify-no-such-project --workflow fix --prompt x --work-id verify-x --auto-approve=false)"
exit $fail
