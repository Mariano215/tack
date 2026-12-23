#!/usr/bin/env bash
# session-summary.sh
# In a repo with a .agent/ directory, asks for a session summary appended to
# .agent/log.md (debounced: once per 10 min), so open bugs, security findings
# and next steps survive the session. `mkdir .agent` is how a repo opts in.
# Every other repo gets nothing.
set -euo pipefail
command -v jq >/dev/null 2>&1 || exit 0  # fail open: the output is built with jq

# The hook can only inject a prompt, it cannot capture the reply, so the write
# instruction has to live in the prompt itself.
input=$(cat 2>/dev/null || echo "")
cwd=""
if [ -n "$input" ] && command -v jq >/dev/null 2>&1; then
    cwd=$(jq -r '.cwd // ""' <<< "$input" 2>/dev/null | tr -d '\r')
fi

# Speak only where the summary has a home. Stop fires after every turn, not
# at session end, so without this gate the prompt filled the transcript in
# every repo that had not opted in.
[ -n "$cwd" ] && [ -d "$cwd/.agent" ] || exit 0

SENTINEL="${CLAUDE_CONFIG_DIR:-$HOME/.claude}/.session-summary-last"
NOW=$(date +%s)
DEBOUNCE=600  # 10 minutes

if [ -f "$SENTINEL" ]; then
    LAST=$(cat "$SENTINEL" 2>/dev/null || echo 0)
    ELAPSED=$(( NOW - LAST ))
    if [ "$ELAPSED" -lt "$DEBOUNCE" ]; then
        exit 0  # Too soon, skip
    fi
fi

echo "$NOW" > "$SENTINEL"

BASE="SESSION ENDING.\n\n1. Summarize completed work (1-3 bullets: what was built, fixed, or reviewed)\n2. Note any uncommitted changes or open branches\n3. Flag any CRITICAL/HIGH security findings that remain unfixed"
TAIL="\n\nDo not ask about saving memory. claude-mem captures automatically at session end.\n\nThe summary goes in the file only. The user already has your answer, so do not repeat it or the four points in chat. After the call, reply with this one line and nothing else: Logged to .agent/log.md."

BASE="$BASE\n4. Recommend the next steps a new session should take"
# bash-guard reads an unquoted heredoc body as commands, so a log entry that
# mentions a secret file name would be denied. A quoted heredoc
# with the date printed outside it is plain text to the guard.
TAIL="\n\nThis repo has .agent/, so append the four points above to .agent/log.md under a '## YYYY-MM-DD HH:MM' heading. Append, never rewrite the file. Write it in one Bash call: date '+%n## %Y-%m-%d %H:%M' >> .agent/log.md && cat >> .agent/log.md <<'EOF', then the four points, then a line with EOF. Keep 'EOF' quoted and add no \$( or other commands to that call.$TAIL"

jq -n --arg ctx "$(printf "%b" "$BASE$TAIL")" '{
  "hookSpecificOutput": {
    "hookEventName": "Stop",
    "additionalContext": $ctx
  }
}'
