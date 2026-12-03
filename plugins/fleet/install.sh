#!/usr/bin/env bash
#
# install.sh — install the `fleet` plugin on this machine.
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
#   ~/.config/opencode/plugins/fleet        the plugin (symlink to this folder)
#   ~/.config/opencode/fleet.json          fleet sizing, models, timeouts
#   the permission matrix + subagent_depth, merged into your global config

set -euo pipefail

PLUGIN="fleet"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/opencode"
PLUGIN_DIR="$CONFIG_DIR/plugins"
TARGET="$PLUGIN_DIR/$PLUGIN"
FLEET_CONFIG="$CONFIG_DIR/fleet.json"
MAIN_CONFIG="$CONFIG_DIR/opencode.jsonc"

# The machine's own config, and the tracked example it falls back to.
FLEET_SRC="$HERE/config/fleet.json"
FLEET_EXAMPLE="$HERE/config/fleet.example.json"

DRY_RUN=0
UNINSTALL=0
for arg in "$@"; do
  case "$arg" in
    --dry-run)   DRY_RUN=1 ;;
    --uninstall) UNINSTALL=1 ;;
    -h|--help)   sed -n '2,17p' "$0"; exit 0 ;;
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

# The MCP servers this machine has, one per line.
#
# Read from the global config files rather than from `opencode mcp list`:
# that command is scoped to the directory it runs in and only reports the
# servers it has already connected, so it answers differently depending on
# where the installer is run from.
#
# Both layouts are handled: V2 puts them under mcp.servers, V1 put them
# directly under mcp.
mcp_server_names() {
  python3 - "$CONFIG_DIR/opencode.json" "$CONFIG_DIR/opencode.jsonc" <<'PY'
import json, os, re, sys

names = []

for path in sys.argv[1:]:
    if not os.path.exists(path):
        continue
    try:
        with open(path) as fh:
            text = fh.read()
        text = re.sub(r"(?m)^\s*//.*$", "", text)
        text = re.sub(r",(\s*[}\]])", r"\1", text)
        cfg = json.loads(text)
    except Exception:
        continue

    mcp = cfg.get("mcp")
    if not isinstance(mcp, dict):
        continue

    servers = mcp.get("servers")
    if isinstance(servers, dict):
        for name in servers:
            if name not in names:
                names.append(name)

    # V1 layout: server names directly under mcp.
    for name, value in mcp.items():
        if name == "servers":
            continue
        if isinstance(value, dict) and name not in names:
            names.append(name)

print(" ".join(names))
PY
}

if [ "$UNINSTALL" -eq 1 ]; then
  step "Removing $PLUGIN"
  if [ -L "$TARGET" ]; then
    run rm "$TARGET"
    say "  removed symlink $TARGET"
  elif [ -e "$TARGET" ]; then
    warn "$TARGET is not a symlink; leaving it alone"
  fi

  # The permission matrix defines the fleet agents. Left behind, they stay
  # registered with no model and no prompt, which looks like a working agent
  # that silently does nothing.
  step "Removing the fleet agent definitions"
  # Both global config files are visited: they are merged, not shadowed, so a
  # matrix left in either one still registers the agents.
  for target_config in "$CONFIG_DIR/opencode.json" "$CONFIG_DIR/opencode.jsonc"; do
    [ -f "$target_config" ] || continue
    if [ "$DRY_RUN" -eq 1 ]; then
      say "  would remove the fleet agents from $target_config"
      continue
    fi
    backup "$target_config"
    python3 - "$target_config" "$HERE/config/permission-matrix.json" <<'PY'
import json, re, sys

path, fragment = sys.argv[1], sys.argv[2]


def load(path):
    with open(path) as fh:
        text = fh.read()
    text = re.sub(r"(?m)^\s*//.*$", "", text)
    text = re.sub(r",(\s*[}\]])", r"\1", text)
    return json.loads(text)


cfg = load(path)
frag = load(fragment)

removed = []
agents = cfg.get("agents")
if isinstance(agents, dict):
    # The fleet's own agents go entirely.
    for name in ("orchestrator", "builder", "reviewer"):
        if name in agents:
            del agents[name]
            removed.append(name)

    # "build" is the user's agent. The matrix only added rules to it, so
    # only those rules are taken back out. The old version deleted the
    # whole agent, which threw away whatever the user had configured.
    build = agents.get("build")
    if isinstance(build, dict):
        matrix_rules = (frag.get("agents", {}).get("build") or {}).get("permissions") or []
        perms = build.get("permissions") or []
        kept = [rule for rule in perms if rule not in matrix_rules]
        if len(kept) != len(perms):
            removed.append("build: " + str(len(perms) - len(kept)) + " fleet rule(s)")
        if kept:
            build["permissions"] = kept
        else:
            del build["permissions"]
        # If nothing is left of it, it was never the user's to begin with.
        if not build:
            del agents["build"]
            removed.append("build")

    if not agents:
        del cfg["agents"]

# subagent_depth only exists for the fleet. Leaving it at 2 lets the main
# session spawn subagents of its own, which was never intended. It is only
# removed when it still holds the matrix's value: if the machine set it to
# something else, that was the machine's choice.
experimental = cfg.get("experimental")
if isinstance(experimental, dict) and experimental.get("subagent_depth") == 2:
    del experimental["subagent_depth"]
    removed.append("subagent_depth")
    if not experimental:
        del cfg["experimental"]

with open(path, "w") as fh:
    json.dump(cfg, fh, indent=2)
    fh.write("\n")
print(f"  {path}: removed {', '.join(removed) if removed else 'nothing'}")
PY
  done

  say "  $FLEET_CONFIG was left in place."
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

# An older copy elsewhere would be discovered a second time, and the two
# copies would fight over the same tool name and agent transforms.
for stale in "$HOME/.opencode/plugins/$PLUGIN.js" "$HOME/.opencode/plugins/$PLUGIN"; do
  if [ -e "$stale" ] || [ -L "$stale" ]; then
    if [ -L "$stale" ] && [ "$(readlink -f "$stale")" = "$(readlink -f "$HERE")" ]; then
      continue
    fi
    backup "$stale"
    run rm -rf "$stale"
    say "  removed $stale (it would load a second time alongside this one)"
  fi
done

step "Installing fleet.json"
# Where the config comes from:
#
#   config/fleet.json         the machine's own copy. Not tracked by git,
#                             because it names the models this machine can
#                             actually afford.
#   config/fleet.example.json the tracked example. A fresh clone has only
#                             this one.
#
# The live config is ~/.config/opencode/fleet.json. It is written once, when
# the machine has none, and then left alone: the plugin reads and watches
# that file, so it is the one a person edits, and an install that overwrote
# it would throw those edits away.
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
  say "  wrote $FLEET_CONFIG"
fi

step "Installing the permission matrix"
# Merged into the existing config rather than replacing it: the file also
# holds the user's own permissions, MCP servers, providers and agents.
#
# When both opencode.json and opencode.jsonc exist, OpenCode merges them:
# objects merge key by key, arrays are appended, and for a scalar the .jsonc
# wins. Both files are updated so the matrix applies the same way whichever
# one a future edit lands in.
TARGETS=()
if [ -f "$CONFIG_DIR/opencode.json" ]; then TARGETS+=("$CONFIG_DIR/opencode.json"); fi
if [ -f "$CONFIG_DIR/opencode.jsonc" ]; then TARGETS+=("$CONFIG_DIR/opencode.jsonc"); fi

# MCP tool denies.
#
# OpenCode exposes an MCP server's tools under the normalised name
# `<server>_<tool>`, and a permission action can match that with a
# wildcard: { "action": "playwright_*", "effect": "deny" }. There is no
# generic "any MCP tool" action, so the denies have to name the servers.
#
# Which servers exist is a property of the machine, not of the plugin, so
# they are read from the config instead of being hardcoded here. A machine
# with no MCP servers gets no denies; a machine with a server nobody
# thought of gets it denied too.
MCP_SERVERS=$(mcp_server_names)
MCP_DENIES=""
for server in $MCP_SERVERS; do
  MCP_DENIES="$MCP_DENIES$server
"
done

if [ -n "$MCP_SERVERS" ]; then
  say "  MCP servers on this machine: $(echo $MCP_SERVERS | tr '\n' ' ')"
  say "  their tools will be denied to the fleet's workers"
fi

if [ ${#TARGETS[@]} -eq 0 ]; then
  run cp "$HERE/config/permission-matrix.json" "$MAIN_CONFIG"
  say "  wrote $MAIN_CONFIG (new file)"
else
  for target_config in "${TARGETS[@]}"; do
    backup "$target_config"
    if [ "$DRY_RUN" -eq 1 ]; then
      say "  would merge the fleet permission matrix into $target_config"
      continue
    fi
    python3 - "$target_config" "$HERE/config/permission-matrix.json" "$MCP_SERVERS" <<'PY'
import json, re, sys

target, fragment = sys.argv[1], sys.argv[2]
mcp_servers = [s for s in sys.argv[3].split() if s]

# The agents the matrix owns outright. Anyone else's agents are left alone.
FLEET_AGENTS = ("orchestrator", "builder", "reviewer")


def load(path):
    with open(path) as fh:
        text = fh.read()
    text = re.sub(r"(?m)^\s*//.*$", "", text)
    text = re.sub(r",(\s*[}\]])", r"\1", text)
    return json.loads(text)


cfg = load(target)
frag = load(fragment)

# --- experimental: merge key by key ---------------------------------------
#
# subagent_depth is only set when it is absent or already the value the
# matrix wants. A machine that set it to something else keeps its own
# value, and the installer says so rather than silently overriding it.
experimental = cfg.setdefault("experimental", {})
for key, value in (frag.get("experimental") or {}).items():
    if key == "subagent_depth":
        current = experimental.get("subagent_depth")
        if current is None or current == value:
            experimental["subagent_depth"] = value
        else:
            print(
                f"  kept subagent_depth={current} (the matrix wants {value})"
            )
    else:
        experimental.setdefault(key, value)

# --- agents: merge, never replace ----------------------------------------
#
# The old version assigned cfg["agents"] = frag["agents"], which deleted
# every agent the user had defined and threw away their own rules on
# "build". Agents the matrix owns are replaced; everything else is
# untouched.
agents = cfg.setdefault("agents", {})

# MCP tool denies, appended to the fleet's own agents.
mcp_rules = [
    {"action": f"{server}_*", "resource": "*", "effect": "deny"}
    for server in mcp_servers
]

for name, definition in (frag.get("agents") or {}).items():
    if name == "build":
        # The user's own build agent: keep everything they set, add the
        # matrix's rules at the end. The last matching rule wins, so
        # appending is what makes the deny stick.
        existing = agents.get("build") or {}
        merged = dict(existing)
        perms = list(existing.get("permissions") or [])
        for rule in definition.get("permissions") or []:
            if rule not in perms:
                perms.append(rule)
        if perms:
            merged["permissions"] = perms
        agents["build"] = merged
        continue

    if name in FLEET_AGENTS:
        definition = dict(definition)
        perms = list(definition.get("permissions") or [])
        for rule in mcp_rules:
            if rule not in perms:
                perms.append(rule)
        definition["permissions"] = perms

    agents[name] = definition

with open(target, "w") as fh:
    json.dump(cfg, fh, indent=2)
    fh.write("\n")
PY
    say "  merged experimental + agents into $target_config"
  done
  if [ ${#TARGETS[@]} -gt 1 ]; then
    say "  Both global config files were updated, so the matrix applies"
    say "  whichever one OpenCode reads."
  fi
fi

step "Checking the models"
# The fleet names no model. A role with an empty `model` inherits the model
# of the session that spawned it, so the fleet works on whatever model the
# caller is running on.
#
# If the config does pin a model, the provider behind it needs a key. That
# is the one thing that cannot be checked for the caller, so it is checked
# here and reported.
#
# The file that will actually run is the one that matters, so that is what
# gets read.
CHECK_FILE="$FLEET_CONFIG"
[ -f "$CHECK_FILE" ] || CHECK_FILE="$FLEET_SRC"

PINNED=$(python3 - "$CHECK_FILE" <<'PY'
import json
import sys

try:
    with open(sys.argv[1]) as fh:
        cfg = json.load(fh)
except Exception:
    raise SystemExit(0)

for role in ("orchestrator", "builder", "reviewer"):
    model = ((cfg.get(role) or {}).get("model") or "").strip()
    if model:
        print(f"{role}\t{model}")
PY
)

if [ -n "$PINNED" ]; then
  say "  pinned models:"
  echo "$PINNED" | while IFS="$(printf '\t')" read -r role model; do
    [ -n "$role" ] || continue
    provider="${model%%/*}"
    if opencode auth list --format json 2>/dev/null | grep -q "\"$provider\""; then
      say "    $role: $model ($provider has credentials)"
    else
      warn "    $role: $model — no credentials found for '$provider'"
      warn "      the first worker call will fail with an authentication error"
      warn "      fix it with: opencode auth login"
    fi
  done
else
  say "  no model is pinned. Each role inherits the model of the session"
  say "  that spawns it, so the fleet runs on whatever the caller uses."
  say ""
  say "  To pin a model per role, ask the owner which ones to use, then edit:"
  say "    $FLEET_CONFIG"
  say ""
  say "  Models this machine can reach ('*' marks a provider with a key):"
  AUTH_IDS=$(opencode auth list --format json 2>/dev/null | python3 -c "
import json, sys
try:
    data = json.load(sys.stdin)
except Exception:
    raise SystemExit(0)
for entry in data or []:
    ident = entry.get('id') if isinstance(entry, dict) else None
    if ident:
        print(ident)
" 2>/dev/null)
  opencode models 2>/dev/null | while IFS= read -r model; do
    [ -n "$model" ] || continue
    provider="${model%%/*}"
    mark=" "
    if printf '%s\n' "$AUTH_IDS" | grep -qx "$provider"; then
      mark="*"
    fi
    say "    $mark $model"
  done
  say ""
  say "  The format is \"provider/model\" or \"provider/model#variant\". A"
  say "  provider without a key needs one: opencode auth login"
fi

step "Done"
say "  No restart needed — OpenCode reloads the plugin and the config by itself."
say "  Check: opencode api get /api/agent   (expect orchestrator, builder, reviewer)"
