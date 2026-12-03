#!/usr/bin/env bash
#
# install.sh — install the `anonymous-search` plugin on this machine.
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
#   ~/.config/opencode/plugins/anonymous-search   the plugin (symlink)
#   the websearch provider disable list, so search queries stay local
#   the SearXNG container unit and settings, with a generated secret_key

set -euo pipefail

PLUGIN="anonymous-search"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/opencode"
PLUGIN_DIR="$CONFIG_DIR/plugins"
TARGET="$PLUGIN_DIR/$PLUGIN"
CONTAINER_DIR="$HOME/.config/containers/systemd"
SEARXNG_CONFIG_DIR="$HOME/.config/containers/searxng/config"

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
  say "  The provider disable list and the SearXNG unit were left in place."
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

# An older flat file of the same name would load the plugin twice.
legacy="$PLUGIN_DIR/$PLUGIN.js"
if [ -f "$legacy" ] && [ ! -L "$legacy" ]; then
  backup "$legacy"
  run rm "$legacy"
  say "  removed legacy $legacy"
fi

step "Disabling the third-party websearch providers"
# This is the half of the privacy guarantee that is easy to forget. Without
# it OpenCode can fall back to Exa or Tavily and send the query to a third
# party.
#
# The list goes into every global config file that exists. When both
# opencode.json and opencode.jsonc are present, OpenCode merges them and
# appends their plugin arrays, so writing into both is safe and keeps the
# guarantee whichever file a later edit touches.
TARGETS=()
if [ -f "$CONFIG_DIR/opencode.json" ]; then TARGETS+=("$CONFIG_DIR/opencode.json"); fi
if [ -f "$CONFIG_DIR/opencode.jsonc" ]; then TARGETS+=("$CONFIG_DIR/opencode.jsonc"); fi

if [ ${#TARGETS[@]} -eq 0 ]; then
  warn "No global config file found. Add this by hand to make the search local:"
  warn '  "plugins": ['
  warn '    "-opencode.websearch.exa",'
  warn '    "-opencode.websearch.tavily",'
  warn '    "-opencode.websearch.firecrawl",'
  warn '    "-opencode.websearch.parallel",'
  warn '    "-opencode.websearch.tinyfish"'
  warn '  ]'
elif [ "$DRY_RUN" -eq 1 ]; then
  say "  would add the provider disable list to: ${TARGETS[*]}"
else
  for target_config in "${TARGETS[@]}"; do
    backup "$target_config"
    python3 - "$target_config" <<'PY'
import json, re, sys

path = sys.argv[1]
with open(path) as fh:
    text = fh.read()
stripped = re.sub(r"(?m)^\s*//.*$", "", text)
stripped = re.sub(r",(\s*[}\]])", r"\1", stripped)
cfg = json.loads(stripped)

DISABLE = [
    "-opencode.websearch.exa",
    "-opencode.websearch.tavily",
    "-opencode.websearch.firecrawl",
    "-opencode.websearch.parallel",
    "-opencode.websearch.tinyfish",
]

plugins = cfg.get("plugins", [])
if not isinstance(plugins, list):
    plugins = []
for entry in DISABLE:
    if entry not in plugins:
        plugins.append(entry)
cfg["plugins"] = plugins

with open(path, "w") as fh:
    json.dump(cfg, fh, indent=2)
    fh.write("\n")
print(f"  {path} now disables {len(DISABLE)} built-in providers")
PY
  done
  if [ ${#TARGETS[@]} -gt 1 ]; then
    say "  Both global config files were updated, so the guarantee holds"
    say "  whichever one OpenCode reads."
  fi
fi

step "Installing the SearXNG container unit"
if [ -d "$CONTAINER_DIR" ]; then
  backup "$CONTAINER_DIR/searxng.container"
  run cp "$HERE/system/searxng.container" "$CONTAINER_DIR/searxng.container"
  say "  installed $CONTAINER_DIR/searxng.container"
  run systemctl --user daemon-reload || warn "could not reload systemd user units"
  say "  reloaded systemd user units. The container is not started."
  say "  Start it with: systemctl --user start searxng"
else
  warn "$CONTAINER_DIR does not exist; no container unit was installed"
  warn "websearch will fail until SearXNG is running on http://127.0.0.1:8080"
fi

step "Installing the SearXNG settings"
if [ -f "$SEARXNG_CONFIG_DIR/settings.yml" ]; then
  say "  $SEARXNG_CONFIG_DIR/settings.yml exists; leaving it alone"
elif [ "$DRY_RUN" -eq 1 ]; then
  say "  would write $SEARXNG_CONFIG_DIR/settings.yml with a generated secret_key"
else
  mkdir -p "$SEARXNG_CONFIG_DIR"
  SECRET="$(openssl rand -hex 32 2>/dev/null || od -An -tx1 -N32 /dev/urandom | tr -d ' \n')"
  sed "s|<GENERATE-A-RANDOM-HEX-STRING>|$SECRET|" \
    "$HERE/config/searxng-settings.yml" > "$SEARXNG_CONFIG_DIR/settings.yml"
  say "  wrote $SEARXNG_CONFIG_DIR/settings.yml with a generated secret_key"
fi

step "Done"
say "  No restart needed. OpenCode reloads the plugin by itself."
say "  Check: opencode api post /api/websearch --data '{\"query\":\"test\",\"providerID\":\"searxng\"}'"
say "  And:   opencode api post /api/websearch --data '{\"query\":\"test\",\"providerID\":\"exa\"}'"
say "         (that one must fail, or queries are leaving the machine)"
