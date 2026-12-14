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

expected="Current session: 40% used. Resets Jan 1
This week: 86% used. Resets Jan 6
Fable: 37% used. Resets Jan 6"
# Credits reset on the 1st of next month, so their line depends on today.
credits="Usage credits: 4% used. \$303.73 of \$7,000.00 spent · Resets "
actual=$(run "file://$here/fixture.json")
if [[ "$(sed -n 1,3p <<<"$actual")" != "$expected" || "$(sed -n 4p <<<"$actual")" != "$credits"* ]]; then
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

# An individual plan with usage credits off: no credits row.
cat > "$tmp/no-credits.json" <<'JSON'
{"limits": [{"kind": "session", "percent": 35, "resets_at": null}],
 "spend": {"used": {"amount_minor": 0, "currency": "USD", "exponent": 2},
           "limit": null, "percent": 0, "enabled": false}}
JSON
actual=$(run "file://$tmp/no-credits.json")
[[ "$actual" == "Current session: 35% used. " ]] || { printf 'FAIL no credits\n%s\n' "$actual" >&2; exit 1; }

echo '{"limits": "not a list"}' > "$tmp/bad.json"
if actual=$(run "file://$tmp/bad.json"); then
  echo "FAIL bad response: exited 0" >&2
  exit 1
fi
[[ "$actual" == "Unexpected usage response" ]] || { echo "FAIL bad response: $actual" >&2; exit 1; }

echo "OK"
