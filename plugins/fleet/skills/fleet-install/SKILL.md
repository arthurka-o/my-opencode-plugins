---
name: Install the fleet plugin
description: Load when installing the fleet OpenCode plugin, or when fleet's install.sh has just run and printed this path. Covers the permission matrix merge, the global deny rules, subagent_depth, MCP tool denies, and verifying the fleet's hooks fire.
---

# Install the fleet plugin

`install.sh` has done the mechanical part: gates, backup, symlink, `fleet.json`.
It stopped before your OpenCode config on purpose. The rest is decisions.

## What is left

- the permission matrix merged into the global config
- `subagent` denied on `builder` and `reviewer`, globally
- `experimental.subagent_depth = 2`
- MCP tool denies for the fleet's workers
- proof that the fleet's hooks actually fire

## Ask before writing

Every one of these changes behaviour outside the fleet.

**The three agents.** `orchestrator`, `builder` and `reviewer` go into the same
`agents` map the user's own agents live in, and the matrix assigns them
outright — and the plugin's `ctx.agent.transform` rewrites their description,
mode, model, steps and system prompt at runtime. If the user already has an
agent under one of those names, stop and ask. Renaming means editing
`config/permission-matrix.json` and `index.js` together.

**The global deny rules.** `subagent` on `builder` and `reviewer`, plus the
plugin's own `fleet_run` and `fleet_wait`, denied for every agent and allowed
again for the orchestrator. This stops the main session dispatching workers
directly, skipping the orchestrator's contract and briefs. It touches every
agent the user has, and every agent they add later — say so plainly, they may
want the fleet without it.

**`subagent_depth = 2`.** Global. Only set it if it is absent or already `2`;
anything else was deliberate.

**MCP tool denies.** Denying `execute` turns Code Mode off, and with Code Mode
off OpenCode lists an MCP server's tools directly — so without an explicit
deny a reviewer can be handed `playwright_browser_navigate` as a plain tool.
There is no generic "any MCP tool" action, so name the servers: read the
`mcp` key in the global config and add one
`{"action":"<server>_*","resource":"*","effect":"deny"}` per server. The main
session keeps its MCP tools.

## Apply it without flattening the file

Do not rewrite the config with a JSON dump: that deletes every comment,
reformats everything, and dies on a trailing comment like `"a": 1, // note`.

- Show the user the exact diff first.
- Insert with targeted edits that leave comments and formatting alone.
- The matrix has three keys: `experimental`, `permissions` and `agents`. The
  global `permissions` array is **appended to**, not replaced — the machine's
  own rules stay where they are.
- Keep the matrix's rules **after** the rules already there; the last matching
  rule wins, so order is what makes the deny stick.
- Touch nothing else — no other agent, permission, provider or MCP server.

## Verify

`index.js` says a plugin in the global config directory
(`~/.config/opencode/plugins/`) "is registered in a different location scope
and its hooks are inert", while `install.sh` symlinks it exactly there. That
is unresolved, so measure it:

```
opencode api get /api/agent          # expect orchestrator, builder, reviewer
tail -20 ~/.local/state/opencode/fleet/fleet.log
```

The log should have a `setup, location=` line. If the agents are missing or
there is no setup line, the plugin is not running from where it was installed:
link it into the project's `.opencode/plugins/` instead, and say so. Do not
report the fleet as installed until one of those checks passes.

## Removing it

There is no uninstall script, and nothing was recorded at install time.

To remove the fleet, read `install.sh` and this file to see what an install
changes, then check whether anything else on the machine depends on those
things — the three agent names, `fleet_run`, `fleet_wait`, `subagent_depth`,
the MCP denies. Undo it step by step and show the user each step. Do not remove
anything you cannot trace back to this plugin.
