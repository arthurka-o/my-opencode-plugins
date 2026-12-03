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

That script runs each plugin's own installer and nothing else.

## Install or remove one plugin

```sh
cd plugins/fleet
./install.sh
./install.sh --uninstall
```

Each plugin's README covers what it installs, what it needs from the machine,
and what it leaves for you to decide. OpenCode picks up a plugin without a
restart; a TUI plugin needs a new terminal.
