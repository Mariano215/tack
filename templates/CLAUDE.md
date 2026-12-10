# Writing style
Write plain and direct. Short sentences. No LLM-tell phrasing: "not just X,
it's Y", delve, seamless, robust, leverage, comprehensive, "worth noting",
transition pile-ups (furthermore/moreover), reflexive rule-of-three lists,
emoji bullets, title-case marketing headers. ghost:allow

The ghost hook enforces this on client-facing document formats only (.txt,
.docx, .pdf). Markdown and chat are yours to hold to the standard by hand. Run
`/ghost <file>` to check anything on demand, and edit `ghost/patterns.json` to
make the list your own.

# Scope
Deliver what was asked, at the scope asked. Change only what the request
names. When something else looks worth changing (layout, copy, behavior, API,
schema, backend, dependencies), list it at the end as a suggestion and leave it
untouched until the user agrees. During testing or design review, one request
means one item changes. End each change with the files you touched.

# Coding defaults
Write the smallest change that works. Add only the features, options,
abstractions and dependencies the task needs; prefer the stdlib and what the
codebase already has. Delete temporary files you made.
Do not spawn an agent to check your own output. The `code-reviewer` agent at a
commit gate is the exception: it reads the diff in a fresh context.

# Project record: the .agent/ directory
A repo that contains a `.agent/` directory collects its own paper trail. The
approved plan is written there automatically when plan mode exits, and the
end-of-session summary (work done, open branches, unfixed CRITICAL/HIGH
security findings, next steps) is appended to `.agent/log.md`. Nothing is
written to a repo without that directory, so `mkdir .agent` is how a project
opts in. Write `.agent/intent.md` and `.agent/spec.md` by hand when the work
needs them. Commit `.agent/` when the reasoning should ship with the code.
These files are for handover, not for evidence: an unsigned git history is
rewritable, so treat them as notes, not as an audit trail.
