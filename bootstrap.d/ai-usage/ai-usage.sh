#!/usr/bin/env bash
# Builds ai-usage (see ai-usage.swift for what it does and why) and keeps it
# running as a launchd agent.
set -euo pipefail
. bootstrap.d/menubar-agent.bash

# Machines set up before the agent covered Codex run it as claude-usage. Remove
# that agent so the menu bar does not show both.
legacy=$HOME/Library/LaunchAgents/com.local.claude-usage.plist
if [[ -f "$legacy" ]]; then
  launchctl bootout "gui/$UID/com.local.claude-usage" 2>/dev/null || true
  rm -f "$legacy" "$HOME/.local/bin/claude-usage" \
    "$HOME/Library/Caches/claude-usage.json" "$HOME/Library/Logs/claude-usage.log"
  echo "Removed com.local.claude-usage"
fi

install_menubar_agent ai-usage -framework AppKit
