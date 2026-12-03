#!/usr/bin/env bash
#
# install.sh — install the `inkling` TUI plugin on this machine.
#
# Self-contained: this script only reads files inside its own folder, so it
# works whether the whole repository is cloned or just this plugin directory
# was copied somewhere.
#
# Usage:
#   ./install.sh              # install
#   ./install.sh --dry-run    # print what would happen, change nothing
#   ./install.sh --uninstall  # remove what this script installed
#
# What it installs:
#   ~/.config/opencode/plugins/inkling   the plugin (symlink)
#   the plugin entry in ~/.config/opencode/cli.json
#   the systemd unit and the ink-on / ink-off scripts

set -euo pipefail

PLUGIN="inkling"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/opencode"
PLUGIN_DIR="$CONFIG_DIR/plugins"
TARGET="$PLUGIN_DIR/$PLUGIN"
CLI_JSON="$CONFIG_DIR/cli.json"
SYSTEMD_DIR="$HOME/.config/systemd/user"
BIN_DIR="${INKLING_BIN_DIR:-$HOME/bin}"

DRY_RUN=0
UNINSTALL=0
for arg in "$@"; do
  case "$arg" in
    --dry-run)   DRY_RUN=1 ;;
    --uninstall) UNINSTALL=1 ;;
    -h|--help)   sed -n '2,19p' "$0"; exit 0 ;;
    *) echo "unknown option: $arg" >&2; exit 2 ;;
  esac
done

say()  { printf '%s\n' "$*"; }
step() { printf '\n== %s\n' "$*"; }
warn() { printf 'warning: %s\n' "$*" >&2; }
die()  { printf 'error: %s\n' "$*" >&2; exit 1; }
run()  { if [ "$DRY_RUN" -eq 1 ]; then printf '  would run: %s\n' "$*"; else "$@"; fi; }

BACKUP_DIR=""
backup() {
  local target="$1"
  [ -e "$target" ] || return 0
  if [ -z "$BACKUP_DIR" ]; then
    BACKUP_DIR="$CONFIG_DIR/.fleet-backups/$(date +%Y%m%d-%H%M%S)"
    run mkdir -p "$BACKUP_DIR"
  fi
  run cp -a "$target" "$BACKUP_DIR/$(basename "$target")"
  say "  backed up $target"
}

if [ "$UNINSTALL" -eq 1 ]; then
  step "Removing $PLUGIN"
  if [ -L "$TARGET" ]; then
    run rm "$TARGET"
    say "  removed symlink $TARGET"
  elif [ -e "$TARGET" ]; then
    warn "$TARGET is not a symlink; leaving it alone"
  fi
  say "  The cli.json entry was left in place; remove it by hand if needed."
  exit 0
fi

step "Checking prerequisites"
command -v opencode >/dev/null || die "opencode is not on PATH"
say "  opencode: $(opencode --version 2>/dev/null || echo unknown)"

step "Installing the plugin into $PLUGIN_DIR"
run mkdir -p "$PLUGIN_DIR"
if [ -L "$TARGET" ] && [ "$(readlink -f "$TARGET")" = "$(readlink -f "$HERE")" ]; then
  say "  already linked, ok"
elif [ -e "$TARGET" ]; then
  backup "$TARGET"
  run rm -rf "$TARGET"
  run ln -s "$HERE" "$TARGET"
  say "  linked $TARGET -> $HERE"
else
  run ln -s "$HERE" "$TARGET"
  say "  linked $TARGET -> $HERE"
fi

step "Registering the plugin in $CLI_JSON"
# A package with only a TUI part belongs in cli.json, not opencode.jsonc.
if [ -f "$CLI_JSON" ]; then
  if [ "$DRY_RUN" -eq 1 ]; then
    say "  would add the inkling entry to $CLI_JSON"
  else
    backup "$CLI_JSON"
    python3 - "$CLI_JSON" "$TARGET" <<'PY'
import json, sys

path, package = sys.argv[1], sys.argv[2]
with open(path) as fh:
    cfg = json.load(fh)

entries = cfg.get("plugins", [])
if not isinstance(entries, list):
    entries = []

existing = {e.get("package") if isinstance(e, dict) else e for e in entries}
if package not in existing:
    entries.append({"package": package})

cfg["plugins"] = entries
with open(path, "w") as fh:
    json.dump(cfg, fh, indent=2)
    fh.write("\n")
print(f"  {path} now lists {len(entries)} plugin(s)")
PY
  fi
else
  say "  $CLI_JSON does not exist. Create it with:"
  say "    {\"plugins\": [{\"package\": \"$TARGET\"}]}"
fi

step "Installing the systemd unit"
if [ -d "$SYSTEMD_DIR" ]; then
  # Never overwrite a working unit with the template's placeholders. An
  # existing unit already has the right paths for this machine.
  if [ -f "$SYSTEMD_DIR/inkling.service" ] && ! grep -q "__LLAMA_SERVER__" "$SYSTEMD_DIR/inkling.service"; then
    say "  $SYSTEMD_DIR/inkling.service already exists with real paths; leaving it alone"
  else
    backup "$SYSTEMD_DIR/inkling.service"
    if [ "$DRY_RUN" -eq 1 ]; then
      say "  would install inkling.service (paths substituted)"
    else
      LLAMA="${INKLING_LLAMA_SERVER:-__LLAMA_SERVER__}"
      MODEL="${INKLING_MODEL:-__MODEL__}"
      DRAFT="${INKLING_MODEL_DRAFT:-__MODEL_DRAFT__}"
      sed -e "s|__LLAMA_SERVER__|$LLAMA|" \
          -e "s|__MODEL_DRAFT__|$DRAFT|" \
          -e "s|__MODEL__|$MODEL|" \
          "$HERE/system/inkling.service" > "$SYSTEMD_DIR/inkling.service"
      say "  installed $SYSTEMD_DIR/inkling.service"
      if [ "$LLAMA" = "__LLAMA_SERVER__" ]; then
        say "    NOTE: the model paths are still placeholders."
        say "    Set INKLING_LLAMA_SERVER, INKLING_MODEL and INKLING_MODEL_DRAFT,"
        say "    or edit $SYSTEMD_DIR/inkling.service by hand."
      fi
    fi
  fi
  run systemctl --user daemon-reload || warn "could not reload systemd user units"
  say "  reloaded systemd user units. The service is not started."
else
  warn "$SYSTEMD_DIR does not exist; no systemd unit was installed"
  warn "/ink-on and /ink-off will fail until the service exists"
fi

step "Installing the ink-on and ink-off scripts"
run mkdir -p "$BIN_DIR"
for script in ink-on ink-off; do
  if [ -e "$BIN_DIR/$script" ] && ! [ -L "$BIN_DIR/$script" ]; then
    backup "$BIN_DIR/$script"
  fi
  run cp "$HERE/scripts/$script" "$BIN_DIR/$script"
  run chmod +x "$BIN_DIR/$script"
  say "  installed $BIN_DIR/$script"
done

step "Done"
say "  The TUI commands /ink-on and /ink-off appear in the interactive terminal."
say "  They do not appear in 'opencode run'; TUI plugins only load in the terminal."
