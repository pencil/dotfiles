#!/usr/bin/env bash
# Checks claude-usage against fixture.json, with no network and no keychain:
#   bash bootstrap.d/claude-usage/test.sh
# Not executable, so ./dotfiles does not run it as a setup step. The expected
# reset times assume an English (US) locale; TZ is pinned to UTC.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

xcrun swiftc -framework AppKit -o "$tmp/claude-usage" "$here/claude-usage.swift"

# Foundation puts a narrow no-break space (U+202F) before AM/PM.
nnbsp=$(printf '\342\200\257')
run() {
  local out status=0
  out=$(CLAUDE_USAGE_URL=$1 TZ=UTC "$tmp/claude-usage" --print) || status=$?
  printf '%s\n' "${out//$nnbsp/ }"
  return "$status"
}

expected="Current session: 40% used. Resets Tuesday 2:00 PM
This week: 86% used. Resets Sunday 8:00 AM
Fable: 37% used. Resets Sunday 8:00 AM"
actual=$(run "file://$here/fixture.json")
if [[ "$actual" != "$expected" ]]; then
  printf 'FAIL fixture\n--- expected\n%s\n--- actual\n%s\n' "$expected" "$actual" >&2
  exit 1
fi

# Weekly limit 4 days into its window at 86 %: the pace runs out on day 4.65.
# The session limit at 10 % with 1 of 5 hours left ends at 12 %.
in_utc() { date -u -v"$1" +%Y-%m-%dT%H:%M:%S.000000+00:00; }
cat > "$tmp/pace.json" <<JSON
{"limits": [
  {"kind": "weekly_all", "percent": 86, "resets_at": "$(in_utc +3d)"},
  {"kind": "session", "percent": 10, "resets_at": "$(in_utc +1H)"}
]}
JSON
actual=$(run "file://$tmp/pace.json")
if [[ "$(sed -n 1p <<<"$actual")" != *"At this pace it runs out"* ||
      "$(sed -n 2p <<<"$actual")" != *"At this pace 12% used at reset" ]]; then
  printf 'FAIL pace\n%s\n' "$actual" >&2
  exit 1
fi

echo '{"limits": "not a list"}' > "$tmp/bad.json"
if actual=$(run "file://$tmp/bad.json"); then
  echo "FAIL bad response: exited 0" >&2
  exit 1
fi
[[ "$actual" == "Unexpected usage response" ]] || { echo "FAIL bad response: $actual" >&2; exit 1; }

echo "OK"
