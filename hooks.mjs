// Adds or removes Tally's hooks in ~/.claude/settings.json and leaves everything else alone.
//   node hooks.mjs add | remove | print
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

const HERE = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.dirname(HERE);
const FILE = process.env.TALLY_SETTINGS || path.join(os.homedir(), ".claude", "settings.json");
const OURS = /\/tally[^/]*\/hook\.js/;  // also matches "tally-main" from a ZIP download
const EVENTS = ["SessionStart", "UserPromptSubmit", "PreToolUse", "PostToolUse", "PostToolUseFailure",
                "PermissionRequest", "Notification", "Stop", "StopFailure", "SessionEnd"];
const q = (s) => `'${s.replaceAll("'", `'\\''`)}'`;
const node = process.env.TALLY_NODE || process.execPath;
// The folder check comes first, in the shell: for any other folder nothing else runs.
const command = `case "$CLAUDE_PROJECT_DIR/" in ${q(ROOT)}/*) [ -f ${q(path.join(HERE, "hook.js"))} ] && ${q(node)} ${q(path.join(HERE, "hook.js"))};; esac; exit 0`;
const entry = () => ({ hooks: [{ type: "command", command, timeout: 5 }] });

const mode = process.argv[2];
if (mode === "print") {
  console.log(JSON.stringify({ hooks: Object.fromEntries(EVENTS.map((e) => [e, [entry()]])) }));
} else if (mode === "add" || mode === "remove") {
  const raw = fs.existsSync(FILE) ? fs.readFileSync(FILE, "utf8") : "";
  const settings = raw.trim() ? JSON.parse(raw) : {};  // invalid JSON stops here, with nothing changed
  const hooks = settings.hooks || {};
  for (const [event, groups] of Object.entries(hooks)) {
    const kept = groups.map((g) => ({ g, hooks: (g.hooks || []).filter((h) => !OURS.test(String(h.command))) }))
      .filter((x) => x.hooks.length || !(x.g.hooks || []).length).map((x) => ({ ...x.g, ...(x.g.hooks ? { hooks: x.hooks } : {}) }));
    if (kept.length) hooks[event] = kept; else delete hooks[event];
  }
  if (mode === "add") for (const e of EVENTS) (hooks[e] ||= []).push(entry());
  if (Object.keys(hooks).length) settings.hooks = hooks; else delete settings.hooks;
  const tmp = FILE + ".tally-tmp";
  fs.writeFileSync(tmp, JSON.stringify(settings, null, 2) + "\n", { mode: raw ? fs.statSync(FILE).mode & 0o777 : 0o600 });
  fs.renameSync(tmp, FILE);
  console.log(mode === "add" ? `Hooks added for ${EVENTS.length} events.` : "Hooks removed.");
} else {
  console.error("usage: node hooks.mjs add | remove | print");
  process.exit(2);
}
