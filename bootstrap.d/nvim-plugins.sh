#!/usr/bin/env bash
# Bring the installed Neovim plugins to the commits in lazy-lock.json and
# delete plugins that are no longer in the spec. lazy.nvim installs missing
# plugins at their locked commits on its own, but it never moves a plugin that
# is already installed, so a pulled lockfile has no effect without this.
#
# The restore fetches every plugin repo, so it runs only when the lockfile
# differs from the last one that restored cleanly.
set -euo pipefail

lock=nvim/.config/nvim/lazy-lock.json
command -v nvim >/dev/null || exit 0
command -v git >/dev/null || exit 0
[[ -f "$lock" ]] || exit 0

state_dir=${XDG_STATE_HOME:-$HOME/.local/state}/dotfiles
state=$state_dir/nvim-lazy-lock.sha
hash=$(git hash-object "$lock")
[[ -f "$state" && "$(cat "$state")" == "$hash" ]] && exit 0

# Every lazy.nvim operation, clean included, rewrites the lockfile from the
# installed commits. Restore must therefore run before clean, or clean would
# overwrite the pulled lockfile with the old commits first. The rewrite also
# serves as the check: lazy.nvim exits 0 even when a git step fails, but the
# lockfile then comes back with a different hash.
backup=$(mktemp)
trap 'rm -f "$backup"' EXIT
cp "$lock" "$backup"

echo "Restoring Neovim plugins to lazy-lock.json"
nvim --headless "+Lazy! restore" "+Lazy! clean" +qa
echo

if [[ "$(git hash-object "$lock")" != "$hash" ]]; then
  echo "Some Neovim plugins are not at their lazy-lock.json commits:" >&2
  diff "$backup" "$lock" | grep '^>' >&2 || true
  cp "$backup" "$lock"
  exit 1
fi

mkdir -p "$state_dir"
echo "$hash" >"$state"
