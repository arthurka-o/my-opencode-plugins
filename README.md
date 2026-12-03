# opencode-plugins

My Personal OpenCode plugins. Each one is its own folder, with its own installer
and its own README.

| Plugin | What it does |
|---|---|
| [`fleet`](plugins/fleet/) | A worker fleet. One orchestrator dispatches parallel builders and reviewers; the main session sees only the final report. |
| [`anonymous-search`](plugins/anonymous-search/) | A websearch provider backed by a self-hosted SearXNG instance, so queries never reach a third-party API. |
| [`inkling`](plugins/inkling/) | `/ink-on` and `/ink-off`, which load and unload a local Inkling 2 Mini model on the GPU. |

## Install everything

```sh
./install.sh
```

That script runs each plugin's own installer and nothing else. Only
`--dry-run` is passed through.

## Install one plugin

```sh
cd plugins/fleet
./install.sh
./install.sh --dry-run
```

Each installer does the deterministic part only — gates, backup, symlink,
files — and then prints the path of the skill that finishes the job. The parts
that change your OpenCode config are decisions, so an agent following that
skill makes them with you instead of a script making them for you.

Each plugin's README covers what it installs, what it needs from the machine,
and what it leaves for you to decide. OpenCode picks up a plugin without a
restart; a TUI plugin needs a new terminal.

## Removing a plugin

There is no uninstall. If you are an agent asked to remove one: read its
`install.sh` and its install skill to see what an install changes, check
whether anything else on the machine depends on those things, then undo it
step by step and show the user each step. Do not remove anything you cannot
trace back to that plugin.
