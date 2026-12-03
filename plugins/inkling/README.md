# inkling

TUI commands to load and unload a local Inkling 2 Mini model.

## Requirements

Nothing below is installed by this plugin. Check each one first.

| Needed | Check |
|---|---|
| OpenCode 2.4.4 or newer in the 2.x line | `opencode --version` |
| An interactive terminal — a TUI plugin does not load in `opencode run` | — |
| A systemd user session | `systemctl --user is-system-running` |
| `llama-server` from a llama.cpp Vulkan build with DFlash2 support — the unit's flags come from b12827, 2026-11-28 | the path in `INKLING_LLAMA_SERVER` |
| The Inkling 2 Mini weights, about 12 GB | the path in `INKLING_MODEL` |
| The DFlash2 drafter weights | the path in `INKLING_MODEL_DRAFT` |
| A GPU with a Vulkan driver and about 12 GB of VRAM | `/usr/share/vulkan/icd.d/` |
| Port 127.0.0.1:18089 free | `ss -ltn` |

The unit pins `VK_ICD_FILENAMES` to an AMD Radeon driver file, and its paths
stay placeholders until `INKLING_LLAMA_SERVER`, `INKLING_MODEL` and
`INKLING_MODEL_DRAFT` are set, or the unit is edited by hand.

Using the model from OpenCode also needs the provider block in
`~/.config/opencode/opencode.json`, which is not in this repository. `/ink-on`
and `/ink-off` work without it.

## Install

This folder is self-contained. From inside it:

```sh
cd plugins/inkling
./install.sh
```

Or from the repository root, for every plugin including this one:

```sh
./install.sh
```

What it installs:

| Path | What |
|---|---|
| `~/.config/opencode/plugins/inkling` | symlink to this folder |
| `~/.config/opencode/cli.json` | the plugin entry |
| `~/.config/systemd/user/inkling.service` | the unit, with this machine's paths |
| `~/bin/ink-on`, `~/bin/ink-off` | the scripts the commands call |

The TUI plugin entry goes in `cli.json`, not `opencode.jsonc`: a package with
only a TUI part belongs there, and it will not appear in the terminal
otherwise.

Remove it with `./install.sh --uninstall`.

## What it does

`/ink-on` and `/ink-off` start and stop the `inkling.service` systemd user
unit, which runs `llama-server` with a Vulkan build of llama.cpp.

"On" means the model weights are resident in VRAM and the OpenAI-compatible
endpoint on `127.0.0.1:18089` answers requests. "Off" means the unit is
stopped, which is the only way to actually release the ~12 GB the model holds
on the card.

Both commands go through the `ink-on` / `ink-off` scripts rather than calling
`systemctl` directly, so the behaviour is identical whether it is triggered
from the TUI or from a terminal.

## Why a TUI plugin and not a markdown command

A markdown command submits a prompt to the model, which is exactly what you
do not want when the model is the thing being switched off. A slash command
in the TUI runs immediately and locally, with no model involved.

## Configuration

| Variable | Default | Meaning |
|---|---|---|
| `INKLING_BIN_DIR` | `~/bin` | Directory holding `ink-on` and `ink-off` |
| `INKLING_ON` | `$INKLING_BIN_DIR/ink-on` | Absolute path to the on script |
| `INKLING_OFF` | `$INKLING_BIN_DIR/ink-off` | Absolute path to the off script |

## The model is not in this repo

`system/inkling.service` expects a llama.cpp Vulkan build and the Inkling 2
Mini weights. See that file for the exact paths it wants. The scripts in
`scripts/` are the two the plugin calls.

## Provider block

The model is registered as an OpenAI-compatible provider in
`~/.config/opencode/opencode.json`:

```jsonc
"providers": {
  "inkling": {
    "name": "Inkling 2 Mini (local)",
    "package": "@opencode/ai/providers/openai-compatible",
    "settings": { "baseURL": "http://127.0.0.1:18089/v1" },
    "models": {
      "inkling-2-mini": { "modelID": "inkling-2-mini", "...": "..." }
    }
  }
}
```

That block is not in this repo's `config/` because it is a provider
definition for a model this repo does not ship. Copy it from your existing
config, or write it from the shape above.
