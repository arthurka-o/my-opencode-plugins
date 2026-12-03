#!/usr/bin/env bash
#
# install.sh — the deterministic half of installing the `fleet` plugin.
#
# Gates, backup, symlink, fleet.json. It does not touch your OpenCode config
# and it does not decide anything that depends on what you want: the
# permission matrix merge, the rules added to your `build` agent and
# subagent_depth belong to skills/fleet-install/SKILL.md, which asks first.
#
# Usage:
#   ./install.sh              # mechanical install, then print the handoff
#   ./install.sh --dry-run    # print the commands, change nothing
#
# There is no --uninstall. See "Removing it" in README.md.

set -euo pipefail

PLUGIN="fleet"
MIN_OPENCODE="2.4.4"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/opencode"
PLUGIN_DIR="$CONFIG_DIR/plugins"
TARGET="$PLUGIN_DIR/$PLUGIN"
FLEET_CONFIG="$CONFIG_DIR/fleet.json"
BACKUP_ROOT="$CONFIG_DIR/.install-backups"
SKILL="$HERE/skills/fleet-install/SKILL.md"

# The machine's own config, and the tracked example it falls back to.
FLEET_SRC="$HERE/config/fleet.json"
FLEET_EXAMPLE="$HERE/config/fleet.example.json"

say()  { printf '%s\n' "$*"; }
step() { printf '\n== %s\n' "$*"; }
warn() { printf 'warning: %s\n' "$*" >&2; }
die()  { printf 'error: %s\n' "$*" >&2; exit 1; }
run()  { if [ "$DRY_RUN" -eq 1 ]; then printf '  would run: %s\n' "$*"; else "$@"; fi; }
# Confirmation lines print on a real run only. In a dry run `run` has already
# printed the command, and saying it happened would be a lie.
ok()   { [ "$DRY_RUN" -eq 1 ] || printf '  %s\n' "$*"; }

DRY_RUN=0
for arg in "$@"; do
  case "$arg" in
    --dry-run)   DRY_RUN=1 ;;
    -h|--help)   sed -n '2,15p' "$0"; exit 0 ;;
    --uninstall) die "there is no --uninstall; see \"Removing it\" in README.md" ;;
    *)           die "unknown option: $arg" ;;
  esac
done

# have >= min, by version sort.
version_ge() { [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -n1)" = "$2" ]; }

BACKUP_DIR="$BACKUP_ROOT/$(date +%Y%m%d-%H%M%S)"

backup() {
  local target="$1"
  [ -e "$target" ] || return 0
  run mkdir -p "$BACKUP_DIR"
  run cp -a "$target" "$BACKUP_DIR/$(basename "$target")"
  ok "backed up $target"
}

step "Checking prerequisites"
command -v opencode >/dev/null || die "opencode is not on PATH"
OPENCODE_RAW="$(opencode --version 2>/dev/null || echo unknown)"
say "  opencode: $OPENCODE_RAW"
OPENCODE_VERSION="$(printf '%s' "$OPENCODE_RAW" | sed -n 's/^opencode v\{0,1\}\([0-9][0-9.]*\).*$/\1/p' | head -n1)"

if [ -z "$OPENCODE_VERSION" ]; then
  die "could not read an OpenCode version from '$OPENCODE_RAW'"
fi
if ! version_ge "$OPENCODE_VERSION" "$MIN_OPENCODE"; then
  warn "this plugin needs OpenCode $MIN_OPENCODE or newer; this machine has $OPENCODE_VERSION"
  warn "it uses ctx.session.wait, ctx.session.get, ctx.session.synthetic, the"
  warn "experimental.idle session hook, ctx.agent.transform and ctx.agent.reload."
  warn "on an older OpenCode it installs cleanly and then does nothing useful."
  die "refusing to install"
fi

step "Backing up the global config"
for cfg in "$CONFIG_DIR/opencode.json" "$CONFIG_DIR/opencode.jsonc"; do
  [ -f "$cfg" ] && backup "$cfg"
done
if [ "$DRY_RUN" -eq 0 ] && [ ! -d "$BACKUP_DIR" ]; then
  say "  no global config file to back up"
fi

step "Installing the plugin into $PLUGIN_DIR"
run mkdir -p "$PLUGIN_DIR"
if [ -L "$TARGET" ] && [ "$(readlink -f "$TARGET")" = "$(readlink -f "$HERE")" ]; then
  say "  already linked, ok"
elif [ -e "$TARGET" ]; then
  backup "$TARGET"
  run rm -rf "$TARGET"
  run ln -s "$HERE" "$TARGET"
  ok "linked $TARGET -> $HERE (replaced what was there)"
else
  run ln -s "$HERE" "$TARGET"
  ok "linked $TARGET -> $HERE"
fi

# An older copy elsewhere would be discovered a second time, and the two
# copies would fight over the same tool name and agent transforms.
for stale in "$HOME/.opencode/plugins/$PLUGIN.js" "$HOME/.opencode/plugins/$PLUGIN"; do
  if [ -e "$stale" ] || [ -L "$stale" ]; then
    if [ -L "$stale" ] && [ "$(readlink -f "$stale")" = "$(readlink -f "$HERE")" ]; then
      continue
    fi
    backup "$stale"
    run rm -rf "$stale"
    ok "removed $stale (it would load a second time alongside this one)"
  fi
done

step "Installing fleet.json"
# The live config is written once, when the machine has none, and then left
# alone: the plugin reads and watches that file, so it is the one a person
# edits, and an install that overwrote it would throw those edits away.
if [ ! -f "$FLEET_SRC" ]; then
  FLEET_SRC="$FLEET_EXAMPLE"
  say "  using the tracked example (no config/fleet.json in this folder)"
fi

if [ -f "$FLEET_CONFIG" ]; then
  if cmp -s "$FLEET_CONFIG" "$FLEET_SRC"; then
    say "  $FLEET_CONFIG already matches this folder's config; left as it is"
  else
    say "  $FLEET_CONFIG exists and differs from this folder's config."
    say "  Left as it is: it is the live config, and the plugin watches it."
    say "  To take this folder's config instead:"
    say "    cp $FLEET_SRC $FLEET_CONFIG"
  fi
else
  run cp "$FLEET_SRC" "$FLEET_CONFIG"
  ok "wrote $FLEET_CONFIG"
fi

step "Done — mechanical part only"
say ""
say "  Your OpenCode config was not touched. Still to do, and it needs a decision:"
say "    - the permission matrix merged into your global config"
say "    - two subagent deny rules appended to your build agent"
say "    - experimental.subagent_depth = 2"
say "    - MCP tool denies for the fleet's workers"
say "    - proof that the fleet's hooks actually fire"
say ""
say "  Next: read $SKILL"
say ""
say "  Nothing was recorded anywhere. To remove this plugin later, read this"
say "  script and the skill to see what an install changes, then undo it step by"
say "  step. See \"Removing it\" in README.md."
