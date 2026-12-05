# Shared by the menu bar app steps under bootstrap.d/<name>/. Sourced, not
# run: it is not executable, so ./dotfiles skips it.
#
# install_menubar_agent <name> [swiftc args...]
#
# Builds bootstrap.d/<name>/<name>.swift into ~/.local/bin/<name> and keeps it
# running as the launchd agent com.local.<name>. The plist is rendered here
# rather than stowed, because launchd expands neither ~ nor $HOME.
#
# Does nothing on Linux and on Macs without a Swift toolchain (Xcode or Command
# Line Tools). Rebuilds only when the source is newer than the binary, and
# restarts the agent only when the binary or the plist changed.
install_menubar_agent() {
  [[ "$(uname -s)" == "Darwin" ]] || return 0
  xcrun -f swiftc >/dev/null 2>&1 || return 0

  local name=$1
  shift
  local src=bootstrap.d/$name/$name.swift
  local label=com.local.$name
  local bin=$HOME/.local/bin/$name
  local plist=$HOME/Library/LaunchAgents/$label.plist
  local domain=gui/$UID
  local log=$HOME/Library/Logs/$name.log

  mkdir -p "$HOME/.local/bin" "$HOME/Library/LaunchAgents" "$HOME/Library/Logs"

  local binChanged=0
  if [[ ! -x "$bin" || "$src" -nt "$bin" ]]; then
    # Build beside the target and move into place so a running agent keeps its
    # old inode until it is restarted below.
    xcrun swiftc -O "$@" -o "$bin.tmp" "$src"
    # macOS ties privacy permissions (such as the microphone) to the code
    # signature. An ad-hoc signature changes with every build, so each rebuild
    # would ask again; a development certificate keeps one identity across
    # rebuilds. Without one, stay ad-hoc.
    local identity
    identity=$(security find-identity -v -p codesigning 2>/dev/null | awk '/"Apple Development:/ {print $2; exit}')
    codesign --force --identifier "$label" --sign "${identity:--}" "$bin.tmp" 2>/dev/null ||
      codesign --force --identifier "$label" --sign - "$bin.tmp"
    mv -f "$bin.tmp" "$bin"
    echo "Built $bin"
    binChanged=1
  fi

  local plistChanged=0 rendered
  rendered=$(cat <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>$label</string>
  <key>ProgramArguments</key>
  <array>
    <string>$bin</string>
  </array>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <true/>
  <key>ProcessType</key>
  <string>Interactive</string>
  <key>StandardOutPath</key>
  <string>$log</string>
  <key>StandardErrorPath</key>
  <string>$log</string>
</dict>
</plist>
EOF
)
  if [[ ! -f "$plist" || "$rendered" != "$(cat "$plist")" ]]; then
    printf '%s\n' "$rendered" > "$plist"
    echo "Wrote $plist"
    plistChanged=1
  fi

  if ! launchctl print "$domain/$label" >/dev/null 2>&1; then
    _bootstrap_menubar_agent "$domain" "$label" "$plist" && echo "Loaded $label"
  elif (( plistChanged )); then
    # The service definition changed, so it must be replaced.
    launchctl bootout "$domain/$label" 2>/dev/null || true
    _bootstrap_menubar_agent "$domain" "$label" "$plist" && echo "Reloaded $label"
  elif (( binChanged )); then
    # Only the binary changed. kickstart relaunches the program from disk in
    # place, with none of the bootout/bootstrap teardown race.
    launchctl kickstart -k "$domain/$label"
    echo "Restarted $label"
  fi
}

# Bootstrap a fresh instance. bootout is asynchronous, so wait for any prior
# instance to leave the domain first; even then bootstrap can briefly return
# EIO (5) during teardown, so retry. Without this the agent ends up unloaded.
_bootstrap_menubar_agent() {
  local domain=$1 label=$2 plist=$3
  for _ in $(seq 1 50); do
    launchctl print "$domain/$label" >/dev/null 2>&1 || break
    sleep 0.1
  done
  for _ in $(seq 1 25); do
    launchctl bootstrap "$domain" "$plist" 2>/dev/null && return 0
    sleep 0.2
  done
  echo "Failed to load $label" >&2
  return 1
}
