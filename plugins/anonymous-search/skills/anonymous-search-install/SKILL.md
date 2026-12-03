---
name: Install the anonymous-search plugin
description: Load when installing the anonymous-search OpenCode plugin, or when its install.sh has just run and printed this path. Covers starting SearXNG, proving the provider answers before anything else changes, and the decision to disable the built-in third-party search providers.
---

# Install the anonymous-search plugin

`install.sh` has done the mechanical part: gates, backup, symlink, the quadlet
unit, `settings.yml` with a generated `secret_key`. It started nothing and
disabled nothing.

## Start the container

This pulls `docker.io/searxng/searxng:latest` on first start and publishes
`127.0.0.1:8080` on loopback only. Say that before running it.

```
systemctl --user start searxng
journalctl --user -u searxng -n 50     # if it does not come up
```

If `SEARXNG_URL` was set to something other than `http://127.0.0.1:8080`, no
unit was installed on purpose: an instance already exists somewhere. Point the
plugin at it and prove it answers.

## Prove it answers before anything else changes

The old installer disabled the five built-in providers *before* checking
whether it could install a container at all, and warned instead of failing.
That leaves a machine with no search whatsoever.

```
opencode api post /api/websearch --data '{"query":"test","providerID":"searxng"}'
```

If that returns nothing, stop. Nothing below is safe until it works.

## The decision: disable the built-in providers?

Ask. Do not treat it as part of the install.

What it buys: no third-party search API collects, retains or trains on the
query text — Exa's policy says query data is used to improve its products,
including training models.

What it costs: Exa, Tavily, Firecrawl, Parallel and TinyFish stop working for
every agent on the machine. If SearXNG is down, search is simply gone.

Two things to say while asking:

- The plugin already calls `editor.default.set("searxng")`, so SearXNG is the
  default provider either way. The disable list only closes off queries aimed
  *explicitly* at a third-party provider — narrower than "required for
  privacy".
- The trade is not total: the upstream engines still see this machine's IP and
  the query text. That is unavoidable without Tor. What changes is that no API
  provider retains it.

If yes, append these to the `plugins` array in every global config file that
exists:

```
-opencode.websearch.exa
-opencode.websearch.tavily
-opencode.websearch.firecrawl
-opencode.websearch.parallel
-opencode.websearch.tinyfish
```

Append; never reorder or rewrite the array, which may already hold objects
with `package` and `options` keys. Do not rewrite the config with a JSON dump —
insert with targeted edits so comments and formatting survive.

If no, say so and stop. The plugin is installed and is still the default.

## Verify

```
opencode api post /api/websearch --data '{"query":"test","providerID":"searxng"}'   # must work
opencode api post /api/websearch --data '{"query":"test","providerID":"exa"}'       # must fail
```

The second must fail with `Web search provider not found: exa`. If it succeeds
after you disabled the providers, the list did not take effect — find out why
before reporting success. If the user declined, that call succeeding is
expected; say which state you are in rather than reporting a failure.

## Removing it

There is no uninstall script, and nothing was recorded at install time.

To remove the plugin, read `install.sh` and this file to see what an install
changes, and check what else depends on the `searxng` provider or on
`SEARXNG_URL`. Undo it step by step and show the user each step.

Removing the disable list re-enables Exa, Tavily, Firecrawl, Parallel and
TinyFish, which can silently reverse a privacy decision made on purpose — so
ask before doing that, even if the user asked you to remove the plugin.
