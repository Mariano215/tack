#!/usr/bin/env python3
"""history.py: a local search index over past Claude Code sessions.

Claude Code already writes every session to <config>/projects/*/*.jsonl. This
indexes what a person would search for later (prompts, assistant text, the
command or path of each tool call, and each repo's .agent/log.md) into one
SQLite FTS5 database. Tool results are left out on purpose: they are most of
the bytes, mostly file dumps and images, and indexing them would copy client
evidence into a second place.

No model calls, no network, stdlib only. Searching costs nothing until used.

  history.py ingest [--all | --file PATH]
  history.py import-claude-mem [DB]
  history.py search QUERY [--project P] [--since YYYY-MM-DD] [--kind K] [--limit N] [--all-terms]
  history.py show SESSION [--grep TEXT]
  history.py stats
"""
import argparse
import glob
import json
import os
import re
import sqlite3
import sys

HOME = os.path.expanduser("~")
# harness:shared - one index per machine over every profile's config dir.
DB_PATH = os.environ.get("TACK_HISTORY_DB") or os.path.join(HOME, ".claude-history", "history.db")
MAX_TEXT = 20000
MAX_TOOL = 500
# Harness deliveries (background-task events, hook text) are not the work.
NOISE = re.compile(r"\s*(<(system|task-notification|system-reminder|local-command-stdout)>|Base directory for this skill:)")
# Key-shaped secrets are redacted before they reach the index. The transcript
# still holds them; the index should not be a second, searchable copy.
SECRET = re.compile(r"(sk-[A-Za-z0-9_-]{20,}|gh[pousr]_[A-Za-z0-9]{30,}|github_pat_[A-Za-z0-9_]{30,}"
                    r"|AKIA[0-9A-Z]{16}|xox[abpr]-[A-Za-z0-9-]{20,}|AIza[0-9A-Za-z_-]{35}"
                    r"|-----BEGIN [A-Z ]*PRIVATE KEY-----[\s\S]*?(-----END [A-Z ]*PRIVATE KEY-----|$))")
# claude-mem's own observer sessions summarize other sessions; indexing them doubles every hit.
SKIP_PATH = re.compile(r"claude-mem-observer-sessions")
SEARCH_CALL = re.compile(r"^ToolSearch: |mcp-search__|^Skill: (claude-mem:)?mem-search|tack history (search|show)|history\.py (search|show)")

SCHEMA = """
CREATE TABLE IF NOT EXISTS sessions(
  id TEXT PRIMARY KEY, project TEXT, cwd TEXT, started TEXT, ended TEXT,
  model TEXT, source TEXT);
CREATE TABLE IF NOT EXISTS files(
  path TEXT PRIMARY KEY, size INTEGER, mtime REAL, offset INTEGER);
CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY, value TEXT);
CREATE VIRTUAL TABLE IF NOT EXISTS entries USING fts5(
  text, session_id UNINDEXED, ts UNINDEXED, kind UNINDEXED,
  project UNINDEXED, src UNINDEXED, tokenize='porter unicode61');
"""


def die(msg, code=2):
    print("history: " + msg, file=sys.stderr)
    sys.exit(code)


def connect():
    d = os.path.dirname(DB_PATH)
    os.makedirs(d, mode=0o700, exist_ok=True)
    new = not os.path.exists(DB_PATH)
    try:
        db = sqlite3.connect(DB_PATH, timeout=30)
        db.executescript(SCHEMA)
    except sqlite3.OperationalError as e:
        if "fts5" in str(e).lower():
            die("this python3's sqlite has no FTS5. Fix: use a python3 built with "
                "SQLite FTS5 (python.org or Homebrew builds have it).")
        raise
    if new:
        os.chmod(DB_PATH, 0o600)
    return db


def config_dirs():
    dirs = [os.environ.get("CLAUDE_CONFIG_DIR") or os.path.join(HOME, ".claude")]
    # harness:shared - the default config dir is indexed from any profile shell.
    dirs.append(os.path.join(HOME, ".claude"))
    profiles = os.environ.get("HARNESS_PROFILE_HOME") or os.path.join(HOME, ".claude-profiles")
    dirs += sorted(glob.glob(os.path.join(profiles, "*")))
    seen, out = set(), []
    for d in dirs:
        r = os.path.realpath(d)
        if r not in seen and os.path.isdir(os.path.join(r, "projects")):
            seen.add(r)
            out.append(r)
    return out


def project_of(cwd, fallback):
    return os.path.basename(cwd.rstrip("/")) if cwd else fallback


def tool_line(block):
    inp = block.get("input") or {}
    name = block.get("name", "?")
    for k in ("command", "file_path", "pattern", "url", "query", "skill", "description", "prompt"):
        v = inp.get(k)
        if isinstance(v, str) and v:
            return (name + ": " + v)[:MAX_TOOL]
    return name


def entries_from_record(o):
    """Yield (kind, text) pairs worth indexing from one transcript record."""
    t = o.get("type")
    m = o.get("message")
    if t not in ("user", "assistant") or not isinstance(m, dict):
        return
    c = m.get("content")
    if isinstance(c, str):
        if t == "user" and c.strip() and not NOISE.match(c):
            yield "prompt", c
        return
    if not isinstance(c, list):
        return
    for b in c:
        if not isinstance(b, dict):
            continue
        bt = b.get("type")
        if bt == "text" and b.get("text", "").strip() and not NOISE.match(b["text"]):
            yield ("prompt" if t == "user" else "assistant"), b["text"]
        elif bt == "tool_use":
            line = tool_line(b)
            # A past search repeats its own words, so it would rank first for
            # the same query and push the real answer down.
            if not SEARCH_CALL.search(line):
                yield "tool", line


def upsert_session(db, sid, project, cwd, ts, model, source):
    row = db.execute("SELECT started, ended FROM sessions WHERE id=?", (sid,)).fetchone()
    if row is None:
        db.execute("INSERT INTO sessions VALUES(?,?,?,?,?,?,?)",
                   (sid, project, cwd, ts, ts, model, source))
        return
    started, ended = row
    started = min(x for x in (started, ts) if x) if (started or ts) else None
    ended = max(x for x in (ended, ts) if x) if (ended or ts) else None
    db.execute("UPDATE sessions SET started=?, ended=?, "
               "project=CASE WHEN cwd IS NULL AND ? IS NOT NULL THEN ? ELSE project END, "
               "cwd=COALESCE(cwd, ?), model=COALESCE(?, model) WHERE id=?",
               (started, ended, cwd, project, cwd, model, sid))


def ingest_transcript(db, path):
    """Read the part of one .jsonl not read before. Returns rows added."""
    try:
        st = os.stat(path)
    except OSError:
        return 0
    row = db.execute("SELECT size, mtime, offset FROM files WHERE path=?", (path,)).fetchone()
    offset = 0
    if row:
        if row[0] == st.st_size and row[1] == st.st_mtime:
            return 0
        offset = row[2] if st.st_size >= row[2] else 0
        if offset == 0:
            db.execute("DELETE FROM entries WHERE src=?", (path,))
    fallback = os.path.basename(os.path.dirname(path))
    added = 0
    sessions = {}
    sess_cwd = {}
    with open(path, "rb") as f:
        f.seek(offset)
        for raw in f:
            if not raw.endswith(b"\n"):
                break  # a line still being written; read it next time
            offset += len(raw)
            try:
                o = json.loads(raw)
            except ValueError:
                continue
            if o.get("isSidechain"):
                continue
            sid = o.get("sessionId")
            if not sid:
                continue
            cwd = o.get("cwd") or sess_cwd.get(sid, "")
            sess_cwd[sid] = cwd
            ts = o.get("timestamp") or ""
            m = o.get("message") if isinstance(o.get("message"), dict) else {}
            model = m.get("model") if o.get("type") == "assistant" else None
            if model == "<synthetic>":
                model = None
            pairs = list(entries_from_record(o))
            if not pairs and sid in sessions:
                continue
            project = project_of(cwd, fallback)
            sessions[sid] = True
            upsert_session(db, sid, project, cwd or None, ts or None, model, "transcript")
            for kind, text in pairs:
                db.execute("INSERT INTO entries(text, session_id, ts, kind, project, src) "
                           "VALUES(?,?,?,?,?,?)", (SECRET.sub("[REDACTED]", text)[:MAX_TEXT], sid, ts, kind, project, path))
                added += 1
    db.execute("INSERT OR REPLACE INTO files VALUES(?,?,?,?)",
               (path, st.st_size, st.st_mtime, offset))
    return added


HEAD = re.compile(r"^## (\d{4}-\d{2}-\d{2})(?:[ T](\d{2}:\d{2}))?", re.M)


def ingest_log(db, cwd):
    """Index <cwd>/.agent/log.md, one row per '## <date>' section."""
    path = os.path.join(cwd, ".agent", "log.md")
    try:
        st = os.stat(path)
    except OSError:
        return 0
    row = db.execute("SELECT size, mtime FROM files WHERE path=?", (path,)).fetchone()
    if row and row[0] == st.st_size and row[1] == st.st_mtime:
        return 0
    db.execute("DELETE FROM entries WHERE src=?", (path,))
    with open(path, encoding="utf-8", errors="replace") as f:
        text = f.read()
    sid = "log:" + cwd
    project = project_of(cwd, cwd)
    marks = list(HEAD.finditer(text))
    added = 0
    for i, mk in enumerate(marks):
        body = text[mk.start(): marks[i + 1].start() if i + 1 < len(marks) else len(text)]
        ts = mk.group(1) + ("T" + mk.group(2) if mk.group(2) else "")
        upsert_session(db, sid, project, cwd, ts, None, "log")
        db.execute("INSERT INTO entries(text, session_id, ts, kind, project, src) "
                   "VALUES(?,?,?,?,?,?)", (SECRET.sub("[REDACTED]", body)[:MAX_TEXT], sid, ts, "log", project, path))
        added += 1
    db.execute("INSERT OR REPLACE INTO files VALUES(?,?,?,?)", (path, st.st_size, st.st_mtime, 0))
    return added


def cmd_ingest(a):
    db = connect()
    added = 0
    if a.file and SKIP_PATH.search(a.file):
        cwds = set()
    elif a.file:
        added += ingest_transcript(db, os.path.realpath(a.file))
        cwds = {r[0] for r in db.execute(
            "SELECT DISTINCT cwd FROM sessions WHERE id IN "
            "(SELECT DISTINCT session_id FROM entries WHERE src=?)", (os.path.realpath(a.file),)) if r[0]}
    else:
        for d in config_dirs():
            for p in sorted(glob.glob(os.path.join(d, "projects", "*", "*.jsonl"))):
                if SKIP_PATH.search(p):
                    continue
                added += ingest_transcript(db, p)
                db.commit()
        cwds = {r[0] for r in db.execute(
            "SELECT DISTINCT cwd FROM sessions WHERE source='transcript' AND cwd IS NOT NULL")}
    for cwd in sorted(cwds):
        added += ingest_log(db, cwd)
    db.commit()
    if not a.quiet:
        print("history: %d rows added" % added)


def cmd_import(a):
    src = a.db or os.path.join(HOME, ".claude-mem", "claude-mem.db")
    if not os.path.isfile(src):
        die("no claude-mem database at %s. Fix: pass its path, e.g. a backup file." % src)
    db = connect()
    mem = sqlite3.connect("file:%s?mode=ro" % src, uri=True)

    def mark(key):
        r = db.execute("SELECT value FROM meta WHERE key=?", (key,)).fetchone()
        return int(r[0]) if r else 0

    added = 0
    last = mark("mem_obs")
    for (oid, sid, project, typ, title, sub, facts, narr, created) in mem.execute(
            "SELECT id, memory_session_id, project, type, title, subtitle, facts, narrative, "
            "created_at FROM observations WHERE id>? ORDER BY id", (last,)):
        text = "\n".join(x for x in (title, sub, narr, facts) if x)
        if text:
            s = "mem:" + sid
            upsert_session(db, s, project, None, created, None, "claude-mem")
            db.execute("INSERT INTO entries(text, session_id, ts, kind, project, src) VALUES(?,?,?,?,?,?)",
                       (SECRET.sub("[REDACTED]", text)[:MAX_TEXT], s, created, "mem-" + (typ or "obs"), project, "mem:obs:%d" % oid))
            added += 1
        last = oid
    db.execute("INSERT OR REPLACE INTO meta VALUES('mem_obs', ?)", (str(last),))
    last = mark("mem_sum")
    for row in mem.execute(
            "SELECT id, memory_session_id, project, request, investigated, learned, completed, "
            "next_steps, created_at FROM session_summaries WHERE id>? ORDER BY id", (last,)):
        sid_, sid, project, created = row[0], row[1], row[2], row[8]
        labels = ("Request", "Investigated", "Learned", "Completed", "Next")
        text = "\n".join("%s: %s" % (l, v) for l, v in zip(labels, row[3:8]) if v)
        if text:
            s = "mem:" + sid
            upsert_session(db, s, project, None, created, None, "claude-mem")
            db.execute("INSERT INTO entries(text, session_id, ts, kind, project, src) VALUES(?,?,?,?,?,?)",
                       (SECRET.sub("[REDACTED]", text)[:MAX_TEXT], s, created, "mem-summary", project, "mem:sum:%d" % sid_))
            added += 1
        last = sid_
    db.execute("INSERT OR REPLACE INTO meta VALUES('mem_sum', ?)", (str(last),))
    db.commit()
    print("history: %d claude-mem rows imported" % added)


def fts_query(q, all_terms):
    words = re.findall(r"[\w.\-]+", q, re.UNICODE)
    terms = ['"%s"' % w.replace('"', "") for w in words if w.strip(".-")]
    if not terms:
        die("empty query")
    return (" AND " if all_terms else " OR ").join(terms)


def cmd_search(a):
    db = connect()
    where, args = ["entries MATCH ?"], [fts_query(a.query, a.all_terms)]
    if a.project:
        where.append("(project LIKE ? OR session_id IN (SELECT id FROM sessions WHERE cwd LIKE ?))")
        args += ["%" + a.project + "%", "%" + a.project + "%"]
    if a.since:
        where.append("ts >= ?")
        args.append(a.since)
    if a.kind:
        where.append("kind LIKE ?")
        args.append(a.kind + "%")
    sql = ("SELECT ts, project, kind, session_id, snippet(entries, 0, '[', ']', ' ... ', 24) "
           "FROM entries WHERE %s ORDER BY kind = 'tool', bm25(entries) LIMIT ?" % " AND ".join(where))
    rows = db.execute(sql, args + [a.limit]).fetchall()
    if not rows:
        print("history: no hits")
        return
    for ts, project, kind, sid, snip in rows:
        print("%s  %-24s %-12s %s" % ((ts or "")[:16], (project or "")[:24], kind, sid))
        print("    " + " ".join(snip.split()))


def cmd_show(a):
    db = connect()
    rows = db.execute("SELECT id FROM sessions WHERE id=? OR id LIKE ?", (a.session, a.session + "%")).fetchall()
    if len(rows) != 1:
        die("%d sessions match %r. Fix: give more of the id." % (len(rows), a.session))
    sid = rows[0][0]
    for ts, kind, text in db.execute(
            "SELECT ts, kind, text FROM entries WHERE session_id=? ORDER BY ts, rowid", (sid,)):
        if a.grep and a.grep.lower() not in text.lower():
            continue
        print("--- %s %s" % ((ts or "")[:19], kind))
        print(text if len(text) < 3000 else text[:3000] + " ...")


def cmd_stats(a):
    db = connect()
    print("database: %s (%.1f MB)" % (DB_PATH, os.path.getsize(DB_PATH) / 1e6))
    print("sessions: %d   files: %d" % (db.execute("SELECT count(*) FROM sessions").fetchone()[0],
                                       db.execute("SELECT count(*) FROM files").fetchone()[0]))
    for kind, n in db.execute("SELECT CASE WHEN kind LIKE 'mem-%' THEN 'claude-mem' ELSE kind END k, "
                              "count(*) FROM entries GROUP BY k ORDER BY 2 DESC"):
        print("  %-16s %d" % (kind, n))
    print("top projects:")
    for p, n in db.execute("SELECT project, count(*) FROM entries GROUP BY project ORDER BY 2 DESC LIMIT 10"):
        print("  %-32s %d" % ((p or "")[:32], n))


def main():
    ap = argparse.ArgumentParser(prog="tack history", description="Search past Claude Code sessions.")
    sub = ap.add_subparsers(dest="cmd", required=True)
    p = sub.add_parser("ingest", help="index new transcript lines and .agent/log.md files")
    p.add_argument("--file", help="one transcript .jsonl (what the SessionEnd hook passes)")
    p.add_argument("--all", action="store_true", help="every config dir (the default)")
    p.add_argument("--quiet", action="store_true")
    p.set_defaults(fn=cmd_ingest)
    p = sub.add_parser("import-claude-mem", help="one-time import of claude-mem notes")
    p.add_argument("db", nargs="?")
    p.set_defaults(fn=cmd_import)
    p = sub.add_parser("search", help="ranked full-text search")
    p.add_argument("query")
    p.add_argument("--project")
    p.add_argument("--since")
    p.add_argument("--kind", help="prompt, assistant, tool, log, mem")
    p.add_argument("--limit", type=int, default=15)
    p.add_argument("--all-terms", action="store_true", help="every word must match (default: any word, ranked)")
    p.set_defaults(fn=cmd_search)
    p = sub.add_parser("show", help="one session's indexed entries in order")
    p.add_argument("session")
    p.add_argument("--grep")
    p.set_defaults(fn=cmd_show)
    p = sub.add_parser("stats")
    p.set_defaults(fn=cmd_stats)
    a = ap.parse_args()
    a.fn(a)


if __name__ == "__main__":
    main()
