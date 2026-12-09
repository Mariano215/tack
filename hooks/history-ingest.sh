#!/usr/bin/env bash
# history-ingest.sh (SessionEnd)
# Adds the session that just ended to the local history index
# (scripts/history.py, searched with `tack history search`). No model calls.
# FAIL-OPEN and silent: any missing tool or parse problem exits 0.
set -uo pipefail
command -v jq >/dev/null 2>&1 || exit 0
command -v python3 >/dev/null 2>&1 || exit 0
c="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
[ -f "$c/scripts/history.py" ] || exit 0
input=$(cat 2>/dev/null) || exit 0
path=$(printf '%s' "$input" | jq -r '.transcript_path // empty' 2>/dev/null | tr -d '\r') || exit 0
[ -n "$path" ] && [ -f "$path" ] || exit 0
python3 "$c/scripts/history.py" ingest --file "$path" --quiet >/dev/null 2>&1 || true
exit 0
