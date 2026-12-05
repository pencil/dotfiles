#!/usr/bin/env bash
# Builds scarlett-mic (see scarlett-mic.swift for what it does and why) and
# keeps it running as a launchd agent.
set -euo pipefail
. bootstrap.d/menubar-agent.bash
install_menubar_agent scarlett-mic -framework CoreAudio -framework AppKit
