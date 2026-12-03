// /ink-on and /ink-off: load and unload the local Inkling 2 Mini model.
//
// The model runs in its own systemd user unit (inkling.service) and serves an
// OpenAI-compatible endpoint on 127.0.0.1:18089. Turning it on means
// starting that unit, which takes the weights from disk into VRAM; turning
// it off means stopping it, which is the only way to actually release the
// ~12 GB the model holds on the card.
//
// Both commands go through the ink-on / ink-off scripts in ~/bin rather than
// calling systemctl directly, so the behaviour is identical whether it is
// triggered from here or from a terminal.
//
// A TUI plugin rather than a markdown command on purpose: a markdown command
// submits a prompt to the model, which is exactly what you do not want when
// the model is the thing being switched off. A slash command in the TUI runs
// immediately and locally, with no model involved.

import { Plugin } from "@opencode/plugin/tui"
import { execFile } from "node:child_process"
import os from "node:os"
import path from "node:path"

// The ink-on / ink-off scripts live in ~/bin by default. Override the
// directory with INKLING_BIN_DIR, or point each script at an absolute path
// with INKLING_ON / INKLING_OFF.
const BIN = process.env.INKLING_BIN_DIR ?? path.join(os.homedir(), "bin")
const TIMEOUT_MS = 240_000

function scriptPath(name: string) {
  const override = process.env[name === "ink-on" ? "INKLING_ON" : "INKLING_OFF"]
  return override ?? path.join(BIN, name)
}

function runScript(name, args) {
  return new Promise((resolve) => {
    execFile(
      scriptPath(name),
      args,
      { timeout: TIMEOUT_MS, encoding: "utf8" },
      (error, stdout, stderr) => {
        resolve({
          code: error ? (error.code ?? 1) : 0,
          stdout: stdout ?? "",
          stderr: stderr ?? "",
          failed: Boolean(error),
          killed: Boolean(error?.killed),
        })
      },
    )
  })
}

// The scripts print "status=<state>" lines; the human-readable text goes to
// stderr. Pull the fields out of stdout so the toast can quote them.
function parseFields(stdout) {
  const fields = {}
  for (const line of stdout.split("\n")) {
    const match = /^([a-z_]+)=(.*)$/.exec(line.trim())
    if (match) fields[match[1]] = match[2]
  }
  return fields
}

function lastUsefulLine(stderr) {
  const lines = stderr
    .split("\n")
    .map((line) => line.trim())
    .filter(Boolean)
  return lines.length ? lines[lines.length - 1] : ""
}

function vramSummary(fields) {
  if (!fields.vram_used || !fields.vram_total) return ""
  return ` VRAM ${fields.vram_used}/${fields.vram_total} MB.`
}

export default Plugin.define({
  id: "inkling",

  setup(context) {
    const toast = (message, variant = "success", title = "Inkling") =>
      context.ui.toast.show({ title, message, variant, duration: 8000 })

    async function on() {
      toast("Loading Inkling onto the GPU, this takes a moment...", "info")
      const result = await runScript("ink-on", [])
      const fields = parseFields(result.stdout)

      if (result.failed) {
        const reason = result.killed
          ? "Timed out."
          : lastUsefulLine(result.stderr) || "The command failed."
        toast(`Could not load Inkling. ${reason}`, "error")
        return
      }

      if (fields.status === "already-running") {
        toast(`Already running.${vramSummary(fields)}`, "info")
        return
      }

      const seconds = fields.elapsed ? `${fields.elapsed}s` : "a moment"
      toast(`Loaded in ${seconds}.${vramSummary(fields)}`, "success")
    }

    async function off() {
      toast("Unloading Inkling and freeing the VRAM...", "info")
      const result = await runScript("ink-off", [])
      const fields = parseFields(result.stdout)

      if (result.failed) {
        const reason = result.killed
          ? "Timed out."
          : lastUsefulLine(result.stderr) || "The command failed."
        toast(`Could not unload Inkling. ${reason}`, "error")
        return
      }

      if (fields.status === "already-stopped") {
        toast("Already stopped, nothing to free.", "info")
        return
      }

      toast(`Unloaded.${vramSummary(fields)} The GPU is free for games.`, "success")
    }

    context.keymap.layer(() => ({
      mode: "global",
      commands: [
        {
          id: "inkling.on",
          title: "Inkling: load the model onto the GPU",
          description: "Start the local Inkling 2 Mini model and load it into VRAM",
          palette: true,
          slash: { name: "ink-on" },
          run: on,
        },
        {
          id: "inkling.off",
          title: "Inkling: unload the model and free the VRAM",
          description: "Stop the local Inkling 2 Mini model and give the GPU memory back",
          palette: true,
          slash: { name: "ink-off" },
          run: off,
        },
      ],
    }))
  },
})
