#!/usr/bin/env node
// Tally hook. Claude Code runs this when something happens in a session inside the folder
// that contains this one. It adds one small line to a private temp file that the widget reads.
// It records what happened and when: never your prompts, code, commands or Claude's replies.
// It always prints nothing, so it can't approve, block or change anything.
"use strict";
const fs = require("fs");
const path = require("path");
const crypto = require("crypto");
const { execFileSync, spawn } = require("child_process");

const KIND = {
  SessionStart: "start", UserPromptSubmit: "prompt", PreToolUse: "pre", PostToolUse: "post", PostToolUseFailure: "post",
  PermissionRequest: "ask", Notification: "note", Stop: "stop", StopFailure: "stop", SessionEnd: "end",
};
const ALLOWED = fs.realpathSync(process.env.TALLY_ROOT || path.join(__dirname, ".."));

function inside(dir) {
  try { dir = fs.realpathSync(dir); } catch { return false; }
  return dir === ALLOWED || dir.startsWith(ALLOWED + path.sep);
}

// A fingerprint of the tool call, to match a prompt with its result without storing the call itself.
function fingerprint(d) {
  const sorted = (v) => Array.isArray(v) ? v.map(sorted)
    : v && typeof v === "object" ? Object.fromEntries(Object.keys(v).sort().map((k) => [k, sorted(v[k])])) : v;
  return crypto.createHash("sha256").update(d.tool_name + JSON.stringify(sorted(d.tool_input || {}))).digest("hex").slice(0, 16);
}

function main() {
  const d = JSON.parse(fs.readFileSync(0, "utf8"));
  const kind = KIND[d.hook_event_name];
  const project = process.env.CLAUDE_PROJECT_DIR || d.cwd;
  if (!kind || !project || !inside(project) || !/^[\w-]{1,80}$/.test(d.session_id || "")) return;

  const line = { kind, at: Date.now() / 1000, project, pid: Number(process.env.CLAUDE_PID) || 0,
                 via: process.env.CLAUDE_CODE_ENTRYPOINT || "", app: process.env.__CFBundleIdentifier || "",
                 transcript: d.transcript_path || "" };
  if (kind === "ask" || kind === "post") { line.call = fingerprint(d); line.tool = d.tool_name; }
  if (kind === "note") line.note = d.notification_type || "";

  const dir = process.env.TALLY_DIR
    || path.join(execFileSync("/usr/bin/getconf", ["DARWIN_USER_TEMP_DIR"], { encoding: "utf8" }).trim(), "tally");
  fs.mkdirSync(dir, { recursive: true, mode: 0o700 });
  fs.appendFileSync(path.join(dir, d.session_id + ".log"), JSON.stringify(line) + "\n", { mode: 0o600 });

  // Wake the widget (does nothing if it's already open).
  if (kind !== "start" && kind !== "prompt") return;
  let closed = null;  // sessions that were around when you pressed ×
  try { closed = fs.readFileSync(path.join(dir, "closed"), "utf8").split("\n"); } catch {}
  if (closed && (kind === "start" || closed.includes(d.session_id))) return;  // stay closed until a new session's first message
  if (process.env.TALLY_DIR) return fs.appendFileSync(path.join(dir, "woken"), d.session_id + "\n");  // test copy
  spawn("/usr/bin/open", ["-g", path.join(__dirname, "Tally.app")], { detached: true, stdio: "ignore" }).unref();
}

try { main(); } catch {}
process.exitCode = 0;
