#!/usr/bin/env bash
# prep_profile_dir: when ln -s fails (Git Bash without developer mode), CLAUDE.md
# is copied instead, because since Claude Code 2.1.347 an isolated config dir
# reads only its own CLAUDE.md. Other shared files stay link-or-nothing.
set -uo pipefail

CORE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d 2>/dev/null || mktemp -d -t tackclaudemd)"
trap 'rm -rf "$TMP"' EXIT

fail=0
check() { if [ "$2" = "$3" ]; then echo "ok: $1"; else echo "FAIL: $1: got '$2', want '$3'"; fail=1; fi; }

SHARED_CLAUDE="$TMP/shared"; PROFILE_HOME="$TMP/profiles"
mkdir -p "$SHARED_CLAUDE/plugins"
echo "engine block" > "$SHARED_CLAUDE/CLAUDE.md"
echo "{}" > "$SHARED_CLAUDE/personal-overrides.json"
eval "$(grep '^SHARED_LINKS=' "$CORE/bin/tack")"
eval "$(sed -n '/^prep_profile_dir() {/,/^}/p' "$CORE/bin/tack")"

# Symlinks work: CLAUDE.md is a link, as before.
prep_profile_dir ok >/dev/null 2>&1
check "link when ln works" "$([ -L "$PROFILE_HOME/ok/CLAUDE.md" ] && echo link)" "link"

# Symlinks fail: CLAUDE.md is copied and the copy is announced.
BIN="$TMP/bin"; mkdir -p "$BIN"
printf '#!/usr/bin/env bash\nexit 1\n' > "$BIN/ln"; chmod +x "$BIN/ln"
PATH="$BIN:$PATH" prep_profile_dir nolink >/dev/null 2>"$TMP/err"
cfg="$PROFILE_HOME/nolink"
check "copy when ln fails" "$([ -f "$cfg/CLAUDE.md" ] && [ ! -L "$cfg/CLAUDE.md" ] && cat "$cfg/CLAUDE.md")" "engine block"
check "copy announced" "$(grep -c 'copied CLAUDE.md' "$TMP/err")" "1"
check "other files not copied" "$([ -e "$cfg/personal-overrides.json" ] && echo copied || echo absent)" "absent"

# A CLAUDE.md already in the profile dir is never overwritten.
echo "profile own" > "$cfg/CLAUDE.md"
PATH="$BIN:$PATH" prep_profile_dir nolink >/dev/null 2>&1
check "existing file kept" "$(cat "$cfg/CLAUDE.md")" "profile own"
exit "$fail"
