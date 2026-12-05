#!/usr/bin/env bash
# Builds claude-usage (see claude-usage.swift for what it does and why) and
# keeps it running as a launchd agent.
set -euo pipefail
. bootstrap.d/menubar-agent.bash
install_menubar_agent claude-usage -framework AppKit
