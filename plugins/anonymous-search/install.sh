#!/usr/bin/env bash
#
# install.sh — the deterministic half of installing `anonymous-search`.
#
# Gates, backup, symlink, the SearXNG quadlet unit, a settings file with a
# generated secret_key. It does not start the container and it does not touch
# your OpenCode config — in particular it does not disable any search
# provider. That is a privacy trade, so skills/anonymous-search-install/SKILL.md
# explains it and asks.
#
# Usage:
#   ./install.sh              # mechanical install, then print the handoff
#   ./install.sh --dry-run    # print the commands, change nothing
#
# Environment:
#   SEARXNG_URL   base URL of the SearXNG instance (default http://127.0.0.1:8080)
#                 a non-default value means an instance already runs somewhere
#                 else, so no container unit is installed
#
# There is no --uninstall. See "Removing it" in README.md.

set -euo pipefail

PLUGIN="anonymous-search"
MIN_OPENCODE="2.4.4"
DEFAULT_URL="http://127.0.0.1:8080"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/opencode"
PLUGIN_DIR="$CONFIG_DIR/plugins"
TARGET="$PLUGIN_DIR/$PLUGIN"
BACKUP_ROOT="$CONFIG_DIR/.install-backups"
CONTAINER_DIR="$HOME/.config/containers/systemd"
SEARXNG_CONFIG_DIR="$HOME/.config/containers/searxng/config"
SKILL="$HERE/skills/anonymous-search-install/SKILL.md"

SEARXNG_URL="${SEARXNG_URL:-$DEFAULT_URL}"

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
    -h|--help)   sed -n '2,20p' "$0"; exit 0 ;;
    --uninstall) die "there is no --uninstall; see \"Removing it\" in README.md" ;;
    *)           die "unknown option: $arg" ;;
  esac
done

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
  die "refusing to install"
fi

WANT_UNIT=1
if [ "$SEARXNG_URL" != "$DEFAULT_URL" ]; then
  say "  SEARXNG_URL is $SEARXNG_URL, so an instance is expected to already exist"
  say "  no container unit will be installed"
  WANT_UNIT=0
fi

if [ "$WANT_UNIT" -eq 1 ]; then
  command -v podman >/dev/null || die "podman is not on PATH; the quadlet unit needs rootless podman"
  say "  podman: $(podman --version 2>/dev/null || echo unknown)"

  ls /usr/lib/systemd/user-generators/ 2>/dev/null | grep -qi -e podman -e quadlet \
    || die "no podman/quadlet user generator under /usr/lib/systemd/user-generators/"
  say "  quadlet generator: present"

  systemctl --user is-system-running >/dev/null 2>&1 \
    || die "no usable systemd user session: 'systemctl --user is-system-running' failed"
  say "  systemd user session: $(systemctl --user is-system-running 2>/dev/null)"

  if command -v ss >/dev/null && ss -ltn 2>/dev/null | grep -q '127.0.0.1:8080\|:8080 '; then
    die "something is already listening on port 8080, and the container publishes 127.0.0.1:8080"
  fi
  say "  port 8080: free"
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

# An older flat file of the same name would load the plugin twice.
legacy="$PLUGIN_DIR/$PLUGIN.js"
if [ -f "$legacy" ] && [ ! -L "$legacy" ]; then
  backup "$legacy"
  run rm "$legacy"
  ok "removed legacy $legacy"
fi

if [ "$WANT_UNIT" -eq 1 ]; then
  step "Installing the SearXNG container unit"
  run mkdir -p "$CONTAINER_DIR"
  backup "$CONTAINER_DIR/searxng.container"
  run cp "$HERE/system/searxng.container" "$CONTAINER_DIR/searxng.container"
  ok "installed $CONTAINER_DIR/searxng.container"
  run systemctl --user daemon-reload || warn "could not reload systemd user units"
  say "  reloaded systemd user units. The container is not started."
fi

step "Installing the SearXNG settings"
if [ -f "$SEARXNG_CONFIG_DIR/settings.yml" ]; then
  say "  $SEARXNG_CONFIG_DIR/settings.yml exists; leaving it alone"
else
  run mkdir -p "$SEARXNG_CONFIG_DIR"
  if [ "$DRY_RUN" -eq 1 ]; then
    say "  would write $SEARXNG_CONFIG_DIR/settings.yml with a generated secret_key"
  else
    SECRET="$(openssl rand -hex 32 2>/dev/null || od -An -tx1 -N32 /dev/urandom | tr -d ' \n')"
    sed "s|<GENERATE-A-RANDOM-HEX-STRING>|$SECRET|" \
      "$HERE/config/searxng-settings.yml" > "$SEARXNG_CONFIG_DIR/settings.yml"
    ok "wrote $SEARXNG_CONFIG_DIR/settings.yml with a generated secret_key"
  fi
fi

step "Done — mechanical part only"
say ""
say "  Nothing was started and your OpenCode config was not touched. In"
say "  particular no search provider was disabled."
say ""
say "  Still to do, and it needs a decision:"
if [ "$WANT_UNIT" -eq 1 ]; then
say "    - start the container: systemctl --user start searxng"
say "      (first start pulls docker.io/searxng/searxng:latest)"
fi
say "    - prove the provider answers before anything else changes"
say "    - whether to disable Exa, Tavily, Firecrawl, Parallel and TinyFish:"
say "      no third-party API sees your queries, and you lose every other"
say "      search provider. Your call, not this script's."
say ""
say "  Next: read $SKILL"
say ""
say "  Nothing was recorded anywhere. To remove this plugin later, read this"
say "  script and the skill to see what an install changes, then undo it step by"
say "  step. See \"Removing it\" in README.md."
