# fleet

A worker fleet for OpenCode. One orchestrator turns a request into a finished,
reviewed change set and reports back once. The main session never sees worker
output.

```
main session (primary)
└── orchestrator (subagent)
    ├── builder   x N   parallel, one file each
    └── reviewer  x N   parallel, read-only
```

## Where things live

| What you want to know | Where it is |
|---|---|
| How a request becomes a fleet job | `index.js` — the `prompt` hook, which matches the word "fleet" |
| What the main session is told to do | `index.js` — `DELEGATE_TEXT` |
| What each role is told to do | `index.js` — the three system prompts |
| Which tools and permissions each agent gets | `config/permission-matrix.json`; enforced in `index.js` |
| What each setting in `fleet.json` means | `config/fleet.example.json` — every key has a `$`-prefixed comment |
| Which agent names the plugin takes over | `index.js` — `ctx.agent.transform` |
| What an install changes, and when to stop and ask | `skills/fleet-install/SKILL.md` |

## Requirements

| Needed | Check |
|---|---|
| OpenCode 2.4.4 or newer in the 2.x line | `opencode --version` |
| A provider with credentials, for any role you pin a model on | `opencode auth list` |

The fleet has no system files, no containers and no services. It was built and
tested against 2.4.4, and it uses the `subagent` tool, `ctx.session.wait`,
`ctx.session.get`, `ctx.session.synthetic`, the `context` and
`experimental.idle` session hooks, `ctx.agent.transform` and
`ctx.agent.reload`, so an older OpenCode will not work.

A role with an empty `model` inherits the model of the session that spawned it,
so an unconfigured fleet needs no credentials of its own. The installer prints
the models the machine can reach.

Git is not required. It is the only thing that catches two builders writing
the same file, though, so a repository you can diff is worth having.

## Install

This folder is self-contained. From inside it:

```sh
cd plugins/fleet
./install.sh
```

Or from the repository root, for every plugin including this one:

```sh
./install.sh
```

What it installs:

| Path | What |
|---|---|
| `~/.config/opencode/plugins/fleet` | symlink to this folder |
| `~/.config/opencode/fleet.json` | sizing, models, timeouts |

It also backs up your global config. It does not edit it: the permission
matrix merge, the global deny rules and `subagent_depth` are decisions,
so [`skills/fleet-install/SKILL.md`](skills/fleet-install/SKILL.md) makes them
with you. It refuses to run on OpenCode older than 2.4.4.

The permission matrix is **not optional**. It is what keeps a builder inside
its brief, and without it the fleet runs with no restrictions at all.

The installer finishes by printing what a human still has to decide: which
model each role should run on. Ask the machine's owner, then write the
answer into `~/.config/opencode/fleet.json`. Do not guess — the fleet works
on any model the machine can reach.

## Removing it

There is no uninstall script, and nothing is recorded at install time. If you
are an agent asked to remove this plugin: read `install.sh` and
`skills/fleet-install/SKILL.md` to see what an install changes, check whether
anything else on the machine depends on those things, then undo it step by
step and show the user each step. Do not remove anything you cannot trace back
to this plugin.

## How it stays one report

The orchestrator dispatches its workers with the `subagent` tool and then
calls the `fleet_wait` tool with the session IDs `subagent` returned.
`fleet_wait` blocks on `ctx.session.wait()`, so the orchestrator's turn does
not end after the dispatch. Without it the orchestrator's turn ends, the parent
session is woken with an interim message, and the parent starts doing the
orchestrator's job.

The wait is raced against a deadline (`waitTimeoutSeconds`). A provider can
stall a worker outright — one has been observed emitting an empty reasoning
block and never finishing the stream, leaving the session busy forever. On
timeout `fleet_wait` reports which worker did not finish rather than
blocking indefinitely.

### Where the run files go

The orchestrator calls the `fleet_run` tool first. It creates this job's own
scratch directory and returns the absolute path:

```
<project>/.fleet/<session id>/
├── contract.md
├── brief-1.md
├── brief-2.md
└── report.md
```

The directory is keyed by the calling session's id, so two fleet jobs running
in the same project at the same time do not overwrite each other's contract
and briefs. They used to share one `.fleet/` directory, and a concurrent run
replaced the other's `brief-1.md` mid-flight.

The orchestrator writes only inside its own run directory. The permission
matrix allows `edit` under `.fleet/**` and `**/.fleet/**`, so the nested
path is covered.

### The reviewer cannot measure bytes

The reviewer is read-only and has no shell, so its `read` and `grep` are
line-oriented: it cannot tell `job A` from `job A\n`. It has confirmed this
with a control probe. When a review needs byte-level evidence it cannot
gather itself, it returns **INCONCLUSIVE** rather than guessing.

That is the designed path, not a failure. The orchestrator treats an
INCONCLUSIVE reviewer as a defect and sends one reduced-scope brief asking
for a verdict with less work. What works: the builder produces a mechanical
dump (`wc -c`, `od -An -tx1 -v`, `sha256sum`) into a file, and the reviewer
decodes that. The reviewer then cross-checks the dump against the live file
and against the write recorded in the session store, so the evidence is
still two independent things.

A reviewer that guesses instead of returning INCONCLUSIVE would be worse
than one that admits the limit.

### A failed review is not proof of a lying worker

When a reviewer returns FAIL, the orchestrator checks the file itself before
it decides what happened. A FAIL and a builder's report can disagree: the
file may never have been written, or it may have been there when the builder
finished and been removed since. Only the file tells you which, so the
orchestrator reads it and reports what it found — it does not assert that a
worker fabricated its work.

This is not theoretical. In one run a builder wrote a file and verified it,
the file was removed out from under the fleet by something outside it, the
reviewer correctly returned FAIL for a genuinely missing file, and the
orchestrator reported that the builder had lied. The builder's tool calls
were all real.

## Configuration

`fleet.json`, read from the project root, then the project's `.opencode/`,
then `~/.config/opencode/`. The project file wins.

```jsonc
{
  "maxBuilders": 4,
  "maxReviewers": 4,
  "maxConcurrency": 4,
  "maxWorkers": 30,
  "reviewRounds": 1,
  "waitTimeoutSeconds": 900,
  "orchestrator": { "model": "", "steps": 120 },
  "builder": { "model": "", "steps": 100 },
  "reviewer": { "model": "", "steps": 40 }
}
```

### Models

The fleet names no model. A role with an empty `model` **inherits the model
of the session that spawned it**, so the fleet runs on whatever the caller is
running on. That is the default and it needs no configuration.

Pin one per role to override that:

```jsonc
"orchestrator": { "model": "provider/model", "steps": 120 }
```

The string is `provider/model` or `provider/model#variant`. It is converted
to `{ providerID, id, variant }` before being handed to the server; the bare
string form makes the agent list fail to encode.

**Ask the machine's owner which models to use before pinning any.** The
installer prints the models the machine can reach, with a `*` next to the
providers that have a key:

```
  Models this machine can reach ('*' marks a provider with a key):
    * some-provider/some-model
      other-provider/other-model
```

A provider without a key needs one before it can be used:

```sh
opencode auth login      # pick the provider
opencode auth list       # what this machine already has
```

If a pinned provider has no key, the fleet installs cleanly and then fails
on the first worker call with an authentication error. The installer checks
for that and says so.

### Two config files in this folder

| File | Tracked | What it is |
|---|---|---|
| `config/fleet.example.json` | yes | the example above, with every model left empty |
| `config/fleet.json` | no | this machine's own copy, with whatever the owner chose |

`config/fleet.json` is gitignored on purpose: it names providers, and
whether a machine has a key for a paid provider is a property of the
machine, not of the plugin. The installer prefers it and falls back to the
example, so a fresh clone still installs.

To make this machine's config its own:

```sh
cp config/fleet.example.json config/fleet.json
$EDITOR config/fleet.json
./install.sh
```

The installer writes `~/.config/opencode/fleet.json` only when the machine
has none. Once it exists it is left alone, because that is the file people
edit — an install that overwrote it would throw those edits away. If it
differs from this folder's config, the installer says so and prints the one
command that replaces it.

The plugin watches `fleet.json` and reloads the agents when it changes, so
editing it does not need a restart.

## Permissions

`config/permission-matrix.json` holds the permission matrix. It is **not
optional** — it is what keeps a builder inside its brief.

| Agent | Gets | Does not get |
|---|---|---|
| `orchestrator` | `subagent` on `builder` and `reviewer` only; `fleet_run` and `fleet_wait` | `shell`, `edit` (except `.fleet/`), `execute`, `question`, automations, MCP tools |
| `builder` | `edit`; keeps the machine's global `shell` | `subagent`, `execute`, `question`, automations, MCP tools |
| `reviewer` | nothing but reads | `edit`, `shell`, `subagent`, `execute`, `question`, automations, MCP tools |
| everyone else | everything they had before | `fleet_run`, `fleet_wait`, `subagent` on `builder` and `reviewer` |

**Why each rule is there:**

- **`fleet_run` and `fleet_wait` denied globally, allowed for the
  orchestrator.** These are the plugin's own tools, and they are the
  orchestrator's alone.
- **`subagent` on `*`, then allowed on `builder` and `reviewer`** (orchestrator).
  The orchestrator dispatches exactly the two kinds of worker it needs and
  nothing else — it cannot spawn a `build` or an arbitrary subagent.
- **`subagent` denied on `builder` and `reviewer`** (global). Without it the
  main session could dispatch workers directly, skip the orchestrator's contract
  and briefs, see raw worker output, and start doing the orchestrator's job.
  The main session can still spawn the orchestrator. This used to be a rule on
  `build` alone, which left every other agent able to reach the workers.
- **`execute`** is denied everywhere. In Code Mode the model hallucinated
  `text(...)` instead of `return` in two independent sessions, and it wasted
  several steps rediscovering the `search()` tool.
- **`edit` denied, then allowed on `.fleet/`** (orchestrator). The
  orchestrator writes its contract and briefs into the scratch directory and
  never into product code.
- **`shell`** is denied to the orchestrator and the reviewer. The **builder
  keeps it**, because its brief asks it to say how it verified the change,
  and that means running the tests. That makes the builder's reach wider
  than its brief — see the note below.
- **`question`** is denied everywhere. A worker that stops to ask the human
  stalls the fleet, and the human is talking to the main session, not to a
  worker.
- **The automation tools are denied to all three fleet roles.** An automation
  whose action is a code action is a shell command that runs later, outside
  the turn that created it, so it is a way around the `shell` deny. The main
  session keeps its automations.

### MCP tools

OpenCode exposes an MCP server's tools under the normalised name
`<server>_<tool>`, and a permission action can match that with a wildcard:

```jsonc
{ "action": "playwright_*", "resource": "*", "effect": "deny" }
```

There is **no generic "any MCP tool" action**, so the rules have to name the
servers. Which servers exist is a property of the machine, not of the
plugin, so the repo does not hardcode any: the installer reads the server
names out of the global config and generates one deny per server. A machine
with no MCP servers gets no denies; a machine with a server nobody thought
of gets that one denied too.

This deny is load-bearing, and not in an obvious way. Denying `execute`
turns Code Mode off, and when Code Mode is off OpenCode lists an MCP
server's tools **directly** instead of hiding them behind `execute`. Without
the explicit deny, a reviewer gets `playwright_browser_navigate` as a
plain tool and can drive a browser — measured, not assumed.

The main session keeps its MCP tools. Browser work belongs to the agent the
human is talking to.

### The builder's reach is wider than its brief

`edit *` and `shell` cannot be scoped to one file — OpenCode has no
per-brief permission scoping. "One file per worker" is enforced by the
brief and the review, not by the permission matrix. A builder that strays
is caught by the reviewer.

## What the fleet does not protect you from

This is the part worth reading before pointing the fleet at something you
care about.

**Two builders writing the same file.** The fleet has no lock. "Two workers
must never own the same file" is an instruction to the orchestrator, not a
mechanism. If the orchestrator mis-splits the work, or a builder edits
outside its brief, the two writes collide and one is silently lost.

The reviewer will not catch it. A reviewer checks its file against the
contract, and the contract *is* satisfied — one of the two writes won. The
collision is invisible to the fleet.

`git diff` will catch it. That is the safety net: review the diff, not just
the report.

**Two jobs on one project.** Two fleet jobs running in the same directory
keep their own scratch files apart, but they share the working tree. Their
product code can still collide.

**The fix for genuinely independent work is a worktree per job.** OpenCode
has git worktrees built in:

```sh
opencode api post /api/worktree \
  --data '{"projectID":"<id>","name":"my-job"}'
```

It creates a git worktree of the project and returns its path — by default
under `~/.local/share/opencode/worktree/`, or wherever the `worktree.directory`
config key points. `GET /api/worktree` lists them, `DELETE` removes one
(needs `projectID`, `directory` and `force`), and `POST /api/worktree/refresh`
re-reads them from git. A plugin can register its own strategy through
`ctx.worktree.transform()`; Git is the default.

The fleet does not use worktrees for its own builders on purpose. Its model
is that several builders write into one tree and their changes arrive as one
change set. A worktree per builder would mean several branches and a merge
step, which is a different tool for a different job.

### What that file is

It is a **fragment of the global OpenCode config**, not a config of its own.
It holds exactly two keys:

```jsonc
"experimental": { "subagent_depth": 2 },
"agents": { "build": …, "orchestrator": …, "builder": …, "reviewer": … }
```

The install skill merges those two keys into every global config file that
exists (`~/.config/opencode/opencode.jsonc`, and `opencode.json` if it is
there too). It does not rewrite the file with a JSON dump — that deletes
comments and reformats everything. Writing to both matters: on a machine that
has both files, both are in force at once.

The merge does not replace anything of yours:

- Agents you defined yourself are left alone.
- On `build`, your own rules are kept and the matrix's are appended after
  them. The last matching rule wins, so appending is what makes the deny
  stick.
- `subagent_depth` is only set when it is absent or already `2`. If the
  machine set it to something else, that value is kept and the installer
  says so.

Note that the three names the matrix owns — `orchestrator`, `builder` and
`reviewer` — are assigned outright, so if the machine already has an agent
under one of them it gets replaced. The skill checks for that and asks.

The file lives in the plugin folder so that this plugin is self-contained:
copy `plugins/fleet/` somewhere and it still installs, with the matrix
included. OpenCode never reads it directly — it is not a discovery location.

## Logs

`$XDG_STATE_HOME/opencode/fleet/` (default
`~/.local/state/opencode/fleet/`). Set `FLEET_LOG_DIR` to move them.
