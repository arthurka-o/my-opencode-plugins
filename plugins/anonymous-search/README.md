# anonymous-search

A websearch provider backed by a self-hosted SearXNG instance.

## Requirements

Nothing below is installed by this plugin. Check each one first.

| Needed | Check |
|---|---|
| OpenCode 2.4.4 or newer in the 2.x line | `opencode --version` |
| Podman, rootless, with the quadlet generator — the unit is a `.container` quadlet file | `podman --version`, and `podman-user-generator` under systemd's user generators directory |
| A systemd user session | `systemctl --user is-system-running` |
| Network access on the first start, to pull `docker.io/searxng/searxng:latest` | `podman images` shows it once it is local |
| Port 127.0.0.1:8080 free | `ss -ltn` |

If a SearXNG instance already runs somewhere, point `SEARXNG_URL` at it. The
installer still writes a container unit, so do not start that unit if it would
collide on port 8080.

## Install

This folder is self-contained. From inside it:

```sh
cd plugins/anonymous-search
./install.sh
```

Or from the repository root, for every plugin including this one:

```sh
./install.sh
```

What it installs:

| Path | What |
|---|---|
| `~/.config/opencode/plugins/anonymous-search` | symlink to this folder |
| `~/.config/opencode/opencode.jsonc` | the provider disable list, merged in |
| `~/.config/containers/systemd/searxng.container` | the quadlet unit |
| `~/.config/containers/searxng/config/settings.yml` | written once, with a generated `secret_key` |

The disable list is not optional — see "The privacy guarantee needs two
halves" below.

Remove it with `./install.sh --uninstall`.

## Why it exists

OpenCode's built-in providers (Exa, Tavily, Firecrawl, Parallel, TinyFish)
all send the query to a third-party API. Exa's privacy policy states that
"Query Data is used to improve our products and technology, including by
training and fine-tuning models that power our Services", so the query text
is retained by someone else.

SearXNG runs on the machine. The query goes to SearXNG and nowhere else.
SearXNG keeps no query log (`server.log` and `server.log_query` are off in
`config/searxng-settings.yml`), and the limiter is off, so nothing about the
query is written to disk.

The trade-off: the search engines themselves still see this machine's IP
address and the query text. That is unavoidable without routing through Tor.
The point is that no API provider collects, retains, or trains on the query.

## Configuration

| Variable | Default | Meaning |
|---|---|---|
| `SEARXNG_URL` | `http://127.0.0.1:8080` | Base URL of the SearXNG instance |
| `SEARXNG_LIMIT` | `8` | Max results returned |

No dependencies beyond what OpenCode provides at runtime.

## The privacy guarantee needs two halves

The plugin registering a provider is not enough. The five built-in providers
have to stay disabled, or OpenCode falls back to one of them and sends the
query to a third party:

```jsonc
"plugins": [
  "-opencode.websearch.exa",
  "-opencode.websearch.tavily",
  "-opencode.websearch.firecrawl",
  "-opencode.websearch.parallel",
  "-opencode.websearch.tinyfish"
]
```

Verify it took effect:

```sh
opencode api post /api/websearch --data '{"query":"test","providerID":"exa"}'
# must fail with "Web search provider not found: exa"
```

That check matters: with the plugin present but the built-ins still enabled,
the third-party providers stay in the provider list and a query aimed at them
still succeeds.

## Running SearXNG

The installer writes the container unit and a settings file with a generated
`secret_key`, and reloads systemd. It does not start the container:

```sh
systemctl --user start searxng
```

An existing `settings.yml` is left alone, so a machine that already runs
SearXNG keeps its own key.

The container unit publishes `127.0.0.1:8080` on the loopback interface only.
