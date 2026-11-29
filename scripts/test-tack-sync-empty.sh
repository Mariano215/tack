#!/usr/bin/env bash
# tack sync on a machine with no profile checkouts must not report the unmatched
# profile glob as a profile that is not a git repo.
set -uo pipefail
CORE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d 2>/dev/null || mktemp -d -t tacksync)"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/Projects"
out="$(env -u CLAUDE_CONFIG_DIR HOME="$TMP" HARNESS_ORG=example CODEX_HOME="$TMP/codex" bash "$CORE/bin/tack" sync 2>&1)"
case "$out" in
  *"NOT A GIT REPO"*) echo "test-tack-sync-empty: empty harness root reported as a profile: $out"; exit 1 ;;
esac
echo "test-tack-sync-empty: ok"
