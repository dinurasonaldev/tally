// Checks Tally on its own silent copy, apart from your real sessions: node test.mjs [picture.png]
import { spawn, spawnSync } from "node:child_process";
import fs from "node:fs"; import os from "node:os"; import path from "node:path";
import { fileURLToPath } from "node:url";
const HERE = path.dirname(fileURLToPath(import.meta.url));
const DIR = fs.mkdtempSync(path.join(os.tmpdir(), "tally-test-"));
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
let failed = 0;
const check = (what, got, want) => { const ok = JSON.stringify(got) === JSON.stringify(want); if (!ok) failed++; console.log(ok ? "PASS" : "FAIL", what, ok ? "" : `got ${JSON.stringify(got)}, wanted ${JSON.stringify(want)}`); };
const keeper = spawn("sleep", ["100"]);  // stands in for the claude process
const fire = (session_id, hook_event_name, more = {}, env = {}) => {
  const r = spawnSync("node", [path.join(HERE, "hook.js")], { input: JSON.stringify({ session_id, hook_event_name, cwd: HERE, ...more }), encoding: "utf8",
    env: { ...process.env, TALLY_DIR: DIR, CLAUDE_PROJECT_DIR: HERE, CLAUDE_PID: String(keeper.pid), ...env } });
  if (r.stdout || r.status) { failed++; console.log("FAIL hook printed or errored", r.stdout, r.status); }
};
const view = () => JSON.parse(fs.readFileSync(path.join(DIR, "view.json")));
const status = (id) => view().find((s) => s.id === id)?.status;
const ASK = "Needs your answer", DONE = "Done, waiting for you", WORK = "Working";
const app = spawn(path.join(HERE, "Tally.app/Contents/MacOS/Tally"), [], { env: { ...process.env, TALLY_DIR: DIR }, stdio: "inherit" });
try {
  for (let i = 0; i < 80 && !fs.existsSync(path.join(DIR, "view.json")); i++) await sleep(100);  // first start can be slow
  const esc = (at) => JSON.stringify({ type: "user", timestamp: new Date(at).toISOString(), message: { content: [{ type: "text", text: "[Request interrupted by user]" }] } }) + "\n";
  const chat = path.join(DIR, "chat.jsonl");
  fs.writeFileSync(chat, esc(Date.now() - 60000) + JSON.stringify({ type: "ai-title", aiTitle: "Redesign the shop page" }) + "\n");
  const call = { tool_name: "Edit", tool_input: { file_path: "/secret-path", b: 1 } };
  fire("idle", "SessionStart");
  fire("work", "UserPromptSubmit", { prompt: "secret-prompt", transcript_path: chat });
  fire("done", "UserPromptSubmit"); fire("done", "Stop");
  fire("fail", "UserPromptSubmit"); fire("fail", "StopFailure");
  fire("ask", "UserPromptSubmit"); fire("ask", "PermissionRequest", call); fire("ask", "PreToolUse", { tool_name: "Read" });
  fire("outside", "UserPromptSubmit", {}, { CLAUDE_PROJECT_DIR: os.homedir() });
  fire("sibling", "UserPromptSubmit", {}, { CLAUDE_PROJECT_DIR: path.dirname(path.dirname(HERE)) });
  await sleep(1500);
  check("unused background session stays hidden", status("idle"), undefined);
  check("working, older Esc ignored", status("work"), WORK);
  check("title comes from the chat", view().find((s) => s.id === "work").name, "Redesign the shop page");
  check("finished", status("done"), DONE);
  check("stopped by an error", status("fail"), DONE);
  check("asking, even while another tool starts", status("ask"), ASK);
  check("sessions outside the folder are ignored", [status("outside"), status("sibling")], [undefined, undefined]);
  check("order", view().map((s) => s.status), [ASK, DONE, DONE, WORK]);
  check("nothing recorded for outside sessions", fs.readdirSync(DIR).filter((f) => /outside|sibling/.test(f)), []);
  check("no prompts or tool details stored", fs.readdirSync(DIR).filter((f) => f.endsWith(".log")).some((f) => /secret/.test(fs.readFileSync(path.join(DIR, f)))), false);
  if (process.argv[2]) { fs.writeFileSync(path.join(DIR, "picture-please"), ""); await sleep(1200); fs.copyFileSync(path.join(DIR, "picture.png"), process.argv[2]); }
  const drag = async (right, top, dx, dy) => {
    const out = path.join(DIR, "dragged.json"); fs.rmSync(out, { force: true });
    fs.writeFileSync(path.join(DIR, "drag.tmp"), JSON.stringify({ right, top, dx, dy })); fs.renameSync(path.join(DIR, "drag.tmp"), path.join(DIR, "drag.json"));
    for (let i = 0; i < 20 && !fs.existsSync(out); i++) await sleep(100);
    const r = JSON.parse(fs.readFileSync(out)); return [Math.round(r.dx), Math.round(r.dy), r.pressed];
  };
  check("drag from the title", await drag(200, 20, -300, -120), [-300, -120, false]);
  check("drag from a session row", await drag(180, 70, -2500, 90), [-2500, 90, false]);
  check("drag that starts on the shrink button doesn't press it", await drag(20, 20, 150, -60), [150, -60, false]);
  check("a click on the shrink button still works", await drag(20, 20, 0, 0), [0, 0, true]);
  check("and clicking it again expands", (await drag(17, 21, 0, 0))[2], true);
  check("a shaky click still counts as a click", (await drag(20, 20, 2, 1))[2], true);
  fire("ask", "PostToolUse", { tool_name: "Edit", tool_input: { b: 1, file_path: "/secret-path" } });
  fs.appendFileSync(chat, esc(Date.now()));
  fire("done", "SessionEnd");
  await sleep(1300);
  check("answered", status("ask"), WORK);
  check("Esc", status("work"), DONE);
  check("closed session leaves", status("done"), undefined);
  keeper.kill("SIGKILL"); await sleep(1300);
  check("killed sessions leave", view(), []);
} catch (e) { failed++; console.log("FAIL", e); }
app.kill(); keeper.kill();
fs.rmSync(DIR, { recursive: true, force: true });
console.log(failed ? `${failed} failed` : "All passed"); process.exit(failed ? 1 : 0);
