#!/usr/bin/env bash
# The Stop hook speaks only in repos that opted in with .agent/. Elsewhere it
# fired on every turn after the debounce and filled the transcript.
set -uo pipefail
HOOK="$(cd "$(dirname "$0")/.." && pwd)/hooks/session-summary.sh"
fail=0
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT

run() {  # run <cwd>: fresh config dir each time so the debounce never hides output
    local cfg; cfg=$(mktemp -d "$tmp/cfg.XXXX")
    printf '{"cwd":"%s"}' "$1" | CLAUDE_CONFIG_DIR="$cfg" bash "$HOOK"
}

mkdir -p "$tmp/plain" "$tmp/optin/.agent"

out=$(run "$tmp/plain")
if [ -n "$out" ]; then echo "FAIL: repo without .agent/ got output: $out"; fail=1; fi

out=$(run "$tmp/optin")
case "$out" in
    *".agent/log.md"*) ;;
    *) echo "FAIL: repo with .agent/ got no log instruction: $out"; fail=1 ;;
esac

# Without this the model posts a second report under the real answer.
case "$out" in
    *"do not repeat it or the four points in chat"*) ;;
    *) echo "FAIL: hook does not keep the summary out of chat"; fail=1 ;;
esac

[ "$fail" -eq 0 ] && echo "session-summary: all checks pass"
exit "$fail"
