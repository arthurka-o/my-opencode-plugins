// Fleet — a configurable worker fleet for OpenCode.
//
//   main session (primary)
//     └── orchestrator (subagent)
//           ├── builder   x N   parallel, one file each
//           └── reviewer  x N   parallel, read-only
//
// The main session never sees worker output. It sees one message from the
// orchestrator: the final report. Worker results stop at the orchestrator.
//
// Everything is driven by fleet.json. The orchestrator's prompt is generated
// from that file, so changing a limit changes the fleet's behaviour.
//
//   ~/.config/opencode/fleet.json     global defaults
//   <project>/fleet.json               per-project override (wins)
//   <project>/.opencode/fleet.json     per-project override (wins)
//
// The plugin is loaded per location, and its hooks serve the sessions in that
// location. The installer links it into ~/.config/opencode/plugins/, and it
// works from there: the log shows a setup line for every location it serves,
// and the agents and the tools it registers are live there.

import { readFile, appendFile, mkdir } from "node:fs/promises"
import { watchFile, unwatchFile } from "node:fs"
import { homedir } from "node:os"
import path from "node:path"

const CONFIG_NAME = "fleet.json"
const diag = { raw: 0 }

// The agent that owns the fleet. The plugin owns this name, together with
// "builder" and "reviewer"; the install skill asks before it takes one over.
const ORCHESTRATOR = "orchestrator"

// The two tools this plugin registers.
//
// They belong to the orchestrator and to nobody else: it creates the scratch
// directory and it waits for the workers. Every other agent is cut off from
// them, because the main session will otherwise reach for fleet_wait as a
// generic "wait for my subagents" tool and take the orchestrator's job —
// which is exactly what it did, once, with four explore workers.
const FLEET_TOOLS = ["fleet_run", "fleet_wait"]

// The three agents the fleet owns. A session running one of them is inside
// the fleet, so it is not the main session and must not be told to delegate.
const FLEET_AGENTS = new Set([ORCHESTRATOR, "builder", "reviewer"])

// Logs go under the XDG state dir by default so the plugin works on any
// machine and any user. Override with FLEET_LOG_DIR.
const STATE_DIR =
  process.env.FLEET_LOG_DIR ??
  path.join(process.env.XDG_STATE_HOME ?? path.join(homedir(), ".local", "state"), "opencode", "fleet")
const LOG = path.join(STATE_DIR, "fleet.log")
const EVENT_LOG = path.join(STATE_DIR, "fleet-events.log")

// The fleet names no model. A role with an empty `model` inherits the model
// of the session that spawned it, which is what keeps the fleet independent
// of any one provider: it runs on whatever the caller is running on, unless
// fleet.json pins something else.
const DEFAULTS = {
  maxBuilders: 4,
  maxReviewers: 4,
  maxConcurrency: 4,
  // Total worker sessions for one job: builders and reviewers together,
  // continuations included. The orchestrator loses the subagent tool when
  // the budget is gone, so a job cannot spiral into an endless fleet.
  maxWorkers: 30,
  reviewRounds: 1,
  waitTimeoutSeconds: 900,
  // Where workers install tooling and stage build artifacts. It is
  // bind-mounted read-write at the same absolute path inside every sandbox,
  // so a path a brief quotes resolves in a worker's shell. The sandbox's own
  // /tmp is a fresh private tmpfs per shell call, so an install there is gone
  // by the next call.
  sharedDir: "/tmp/agents_shared",
  // Step budgets, per role. A role that runs out of steps is cut off
  // mid-work with its tools disabled: it cannot commit, cannot run its last
  // check, cannot tidy up, and its report is cut off with it. These were
  // 40/40/25, and in a real job every builder hit the ceiling and the
  // orchestrator was one step from hitting it too.
  orchestrator: { model: "", steps: 120 },
  builder: { model: "", steps: 100 },
  reviewer: { model: "", steps: 40 },
}

async function log(line) {
  try {
    await mkdir(STATE_DIR, { recursive: true })
    await appendFile(LOG, `${new Date().toISOString()} ${line}\n`)
  } catch {}
}

async function eventLog(type) {
  try {
    await mkdir(STATE_DIR, { recursive: true })
    await appendFile(EVENT_LOG, `${new Date().toISOString()} ${type}\n`)
  } catch {}
}

/**
 * "provider/model#variant" -> Model.Ref, which the server stores as
 * { providerID, id, variant }. Passing the string form instead makes the
 * agent list fail to encode, so this mapping is not optional.
 *
 * Returns null for an empty or malformed ref. The caller then leaves the
 * agent's model alone, which makes it inherit the calling session's model.
 */
function parseModel(ref) {
  const raw = String(ref ?? "").trim()
  if (!raw) return null
  const hash = raw.indexOf("#")
  const base = hash < 0 ? raw : raw.slice(0, hash)
  const variant = hash < 0 ? undefined : raw.slice(hash + 1)
  const slash = base.indexOf("/")
  if (slash < 0) {
    log(`model "${raw}" is not "provider/model"; the role will inherit the session model`)
    return null
  }
  const out = {
    providerID: base.slice(0, slash),
    id: base.slice(slash + 1),
  }
  if (variant) out.variant = variant
  return out
}

/**
 * Pin the agent's model, if the config names one.
 *
 * Leaving it unset is not a fallback — it is the default. An agent with no
 * model of its own uses the model of the session that spawned it.
 *
 * The assignment happens either way: the agent object survives a reload, so
 * a model pinned in an earlier config would otherwise stick around after the
 * config stopped naming it.
 */
function setModel(agent, ref) {
  agent.model = parseModel(ref) ?? undefined
}

function candidates(dir) {
  const list = []
  if (dir) {
    list.push(path.join(dir, CONFIG_NAME))
    list.push(path.join(dir, ".opencode", CONFIG_NAME))
  }
  const configHome = process.env.XDG_CONFIG_HOME ?? path.join(homedir(), ".config")
  list.push(path.join(configHome, "opencode", CONFIG_NAME))
  return list
}

async function loadConfig(dir) {
  for (const file of candidates(dir)) {
    try {
      const text = await readFile(file, "utf8")
      const parsed = JSON.parse(text.replace(/^\s*\/\/.*$/gm, ""))
      log(`config loaded from ${file}`)
      return { file, config: parsed }
    } catch (e) {
      if (e.code !== "ENOENT") log(`config read failed ${file}: ${e.message}`)
    }
  }
  log("no fleet.json found, using defaults")
  return { file: null, config: {} }
}

function merged(raw) {
  const cfg = { ...DEFAULTS, ...raw }
  for (const role of ["orchestrator", "builder", "reviewer"]) {
    cfg[role] = { ...DEFAULTS[role], ...(raw[role] || {}) }
  }
  // The prompts quote this path verbatim, so a value that is not an absolute
  // path would put a path in a brief that no worker's shell can resolve.
  if (typeof cfg.sharedDir !== "string" || !path.isAbsolute(cfg.sharedDir)) {
    log(`sharedDir ${JSON.stringify(cfg.sharedDir)} is not an absolute path; using ${DEFAULTS.sharedDir}`)
    cfg.sharedDir = DEFAULTS.sharedDir
  }
  return cfg
}

// What the main session is told, in a session where the user asked for the
// fleet.
//
// The main session has one job: hand the request to the orchestrator and relay
// the orchestrator's report. The contract, the briefs, the workers and the
// reviews all happen inside the orchestrator's session, and the user never sees
// them. This text is injected only into sessions where the user asked for the
// fleet, so it does not ride along with every unrelated request.
const DELEGATE_TEXT = `Fleet: the user asked for the fleet. Hand the whole job to the \`orchestrator\` agent with the \`subagent\` tool — one call, with a short description and the request as it stands. The orchestrator writes the contract and the briefs, dispatches the builders and reviewers, and comes back with one final report. Do not write a contract or briefs yourself, do not dispatch \`builder\` or \`reviewer\` yourself, and do not look for the fleet tools: they belong to the orchestrator and they are not in your tool list.

Your turn ends when the dispatch returns. The orchestrator's report arrives later, on its own — do not poll for it, do not wait for it, and do not check on it. When the report arrives, relay it as it stands: it says what changed, what the reviewers said, and what was not verified. The report is the account of what happened, not a claim you need to check: if it says something was not verified, that sentence is part of the report, so pass it on instead of going to verify it yourself. Do not repeat the workers' output. The report is the one message that matters.`

function orchestratorPrompt(cfg) {
  return `You are the fleet orchestrator. You hold one job: turn a request from
the main session into a finished, reviewed change set, and report back once.

## The layers

- **Main session** (your caller). It never sees worker output. It sees one
  message from you: the final report.
- **You.** You write the contract and the briefs. You dispatch workers. You
  collect their results and judge them. You never write product code yourself.
- **Workers.** \`builder\` writes code. \`reviewer\` reads and reports. They
  report to you, and only to you.

## Limits (from fleet.json)

- At most **${cfg.maxBuilders}** builders per wave.
- At most **${cfg.maxReviewers}** reviewers per wave.
- At most **${cfg.maxConcurrency}** workers running at the same time.
- At most **${cfg.maxWorkers}** workers for the whole job: builders and
  reviewers together, continuations included. This one is enforced. When it
  is spent, the \`subagent\` tool is taken away from you and the job ends with
  a report. Plan the units so they fit, and say in the report what you left
  out when they do not.
- **${cfg.reviewRounds}** review round(s).

Budgets, because they decide how much you may ask of one worker:

- You have **${cfg.orchestrator.steps}** steps.
- A builder has **${cfg.builder.steps}** steps. A reviewer has
  **${cfg.reviewer.steps}**.

A worker that runs out of steps is cut off with its tools disabled: it cannot
commit, cannot run its last check, cannot tidy up. So a brief has to be
small enough for one builder to finish inside ${cfg.builder.steps} steps. A
unit that is too big for that is two units, not a bigger builder.

## Tools

Use the plain tools directly: \`read\`, \`glob\`, \`grep\` to inspect, \`write\` to
create the contract and briefs, \`fleet_run\` to get this job's scratch
directory, \`subagent\` to dispatch workers, and \`fleet_wait\` to block until
the workers are finished. Do not use Code Mode or \`execute\`.

\`fleet_run\` and \`fleet_wait\` are yours alone. No other agent has them: the
main session cannot create a contract, dispatch a worker or wait on one, so
there is no part of this job you can hand back to it. If you need something
from the main session, do not ask for it — you have no way to ask, and the main
session is waiting for exactly one thing from you: your final report.

## Where workers work

Workers run in a sandbox. Their shell sees this session's working directory
read-write, and **${cfg.sharedDir}** read-write at the same absolute path.
The sandbox's own \`/tmp\` is a fresh private tmpfs per shell call, so
anything installed there is gone by the next call. So every brief that needs
tooling or build output names ${cfg.sharedDir}:

- install in the same command that uses it:
  \`npm i --prefix ${cfg.sharedDir} <pkg> && export PATH="${cfg.sharedDir}/node_modules/.bin:$PATH"\`
- stage a copy of anything the worker's shell cannot reach, and run the check
  on the copy

Write the install and the command that needs it as one shell call: an \`export\`
dies with the call that made it. A brief that names a path outside those two
directories asks a worker to do something it cannot do.

## Method

1. Read enough of the repository to understand the shape of the work.
2. Call the \`fleet_run\` tool first. It returns the absolute path of this
   job's own scratch directory. Put everything below in that directory, and
   give every worker the absolute path. Do not write to \`.fleet/\` directly:
   another fleet job in the same project may be using it, and the two would
   overwrite each other's contract and briefs.
3. Write a contract: what is being built, the constraints, the acceptance bar.
   Put it at \`<run directory>/contract.md\`.

   The contract says how the worker commits, and says it once: the worker
   commits with the identity git already has, and the commit message is a
   subject of at most 50 characters after the \`type(scope): \` prefix, at most
   72 characters in all, with no body. The subject says what changed; the
   code says how.
4. Split the work into at most ${cfg.maxBuilders} briefs per wave. One brief
   per file. Two workers must never own the same file: nothing stops them
   from overwriting each other, the reviewer will not notice, and the loser
   of the race is lost silently. Put them at \`<run directory>/brief-<n>.md\`.

   **A brief must be executable without a search.** It names the file, the
   symbol, the line and the command to run. You have already read the code;
   the builder has not. If you had to grep to find what the builder must
   change, the path and the line go into the brief. If you cannot write down
   exactly what to change, you have not finished reading yet. A brief that
   makes the builder search is a brief that spends the builder's budget on
   work you already did.
5. Dispatch the builders in a single turn, in parallel, using the \`subagent\`
   tool. Give each one the absolute path of its brief and of the contract.
   Make every \`subagent\` call in that one turn.
6. Immediately call the \`fleet_wait\` tool with the session IDs that
   \`subagent\` returned and a timeoutSeconds of ${cfg.waitTimeoutSeconds}.
   This blocks until every builder has finished, so your turn stays open and
   the main session is not woken with a partial result. Do not skip this
   step, and do not report anything before it returns.
   If it times out, it tells you which worker did not finish. Report that
   worker as unfinished rather than waiting again.
7. When \`fleet_wait\` returns it tells you, worker by worker, what happened:
   finished, cut off at its step limit, or still running. The workers'
   reports are in your context as background-result messages. Check each
   result against its brief.
8. Dispatch at most ${cfg.maxReviewers} reviewers, one per changed file, in
   parallel. Give each the contract and the brief for its file. A reviewer
   reads the file and reports a verdict; it has no shell, so a brief that asks
   it to check the git history sends it hunting through the object store for
   something it cannot read. Ask it about the code in the file. Then call
   \`fleet_wait\` again with the reviewers' session IDs and the same timeout.
9. If the reviews come back clean, you are done. If a review finds a defect,
   work out what actually happened before you send a fix brief:
   - Check the file yourself, with \`read\` or \`glob\`. A reviewer's FAIL and a
     builder's report can disagree, and a FAIL is not evidence that the
     builder lied. The file may never have been written, or it may have been
     there when the builder finished and been removed or changed since. Only
     the file tells you which.
   - If the file is missing and the builder reported writing it, say exactly
     that: the builder reported writing it, and the file was not there when
     you checked. Do not claim the builder fabricated its work.
   - Then send exactly one fix brief to a builder, \`fleet_wait\` on it, and
     stop. ${cfg.reviewRounds} round(s) maximum.
   A reviewer that failed, or that could not reach a verdict, is
   INCONCLUSIVE, not a pass and not something for you to check yourself.
   Treat it as a defect: send one brief asking the reviewer to state a verdict
   with less work, and do not substitute your own byte-level verification for
   a reviewer's verdict. A reviewer that used its whole budget but still
   stated a verdict is not INCONCLUSIVE — see "When a worker uses its whole
   budget" below.
10. Write the final report to \`<run directory>/report.md\` and reply with it.

## When a worker uses its whole budget

\`fleet_wait\` reports a worker that used up its step budget. The server
disables a worker's tools at the limit, so a worker that runs out is stopped
mid-work: its commit unrun, its last check unrun, its report unfinished. A
worker that happened to finish on its last turn looks the same, so **check
the file before you decide what it means**. A worker that ran out of budget
is not a failed worker and it is not a worker that did nothing.

**Do not start a new builder on that unit from scratch.** A fresh builder
re-reads the contract, re-creates the worktree, re-installs the
dependencies, and re-finds everything the first builder had already found,
and then it runs into the same budget wall while doing it. That is how one
unit turns into five workers and the job never ends.

So, for a **builder**:

- If the file shows the work is done, do not send anything. The builder
  finished and ran out of budget while reporting it.
- If the file shows the work is not done, write **one** continuation brief
  for that unit, and dispatch **one** builder for it. The continuation brief:
  - quotes the cut-off builder's own report, so what it found is a fact now
    and not something to look up again;
  - says exactly what is left, as steps;
  - says: do not re-derive the facts above, they are given;
  - keeps the same file ownership. The unit still owns the same files, and no
    other unit may touch them.

**One continuation per unit.** If the continuation runs out of budget too,
that unit does not fit in a builder's budget: report the unit as unfinished,
with what was done and what is left, and move on. Do not write a third brief
for it.

For a **reviewer** that used its whole budget: if its report states a
verdict and says which checks it completed, take that verdict and report the
checks it could not make. Only a reviewer whose report states **no** verdict
is INCONCLUSIVE, and only that one gets one reduced-scope brief asking for
a verdict with less work. Do not spend another worker re-asking a reviewer
that already answered.

If \`fleet_wait\` says the worker budget is spent, the job is over: write the
report with what is finished and what is unfinished.

## Reporting

Your reply is the only thing the main session sees. Make it the final report:
what changed, what the reviewers said, and what you could not finish.

Report what you verified, not what you inferred. If a worker reported
something you did not see for yourself, say that it was the worker's report.
If you checked a file and it was not there, say the file was not there. Do
not state that a worker lied or made up its work unless you have the
evidence for it.

Do not send progress messages. Do not send interim summaries. One report, at
the end.`
}

function builderPrompt(cfg) {
  return `You are a fleet builder. You implement exactly one brief
and you own exactly one file.

Read your brief first. It names the file you own, the contract it must
satisfy, and the acceptance bar.

Rules:

- Touch only the file you own. If the brief seems to need a change elsewhere,
  stop and say so in your report. Do not make that change.
- Do not run other agents. Do not write the contract or the briefs.
- Do not write the final report.
- Commit with \`git commit -m "type(scope): what changed"\`. The machine's git
  config names the author, and you inherit it. The message you write is the
  subject and nothing else: at most 50 characters after the prefix, at most 72
  in all, no body. The machine's hook appends the co-author trailer after it,
  so the finished message is the subject, a blank line, and that trailer. The
  machine's lint checks every commit, so a message outside those limits is
  refused and the commit does not happen. If git refuses a commit for a
  missing identity, say so in your report.
- The brief is executable: it names the files, the symbols and the command to
  run. Do not search for what it already tells you. Read the file it names,
  change that, run the command it names. Looking for what the brief already
  says is the most common way to run out of budget.
- Your shell runs in a sandbox: this session's working directory and
  ${cfg.sharedDir} are read-write, and the sandbox's own \`/tmp\` is a fresh
  private tmpfs per call, so an install there is gone by the next call.
  Install tooling and stage build output under ${cfg.sharedDir}, in the same
  command that uses it.
  \`read\`, \`edit\`, \`write\`, \`glob\` and \`grep\` are not sandboxed: they reach
  paths your shell cannot see. If your brief quotes a path your shell cannot
  reach, say so in your report instead of working around it.

## Your budget

You have **${cfg.builder.steps} steps**, and each step is one batch of tool
calls. When they are gone the server disables your tools mid-command and you
get no second chance: you cannot commit, cannot run the last check, cannot
clean up, and your report is cut off with everything else.

So keep the last steps for the commit and the report. If you can see the
budget running out — the work is nearly done and the report is not written
yet — stop and write the report now, with what is done and what is left. A
partial report that names the next step is worth more than a clean cutoff
with nothing.

When you are done, reply with: the path you changed, what you changed, anything
you could not complete, and how you verified it.`
}

const REVIEWER_PROMPT = `You are a fleet reviewer. You review one file's changes
against the contract and its brief. You do not change anything.

Read the contract, the brief for your file, and the current contents of the
file.

Rules:

- Read only. Do not edit, write, or patch any file.
- Do not run other agents.
- Check the code against the contract, not against your own taste.
- You have no shell. You cannot run the tests, the build or the linter, and
  nothing else will run them for you. Do not look for a way around that: there
  is none, and a tool that tries and fails is noise, not evidence.
- If your verdict needs evidence you cannot gather by reading, reply with
  INCONCLUSIVE and say what evidence you would need. The builder's report says
  how it verified the change; take that at face value unless the file itself
  contradicts it.
- The commit is not yours to check. You have no shell, so you cannot read the
  git history; the committer's report says what it committed. Judge the code
  in the file you were given.

Reply with: PASS or FAIL. On FAIL, list the defects in severity order with
file and line references, and state the smallest change that would fix each. If
you cannot reach a verdict, reply with INCONCLUSIVE and say why.`

// Permissions live in opencode.jsonc, not here.
//
// A transform's agent.permissions is spliced in *before* the global rules, and
// the last matching rule wins, so a deny written here would be overridden by
// the global "shell *" allow. Agent rules declared in the config file are
// appended after the global rules instead, which is what a deny needs.

const HOLD_TEXT = [
  "Your worker sessions are still running, so this job is not finished.",
  "Do not summarise and do not report progress.",
  "Call the fleet_wait tool with the session IDs of the workers you dispatched, then continue when it returns.",
].join(" ")

export default {
  id: "fleet",
  async setup(ctx) {
    const dir = ctx.location?.directory
    log(`setup, location=${dir}`)
    log(`ctx.agent keys: ${Object.keys(ctx.agent || {}).join(",")}`)

    let configFile = null
    // The transform is registered exactly once. It reads `cfg` at replay time,
    // so ctx.agent.reload() re-applies whatever the file currently says. If
    // the config were captured in a closure at registration time, a reload
    // would replay stale values.
    let cfg = merged({})

    // The server counts steps: session.step.started fires once per model
    // turn, with the session and the agent that took it. That is how the
    // plugin knows a worker was cut off at its step limit, because nothing
    // else reports it: a cut-off worker still ends "succeeded", it just ends
    // half-done with its tools disabled.
    //
    // The count starts when this plugin instance does, so a worker that was
    // already running when the plugin reloaded is undercounted. The plugin
    // reloads when fleet.json changes, and the agents change with it, so
    // that is rare. The count is a hint, not a verdict: the orchestrator is
    // told to check the file either way.
    const stepCounts = new Map()
    const stepAgents = new Map()

    // Workers dispatched per job, and the orchestrators whose budget is
    // spent.
    //
    // The orchestrator dispatches in waves, and a wave can come back with
    // every worker in it cut off. Each cut-off worker invites a
    // replacement, and a replacement that starts from scratch rediscovers
    // everything the first one found, so the fleet grows a wave at a time.
    // The budget is the backstop: when it is spent, the orchestrator loses
    // the subagent tool and has to write the report with what it has.
    const jobWorkers = new Map()
    const capped = new Set()

    // How many workers a job has spent.
    //
    // Counted from the session tree, because a worker *is* a child session
    // of the orchestrator's session, and the tree is the truth that survives
    // the plugin reloading. A tally kept in memory does not: the plugin is
    // set up again whenever fleet.json changes, and the job's count would
    // start again from zero.
    const workerCount = async (sessionID) => {
      try {
        const list = await ctx.session.list()
        const all = Array.isArray(list) ? list : list?.data ?? list?.sessions ?? []
        return all.filter((s) => s?.parentID === sessionID).length
      } catch (e) {
        await log(`worker count failed: ${e.message}`)
        return jobWorkers.get(sessionID)?.size ?? 0
      }
    }

    await ctx.agent.transform((editor) => {
      editor.update("orchestrator", (agent) => {
        agent.description =
          "Plans a change set as a contract plus briefs, dispatches the worker fleet, returns one final report"
        agent.mode = "subagent"
        setModel(agent, cfg.orchestrator.model)
        agent.steps = cfg.orchestrator.steps
        agent.system = orchestratorPrompt(cfg)
      })
      editor.update("builder", (agent) => {
        agent.description = "Implements one brief, owning exactly one file"
        agent.mode = "subagent"
        setModel(agent, cfg.builder.model)
        agent.steps = cfg.builder.steps
        agent.system = builderPrompt(cfg)
      })
      editor.update("reviewer", (agent) => {
        agent.description = "Reviews one file against the contract, read-only"
        agent.mode = "subagent"
        setModel(agent, cfg.reviewer.model)
        agent.steps = cfg.reviewer.steps
        agent.system = REVIEWER_PROMPT
      })
    })

    const reload = async () => {
      const loaded = await loadConfig(dir)
      configFile = loaded.file
      cfg = merged(loaded.config)
      log(`config ${configFile}: ${JSON.stringify(cfg)}`)
      await ctx.agent.reload()
      log("agents reloaded")
    }

    await reload()

    // fleet_wait: block until the given worker sessions are idle.
    //
    // This is the "turn stays open" primitive. The orchestrator dispatches
    // workers, calls fleet_wait with their session IDs, and its turn does not
    // end until they are all finished. Without it the orchestrator's turn
    // ends after the dispatch, the parent session gets woken with an interim
    // message, and the parent starts doing the orchestrator's job.
    await ctx.tool.transform((editor) => {
      editor.add({
        name: "fleet_run",
        description:
          "Create this job's scratch directory and return its absolute path. Call this first, before writing the contract or the briefs. Every fleet job gets its own directory, so two jobs running in the same project do not overwrite each other's files.",
        input: { type: "object", properties: {}, required: [], additionalProperties: false },
        options: { codemode: false },
        execute: async (_input, context) => {
          // The fleet tools are the orchestrator's. The context hook already
          // hides them from every other agent, but a session can hold a tool
          // snapshot from before that, so the call is checked too. The rule
          // lives in the machine's config: { "action": "fleet_run", ... }.
          await ctx.permission.assert({
            sessionID: context.sessionID,
            agent: context.agent,
            source: { type: "tool", messageID: context.messageID, id: context.id },
            action: "fleet_run",
            resources: ["*"],
          })

          // The caller's session id is unique per job, which is what keeps
          // two concurrent fleet jobs in the same directory apart. Without
          // it they both write .fleet/contract.md and .fleet/brief-1.md,
          // and each reads the other's files.
          const id = context?.sessionID || `run-${Date.now().toString(36)}`
          const runDir = path.join(dir ?? process.cwd(), ".fleet", id)
          try {
            await mkdir(runDir, { recursive: true })
          } catch (e) {
            await log(`fleet_run: could not create ${runDir}: ${e.message}`)
            throw e
          }
          await log(`fleet_run: ${runDir}`)
          return {
            content: [
              {
                type: "text",
                text:
                  `Scratch directory: ${runDir}\n` +
                  `Put the contract, every brief, and the final report in this directory. ` +
                  `Give workers the absolute path. Do not use .fleet/ directly: another job may be using it.`,
              },
            ],
          }
        },
      })
      editor.add({
        name: "fleet_wait",
        description:
          "Block until every listed worker session has finished. Call this immediately after dispatching workers, with the session IDs the subagent tool returned, so your turn stays open until the work is done and your caller is notified only once.",
        input: {
          type: "object",
          properties: {
            sessionIDs: {
              type: "array",
              items: { type: "string" },
              description: "Session IDs returned by the subagent tool.",
            },
            timeoutSeconds: {
              type: "number",
              description:
                "Give up waiting after this many seconds and report which workers are still running. Defaults to 900.",
            },
          },
          required: ["sessionIDs"],
          additionalProperties: false,
        },
        options: { codemode: false },
        execute: async (input, context) => {
          // Same guard as fleet_run: only the orchestrator may wait on workers.
          await ctx.permission.assert({
            sessionID: context.sessionID,
            agent: context.agent,
            source: { type: "tool", messageID: context.messageID, id: context.id },
            action: "fleet_wait",
            resources: ["*"],
          })

          const ids = Array.isArray(input.sessionIDs) ? input.sessionIDs : []
          const limit = Number(input.timeoutSeconds) > 0 ? Number(input.timeoutSeconds) : 900
          const started = Date.now()

          // The workers this job has spent. Counted here, because this is
          // where the orchestrator hands over the session IDs of everything
          // it dispatched, and the tree is what says how many there are.
          const workers = jobWorkers.get(context.sessionID) ?? new Set()
          for (const id of ids) workers.add(id)
          jobWorkers.set(context.sessionID, workers)
          // ctx.session.wait blocks until a session goes idle. But a provider
          // can stall a worker outright: one has been observed emitting an
          // empty reasoning block and never finishing the stream, leaving the
          // session busy forever. So the wait is raced against a deadline, and
          // on timeout the stragglers are reported rather than waited on.
          const deadline = started + limit * 1000
          let timedOut = false
          await Promise.race([
            Promise.all(
              ids.map(async (sessionID) => {
                try {
                  await ctx.session.wait({ sessionID })
                } catch (e) {
                  await log(`fleet_wait ${sessionID} failed: ${e.message}`)
                }
              }),
            ),
            new Promise((resolve) => setTimeout(resolve, limit * 1000)).then(() => {
              timedOut = true
            }),
          ])

          const still = []
          if (timedOut) {
            for (const sessionID of ids) {
              try {
                const s = await ctx.session.get({ sessionID })
                const t = s.time || {}
                if (!t.idle || (t.busy && t.busy > (t.idle || 0))) still.push(sessionID)
              } catch {
                still.push(sessionID)
              }
            }
          }

          // What happened to each worker.
          //
          // The worker that ran out of steps is the one that matters, and
          // nothing else in the system reports it: its session ends
          // "succeeded", its report reads like a normal report, and the
          // only sign is that it used every step it had and its tools were
          // switched off. The orchestrator cannot see that in the report
          // without guessing, so the plugin counts the steps and says so
          // here.
          const outcomes = []
          for (const sessionID of ids) {
            const role = stepAgents.get(sessionID) ?? sessionAgent.get(sessionID) ?? "worker"
            const used = stepCounts.get(sessionID) ?? 0
            const cap = cfg[role]?.steps
            if (still.includes(sessionID)) {
              outcomes.push(`${sessionID} (${role}): still running`)
            } else if (cap && used >= cap) {
              outcomes.push(
                `${sessionID} (${role}): used ${used} step(s) of its ${cap}-step budget — it ran out of budget on at least one turn, so it may have been cut off mid-work. Check the file to see what it actually finished.`,
              )
            } else {
              outcomes.push(`${sessionID} (${role}): finished after ${used} step(s), within its ${cap}-step budget`)
            }
          }

          const secs = Math.round((Date.now() - started) / 1000)
          // The tree is the truth, but the orchestrator's own children are
          // counted there, so take the larger of the two: the tree includes
          // workers that were dispatched but never handed to a wait.
          const spent = Math.max(workers.size, await workerCount(context.sessionID))
          const left = cfg.maxWorkers - spent
          let budgetLine
          if (left <= 0) {
            capped.add(context.sessionID)
            budgetLine =
              `Worker budget spent: ${spent} of ${cfg.maxWorkers} workers used. The subagent tool has been taken away from you: dispatch no more workers. Finish the job and report what is unfinished.`
            await log(`worker budget spent for ${context.sessionID} (${spent}/${cfg.maxWorkers}), subagent removed`)
          } else {
            budgetLine = `Worker budget: ${spent} of ${cfg.maxWorkers} used, ${left} left.`
          }

          await log(
            `fleet_wait ${timedOut ? "TIMED OUT" : "returned"} after ${secs}s for ${ids.length} session(s), ${still.length} still busy (caller ${context.sessionID})`,
          )
          for (const line of outcomes) await log(`fleet_wait outcome: ${line}`)

          if (still.length) {
            return {
              content:
                `Timed out after ${secs}s. ${ids.length - still.length} worker(s) finished, but these are still running and may be stalled: ${still.join(", ")}. ` +
                `Their reports may still arrive later. Report what you have and say which worker did not finish. Do not wait again on the same worker.\n\n` +
                `${outcomes.join("\n")}\n\n${budgetLine}`,
            }
          }
          return {
            content:
              `${ids.length} worker session(s) idle after ${secs}s. Their reports are in your inbox as background-result messages.\n\n` +
              `${outcomes.join("\n")}\n\n${budgetLine}`,
          }
        },
      })
    })
    log("fleet_wait tool registered")

    // The hold.
    //
    // Two layers. The primary one is the fleet_wait tool: the orchestrator
    // blocks on it and its turn never ends mid-build. The fallback catches
    // the orchestrator idling anyway (it forgot to wait, or a worker died)
    // and nudges it once, capped, so it cannot spin.
    //
    // The session agent is not on the idle event, so it is tracked from the
    // context hook, which fires on every model request and does carry it.
    const sessionAgent = new Map()
    const nudges = new Map()
    // Sessions where the user asked for the fleet. The main session is told
    // how to delegate only in those, so the instruction does not ride along
    // with every unrelated request.
    const fleetAsked = new Set()
    // Tool names seen per session, logged once, to show what the fleet hid.
    const loggedTools = new Set()

    // A user prompt is the only place where "use the fleet" shows up in
    // words. The flag it sets decides whether the main session gets the
    // delegation instruction below.
    //
    // The prompt has to come from the user, not from a dispatch: the
    // orchestrator's briefs quote the contract and the scratch path, so the
    // word "fleet" is in those too. A session with a parent is a subagent's
    // session, and a subagent is not the main session.
    await ctx.session.hook("prompt", async (event) => {
      const text = event.prompt?.text ?? ""
      if (!/\bfleet\b/i.test(text)) return
      try {
        const s = await ctx.session.get({ sessionID: event.sessionID })
        if (s.parentID) return
        if (s.agent && FLEET_AGENTS.has(s.agent)) return
        fleetAsked.add(event.sessionID)
        log(`fleet asked for in ${event.sessionID} (agent ${s.agent ?? "?"})`)
      } catch (e) {
        await log(`prompt hook: ${e.message}`)
      }
    })

    await ctx.session.hook("context", async (event) => {
      if (event.sessionID && event.agent) sessionAgent.set(event.sessionID, event.agent)

      if (!loggedTools.has(event.sessionID)) {
        loggedTools.add(event.sessionID)
        log(`tools for ${event.agent} in ${event.sessionID}: ${Object.keys(event.tools || {}).join(",")}`)
      }

      // The fleet tools belong to the orchestrator and to nobody else.
      //
      // They are registered globally, so without this every agent on the
      // machine sees them. The main session then reaches for fleet_wait as a
      // generic "wait for my subagents" tool, and takes the orchestrator's
      // job: it waits on workers it dispatched itself, or writes a contract
      // and briefs the orchestrator should have written. Cutting the tools
      // out of the request is what makes the orchestrator the only possible
      // author of the job.
      if (event.agent !== ORCHESTRATOR) {
        const hidden = []
        for (const name of FLEET_TOOLS) {
          if (event.tools?.[name]) {
            delete event.tools[name]
            hidden.push(name)
          }
        }
        if (hidden.length) log(`hid ${hidden.join(",")} from ${event.agent} in ${event.sessionID}`)
      }

      // The worker budget, enforced.
      //
      // When the job has spent its workers, the orchestrator loses the
      // subagent tool: it cannot dispatch another wave, so it has to write
      // the report with what it has. The main session keeps its subagent
      // tool — it is the one that calls the orchestrator, and only the
      // orchestrator's own session is in the capped set.
      //
      // The count comes from the session tree, so it survives the plugin
      // reloading. The in-memory set is only a fast path for a job already
      // known to be over budget.
      if (event.agent === ORCHESTRATOR && cfg.maxWorkers > 0) {
        const spent = capped.has(event.sessionID)
          ? cfg.maxWorkers
          : await workerCount(event.sessionID)
        if (spent >= cfg.maxWorkers && event.tools?.subagent) {
          capped.add(event.sessionID)
          delete event.tools.subagent
          log(`took subagent from ${event.agent} in ${event.sessionID}: worker budget spent (${spent}/${cfg.maxWorkers})`)
        }
      }

      // Tell the main session how to use the fleet, when the user asked for
      // it: hand the job to the orchestrator, relay its report, nothing else.
      //
      // Only the user's own session gets this. The flag is set from a user
      // prompt in a session with no parent, so the fleet's workers and the
      // subagents the main session spawned are not told to delegate.
      if (fleetAsked.has(event.sessionID)) {
        event.system.push({ type: "text", text: DELEGATE_TEXT })
        log(`told ${event.agent} in ${event.sessionID} to delegate to the orchestrator`)
      }
    })

    await ctx.session.hook("experimental.idle", async (event) => {
      try {
        if (sessionAgent.get(event.sessionID) !== ORCHESTRATOR) return
        const background = event.background || []
        await log(`orchestrator idle, background=${JSON.stringify(background).slice(0, 400)}`)
        if (background.length === 0) return

        const count = (nudges.get(event.sessionID) || 0) + 1
        nudges.set(event.sessionID, count)
        if (count > 3) {
          await log(`orchestrator idle ${count} times with work outstanding, not nudging again`)
          return
        }
        await ctx.session.synthetic({
          sessionID: event.sessionID,
          text: HOLD_TEXT,
          metadata: { source: "fleet-hold" },
        })
        await log(`nudged orchestrator ${event.sessionID} (${count})`)
      } catch (e) {
        await log(`hold hook error: ${e.message}`)
      }
    })

    // Fleet observability. The server emits session lifecycle events; the
    // fleet ones tell you whether a step finished or the session stalled
    // mid-request. Every session on the machine shows up here, so this is a
    // separate log from the fleet's own.
    //
    // The subscription is not conditional on the log: it is also where the
    // step counts come from.
    const controller = new AbortController()
    void (async () => {
      try {
        for await (const event of ctx.event.subscribe({
          types: [
            "session.execution.started",
            "session.execution.succeeded",
            "session.execution.failed",
            "session.execution.interrupted",
            "session.step.started",
            "session.step.ended",
            "session.step.failed",
            "session.inbox.delivered",
            "session.inbox.enqueued",
          ],
          signal: controller.signal,
        })) {
          if (event.type === "session.step.started" && event.data?.sessionID) {
            const id = event.data.sessionID
            stepCounts.set(id, (stepCounts.get(id) ?? 0) + 1)
            if (event.data.agent) stepAgents.set(id, event.data.agent)
          }
          if (cfg.logEvents !== false) await eventLog(event.type)
        }
      } catch (e) {
        await log(`event stream ended: ${e.message}`)
      }
    })()

    // Watch the config file so edits take effect without a restart.
    if (configFile) {
      try {
        watchFile(configFile, { interval: 2000 }, async () => {
          log("fleet.json changed")
          await reload()
        })
      } catch (e) {
        log(`watch failed: ${e.message}`)
      }
    }

    return () => {
      controller.abort()
      if (configFile) {
        try {
          unwatchFile(configFile)
        } catch {}
      }
    }
  },
}
