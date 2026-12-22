#!/usr/bin/env bash
# Checks ai-usage against claude-fixture.json and codex-fixture.json, with no
# network, no keychain and no Codex process:
#   bash bootstrap.d/ai-usage/test.sh
# Not executable, so ./dotfiles does not run it as a setup step. The expected
# reset times assume an English (US) locale; TZ is pinned to UTC.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

xcrun swiftc -framework AppKit -o "$tmp/ai-usage" "$here/ai-usage.swift"

# Foundation puts a narrow no-break space (U+202F) before AM/PM.
nnbsp=$(printf '\342\200\257')
# run <claude|codex> <url>: the limits of that tool, without the header line.
run() {
  local out status=0
  out=$(CLAUDE_USAGE_URL=$2 CODEX_USAGE_URL=$2 TZ=UTC "$tmp/ai-usage" --print "$1") || status=$?
  out=${out//$nnbsp/ }
  printf '%s\n' "${out#*$'\n'}"
  return "$status"
}

expected="Current session: 40% used. Resets Jan 1
This week: 86% used. Resets Jan 6
Fable: 37% used. Resets Jan 6"
# Credits reset on the 1st of next month, so their line depends on today.
credits="Usage credits: 4% used. \$303.73 of \$7,000.00 spent · Resets "
actual=$(run claude "file://$here/claude-fixture.json")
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
actual=$(run claude "file://$tmp/pace.json")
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
actual=$(run claude "file://$tmp/no-credits.json")
[[ "$actual" == "Current session: 35% used. " ]] || { printf 'FAIL no credits\n%s\n' "$actual" >&2; exit 1; }

echo '{"limits": "not a list"}' > "$tmp/bad.json"
if actual=$(run claude "file://$tmp/bad.json"); then
  echo "FAIL bad response: exited 0" >&2
  exit 1
fi
[[ "$actual" == "Unexpected usage response" ]] || { echo "FAIL bad response: $actual" >&2; exit 1; }

# Codex: the plan-wide limit first, each window a row, model limits after.
expected="Current session: 12% used. Resets Jan 1
This week: 64% used. Resets Jan 6
Credits: 1,250 credits
GPT-6.2 Sol · This week: 5% used. Resets Jan 6"
actual=$(run codex "file://$here/codex-fixture.json")
[[ "$actual" == "$expected" ]] || { printf 'FAIL codex\n--- expected\n%s\n--- actual\n%s\n' "$expected" "$actual" >&2; exit 1; }

# Codex gives the window length: 10 % with 1 of 5 hours left ends at 12 %.
cat > "$tmp/codex-pace.json" <<JSON
{"rateLimits": {"primary": {"usedPercent": 10, "windowDurationMins": 300, "resetsAt": $(( $(date +%s) + 3600 ))}}}
JSON
actual=$(run codex "file://$tmp/codex-pace.json")
[[ "$actual" == *"At this pace 12% used at reset" ]] || { printf 'FAIL codex pace\n%s\n' "$actual" >&2; exit 1; }

# Credits off: no credits row.
cat > "$tmp/codex-no-credits.json" <<'JSON'
{"rateLimits": {"primary": {"usedPercent": 3, "windowDurationMins": 10080, "resetsAt": null},
  "credits": {"hasCredits": false, "unlimited": false, "balance": "0"}}}
JSON
actual=$(run codex "file://$tmp/codex-no-credits.json")
[[ "$actual" == "This week: 3% used. " ]] || { printf 'FAIL codex no credits\n%s\n' "$actual" >&2; exit 1; }

echo "OK"
