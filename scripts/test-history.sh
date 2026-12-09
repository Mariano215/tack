#!/usr/bin/env bash
# Covers scripts/history.py and hooks/history-ingest.sh: transcript ingest,
# incremental re-ingest without duplicates, .agent/log.md sections, the
# claude-mem import and its idempotence, search filters, and a fail-open hook.
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PY="$REPO_ROOT/scripts/history.py"
HOOK="$REPO_ROOT/hooks/history-ingest.sh"
failed=0
fail() { echo "test-history: $1"; failed=1; }
command -v python3 >/dev/null 2>&1 || { echo "test-history: skipped, no python3"; exit 0; }
python3 -c "import sqlite3; sqlite3.connect(':memory:').execute('create virtual table t using fts5(x)')" 2>/dev/null \
  || { echo "test-history: skipped, this python3 has no FTS5"; exit 0; }

TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
export HOME="$TMP/home" CLAUDE_CONFIG_DIR="$TMP/home/.claude" HARNESS_PROFILE_HOME="$TMP/none"
export TACK_HISTORY_DB="$TMP/db/history.db"
REPO="$TMP/work/acme-audit"; mkdir -p "$REPO/.agent" "$CLAUDE_CONFIG_DIR/projects/acme"
T="$CLAUDE_CONFIG_DIR/projects/acme/s1.jsonl"
line() { jq -cn --arg t "$1" --arg c "$2" --arg ts "$3" --arg cwd "$REPO" "$4"; }
{
  line user 'find the firewall rule drift' 2026-11-01T10:00:00Z '{type:$t,sessionId:"s1",cwd:$cwd,timestamp:$ts,message:{role:"user",content:$c}}'
  line assistant 'Firewall drift found in rule 42, logged as finding F-7.' 2026-11-01T10:01:00Z '{type:$t,sessionId:"s1",cwd:$cwd,timestamp:$ts,message:{model:"m",content:[{type:"text",text:$c},{type:"tool_use",id:"t1",name:"Bash",input:{command:"grep -n rule42 fw.conf"}}]}}'
  line user 'SECRETRESULT' 2026-11-01T10:01:05Z '{type:$t,sessionId:"s1",cwd:$cwd,timestamp:$ts,message:{content:[{type:"tool_result",tool_use_id:"t1",content:$c}]}}'
  line assistant 'sidechain noise' 2026-11-01T10:02:00Z '{type:$t,isSidechain:true,sessionId:"s1",cwd:$cwd,timestamp:$ts,message:{content:[{type:"text",text:$c}]}}'
} > "$T"
printf '# log\n\n## 2026-11-02 09:00\n- Done: closed finding F-7 with the vendor.\n\n## 2026-11-03\n- Next: retest VLAN 12.\n' > "$REPO/.agent/log.md"

n() { python3 "$PY" "$@" 2>&1; }
out="$(n ingest)"; [ "$out" = "history: 5 rows added" ] || fail "first ingest: $out"
out="$(n ingest)"; [ "$out" = "history: 0 rows added" ] || fail "re-ingest must add nothing: $out"
n search 'rule 42' | grep -q 'F-7' || fail "assistant text not found"
n search 'rule42' --kind tool | grep -q 'grep -n' || fail "tool command not found"
n search 'SECRETRESULT' | grep -q 'no hits' || fail "tool results must not be indexed"
n search 'sidechain' | grep -q 'no hits' || fail "sidechain lines must be skipped"
n search 'VLAN' --kind log | grep -q '2026-11-03' || fail "log.md section not found"
n search 'firewall' --project acme-audit | grep -q s1 || fail "--project filter lost the hit"
n search 'firewall' --project other | grep -q 'no hits' || fail "--project filter let a hit through"
n search 'firewall' --since 2026-12-01 | grep -q 'no hits' || fail "--since filter let a hit through"
n show s1 | grep -q 'rule 42' || fail "show did not print the session"

# Appended lines are read from the saved offset, not re-read.
line user 'second prompt about backups' 2026-11-04T10:00:00Z '{type:$t,sessionId:"s1",cwd:$cwd,timestamp:$ts,message:{content:$c}}' >> "$T"
out="$(n ingest --file "$T")"; [ "$out" = "history: 1 rows added" ] || fail "append ingest: $out"
[ "$(n search firewall --kind prompt | grep -c '^20')" = 1 ] || fail "append ingest duplicated old rows"

# claude-mem import, run twice.
M="$TMP/mem.db"
python3 - "$M" <<'PY'
import sqlite3, sys
d = sqlite3.connect(sys.argv[1])
d.execute("create table observations(id integer primary key, memory_session_id, project, type, title, subtitle, facts, narrative, created_at)")
d.execute("create table session_summaries(id integer primary key, memory_session_id, project, request, investigated, learned, completed, next_steps, created_at)")
d.execute("insert into observations values(1,'m1','acme','discovery','Payroll export gap','','','The payroll export skips terminated users','2026-06-01T00:00:00Z')")
d.execute("insert into session_summaries values(1,'m1','acme','audit payroll','exports','gap found','memo sent','retest','2026-06-01T01:00:00Z')")
d.commit()
PY
out="$(n import-claude-mem "$M")"; [ "$out" = "history: 2 claude-mem rows imported" ] || fail "import: $out"
out="$(n import-claude-mem "$M")"; [ "$out" = "history: 0 claude-mem rows imported" ] || fail "re-import must add nothing: $out"
n search 'payroll terminated' --kind mem | grep -q 'mem-discovery' || fail "imported note not found"
n import-claude-mem "$TMP/missing.db" >/dev/null 2>&1 && fail "a missing claude-mem db must exit non-zero"
[ "$(python3 -c 'import os,sys; print(oct(os.stat(sys.argv[1]).st_mode & 0o777)[2:])' "$TACK_HISTORY_DB")" = 600 ] || fail "database must be mode 600"

# Hook: fail-open on junk, and it ingests the session it is given.
mkdir -p "$CLAUDE_CONFIG_DIR/scripts"; cp "$PY" "$CLAUDE_CONFIG_DIR/scripts/history.py"
printf 'not json' | bash "$HOOK" >/dev/null 2>&1 || fail "hook must exit 0 on junk"
[ -z "$(printf 'not json' | bash "$HOOK")" ] || fail "hook printed output on junk"
jq -cn '{transcript_path:"/no/such/file"}' | bash "$HOOK" || fail "hook must exit 0 on a missing transcript"
line user 'third prompt about patching' 2026-11-05T10:00:00Z '{type:$t,sessionId:"s1",cwd:$cwd,timestamp:$ts,message:{content:$c}}' >> "$T"
jq -cn --arg p "$T" '{transcript_path:$p}' | bash "$HOOK" || fail "hook must exit 0"
n search patching | grep -q s1 || fail "hook did not ingest the transcript"
PATH="/nonexistent" /bin/bash "$HOOK" </dev/null || fail "hook must exit 0 with no jq or python3"

# A past memory search must not be indexed: it would outrank the real answer.
line assistant 'zebraquery' 2026-11-06T10:00:00Z '{type:$t,sessionId:"s1",cwd:$cwd,timestamp:$ts,message:{content:[{type:"tool_use",id:"t9",name:"mcp__plugin_claude-mem_mcp-search__search",input:{query:$c}},{type:"tool_use",id:"t10",name:"Bash",input:{command:("tack history search " + $c)}}]}}' >> "$T"
line assistant 'zebraquery' 2026-11-06T10:01:00Z '{type:$t,sessionId:"s1",cwd:$cwd,timestamp:$ts,message:{content:[{type:"tool_use",id:"t11",name:"ToolSearch",input:{query:("select:" + $c)}}]}}' >> "$T"
line user '<system>zebraquery event</system>' 2026-11-06T10:02:00Z '{type:$t,sessionId:"s1",cwd:$cwd,timestamp:$ts,message:{content:$c}}' >> "$T"
n ingest --file "$T" >/dev/null
n search zebraquery | grep -q 'no hits' || fail "search calls, ToolSearch and harness events must not be indexed"
# claude-mem's observer sessions are summaries of other sessions: skipped.
O="$CLAUDE_CONFIG_DIR/projects/-x--claude-mem-observer-sessions"; mkdir -p "$O"
line user 'yakquery' 2026-11-06T11:00:00Z '{type:$t,sessionId:"o1",cwd:$cwd,timestamp:$ts,message:{content:$c}}' > "$O/o1.jsonl"
n ingest >/dev/null; n ingest --file "$O/o1.jsonl" >/dev/null
n search yakquery | grep -q 'no hits' || fail "observer sessions must not be indexed"
# Key-shaped secrets are redacted before they reach the index.
FAKE="sk-$(printf 'x%.0s' $(seq 1 24))"
line assistant "the token is $FAKE for walruskey" 2026-11-06T12:00:00Z '{type:$t,sessionId:"s1",cwd:$cwd,timestamp:$ts,message:{content:[{type:"text",text:$c}]}}' >> "$T"
n ingest --file "$T" >/dev/null
n show s1 --grep walruskey | grep -q '\[REDACTED\]' || fail "secret was not redacted"
n show s1 | grep -q "$FAKE" && fail "secret reached the index"
# Prose ranks above tool commands for the same words.
[ "$(n search rule42 rule | sed -n 1p | awk '{print $3}')" != tool ] || fail "a tool row outranked prose"

[ "$failed" = 0 ] && echo "test-history: ok"
exit "$failed"
