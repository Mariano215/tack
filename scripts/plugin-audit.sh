#!/usr/bin/env bash
# plugin-audit.sh: is every plugin the harness names still needed?
# Reads base-settings.json and the profile manifests (profiles/*/manifest.json,
# plus any manifest paths given as arguments) and reports three things:
#   inert:   a plugin turned on whose marketplace base-settings does not name.
#            It never loads, so the entry is dead or a marketplace is missing.
#   unused:  a plugin base-settings lists that no profile turns on. The false
#            entry keeps it off where it is installed; drop it once no machine
#            has it installed.
#   idle:    a marketplace base-settings registers that nothing turned on uses.
#            Every machine still clones it.
# --strict exits 1 on any inert plugin (check.sh uses it). The other two are
# review items for a human, so they never fail the build.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 1

strict=0
[ "${1:-}" = "--strict" ] && { strict=1; shift; }

manifests=""
for m in profiles/*/manifest.json "$@"; do
  [ -f "$m" ] && manifests="$manifests $m"
done

# One line per profile plugin: <manifest>\t<key>\t<value>. v1 keeps plugins at
# the top level, v2 under providers.claude.
profile_plugins="$(for m in $manifests; do
  jq -r --arg m "$m" '((.plugins // {}) + (.providers.claude.plugins // {})) | to_entries[]
    | "\($m)\t\(.key)\t\(.value)"' "$m" 2>/dev/null | tr -d '\r'
done)"
markets="$(jq -r '(.extraKnownMarketplaces // {}) | keys[]' base-settings.json | tr -d '\r')"
base_on="$(jq -r '(.enabledPlugins // {}) | to_entries[] | select(.value == true) | .key' base-settings.json | tr -d '\r')"
base_all="$(jq -r '(.enabledPlugins // {}) | keys[]' base-settings.json | tr -d '\r')"
profile_on="$(printf '%s\n' "$profile_plugins" | awk -F '\t' '$3 == "true" { print $2 }' | sort -u)"

inert=0
echo "== inert: turned on, marketplace not in base-settings =="
{ printf '%s\n' "$base_on" | sed 's/^/base-settings.json\t/'
  printf '%s\n' "$profile_plugins" | awk -F '\t' '$3 == "true" { print $1 "\t" $2 }'
} | while IFS="$(printf '\t')" read -r where key; do
  [ -n "$key" ] || continue
  mkt="${key##*@}"
  [ "$mkt" = builtin ] && continue
  grep -qxF "$mkt" <<<"$markets" && continue
  echo "  $key in $where: marketplace '$mkt' is not registered, so it never loads."
  echo "    Fix: drop the entry, or add '$mkt' to extraKnownMarketplaces in base-settings.json."
done | tee "${TMPDIR:-/tmp}/plugin-audit.$$"
[ -s "${TMPDIR:-/tmp}/plugin-audit.$$" ] && inert=1 || echo "  none"
rm -f "${TMPDIR:-/tmp}/plugin-audit.$$"

echo "== unused: listed in base-settings, turned on nowhere =="
n=0
while IFS= read -r key; do
  [ -n "$key" ] || continue
  grep -qxF "$key" <<<"$base_on" && continue
  grep -qxF "$key" <<<"$profile_on" && continue
  echo "  $key"; n=$((n+1))
done <<<"$base_all"
[ "$n" -eq 0 ] && echo "  none"

echo "== idle: marketplace registered, no plugin from it turned on =="
n=0
used="$(printf '%s\n%s\n' "$base_on" "$profile_on" | sed -n 's/.*@//p' | sort -u)"
while IFS= read -r mkt; do
  [ -n "$mkt" ] || continue
  grep -qxF "$mkt" <<<"$used" && continue
  echo "  $mkt"; n=$((n+1))
done <<<"$markets"
[ "$n" -eq 0 ] && echo "  none"

if [ "$strict" -eq 1 ] && [ "$inert" -eq 1 ]; then
  echo "plugin-audit: inert plugin entries above. Fix each as its line says."
  exit 1
fi
exit 0
