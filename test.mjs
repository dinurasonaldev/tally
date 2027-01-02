// Checks Tally on its own silent copy, apart from your real sessions: node test.mjs [cards.png] [list.png]
import { spawn, spawnSync } from "node:child_process";
import fs from "node:fs"; import os from "node:os"; import path from "node:path";
import { fileURLToPath } from "node:url";
const HERE = path.dirname(fileURLToPath(import.meta.url));
const DIR = fs.mkdtempSync(path.join(os.tmpdir(), "tally-test-"));
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const PART = process.env.TALLY_PART;  // "cards" or "app" runs half, so both can run at once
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
const open = () => spawn(path.join(HERE, "Tally.app/Contents/MacOS/Tally"), [], { env: { ...process.env, TALLY_DIR: DIR }, stdio: "inherit" });
let app = open();
try {
  for (let i = 0; i < 80 && !fs.existsSync(path.join(DIR, "view.json")); i++) await sleep(100);  // first start can be slow
  const esc = (at) => JSON.stringify({ type: "user", timestamp: new Date(at).toISOString(), message: { content: [{ type: "text", text: "[Request interrupted by user]" }] } }) + "\n";
  const chat = path.join(DIR, "chat.jsonl");
  fs.writeFileSync(chat, esc(Date.now() - 60000) + JSON.stringify({ type: "ai-title", aiTitle: "Redesign the shop page" }) + "\n");
  const call = { tool_name: "Edit", tool_input: { file_path: "/secret-path", b: 1 } };
  fire("idle", "SessionStart");
  const before = Date.now() / 1000 - 1736;  // a job that started 28m 56s ago
  fs.writeFileSync(path.join(DIR, "work.log"), JSON.stringify({ kind: "prompt", at: before, project: HERE, pid: keeper.pid }) + "\n");
  fire("work", "UserPromptSubmit", { prompt: "secret-prompt", transcript_path: chat });
  fire("done", "UserPromptSubmit"); fire("done", "Stop");
  fire("fail", "UserPromptSubmit"); fire("fail", "StopFailure");
  const chat2 = path.join(DIR, "chat2.jsonl");
  fs.writeFileSync(chat2, JSON.stringify({ type: "ai-title", aiTitle: "Changes to existing components" }) + "\n");
  fs.writeFileSync(path.join(DIR, "ask.log"), JSON.stringify({ kind: "prompt", at: before, project: HERE, pid: keeper.pid }) + "\n");
  fire("ask", "UserPromptSubmit", { transcript_path: chat2 }); fire("ask", "PermissionRequest", call); fire("ask", "PreToolUse", { tool_name: "Read" });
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
  const row = (id) => view().find((s) => s.id === id), now = Date.now() / 1000;
  check("time runs from the first message, even if you add another", [Math.abs(row("ask").started - before) < 0.01, row("ask").finished], [true, 0]);
  check("but starts again after Esc", now - row("work").started < 30, true);
  check("time stops when it's done", row("done").finished > row("done").started && row("done").finished < now, true);
  const cards = () => JSON.parse(fs.readFileSync(path.join(DIR, "cards.json"))).sort();
  const act = async (what) => {
    const out = path.join(DIR, "clicked.json"); fs.rmSync(out, { force: true });
    fs.writeFileSync(path.join(DIR, "click.tmp"), JSON.stringify(what)); fs.renameSync(path.join(DIR, "click.tmp"), path.join(DIR, "click.json"));
    for (let i = 0; i < 30 && !fs.existsSync(out); i++) await sleep(100);
    return JSON.parse(fs.readFileSync(out));
  };
  const picture = async (to) => { if (!to) return; fs.writeFileSync(path.join(DIR, "picture-please"), ""); await sleep(1200); fs.copyFileSync(path.join(DIR, "picture.png"), to); };
  const opened = () => { try { return fs.readFileSync(path.join(DIR, "opened"), "utf8"); } catch { return null; } };
  if (PART !== "app") {
  check("a card for each one that needs you, none for the working one", cards(), ["ask", "done", "fail"]);
  await picture(process.argv[2]);
  await sleep(6000);
  check("done cards leave after 6 seconds, the question stays", cards(), ["ask"]);
  const one = await act({ right: 150, top: 32 });
  check("clicking a card opens its session", opened(), "ask");
  check("and the card goes away", [cards(), one.cards], [[], false]);
  fire("ask", "Notification", { notification_type: "permission_prompt" }); await sleep(1200);
  check("the same question doesn't pop up twice", cards(), []);
  fire("ask", "PermissionRequest", { tool_name: "Write" }); await sleep(1200);
  check("a new question does", cards(), ["ask"]);
  await act({ right: 20, top: 32 });
  check("x on a card dismisses it", cards(), []);
  fs.writeFileSync(path.join(DIR, "looking"), "seen");
  fire("seen", "UserPromptSubmit"); fire("seen", "Stop"); await sleep(1200);
  check("no card for a session you're looking at", [cards(), status("seen")], [[], DONE]);
  fire("seen", "UserPromptSubmit"); fire("seen", "PermissionRequest", call); await sleep(1200);
  check("not for its question either", cards(), []);
  fs.rmSync(path.join(DIR, "looking")); await sleep(2800);
  check("unless you leave without answering", cards(), ["seen"]);
  fire("seen", "PostToolUse", call); await sleep(1200);
  check("answering removes the card", [cards(), status("seen")], [[], WORK]);
  fire("seen", "SessionEnd"); await sleep(800);
  }
  if (PART !== "cards") {
  check("sending a message doesn't open the list", (await act({ reopen: 1 })).list, false);
  check("the list opens", (await act({ toggle: 1 })).list, true);
  await picture(process.argv[3]);
  fs.rmSync(path.join(DIR, "opened"), { force: true });
  check("opening a session from the list hides the list", [(await act({ right: 28, top: 70 })).list, opened()], [false, "ask"]);
  fs.rmSync(path.join(DIR, "opened")); await act({ toggle: 1 });
  check("so does clicking anywhere on its row", [(await act({ right: 200, top: 70 })).list, opened()], [false, "ask"]);
  await act({ toggle: 1 });
  const woken = () => { try { return fs.readFileSync(path.join(DIR, "woken"), "utf8").trim().split("\n"); } catch { return []; } };
  check("messages wake Tally", woken().includes("work"), true);
  fs.rmSync(path.join(DIR, "woken"));
  const quit = new Promise((r) => app.once("exit", () => r(true)));
  act({ right: 20, top: 20 }).catch(() => {});
  check("the power button closes Tally", await Promise.race([quit, sleep(3000).then(() => false)]), true);
  check("and leaves the sessions alone", keeper.exitCode === null && keeper.signalCode === null, true);
  fire("work", "UserPromptSubmit", { transcript_path: chat }); fire("new", "SessionStart");
  check("stays closed while you keep chatting", woken(), []);
  fire("new", "UserPromptSubmit");
  check("a new session brings it back", woken(), ["new"]);
  fs.rmSync(path.join(DIR, "view.json")); app = open();
  for (let i = 0; i < 80 && !fs.existsSync(path.join(DIR, "view.json")); i++) await sleep(100);
  check("everything is still there", view().map((s) => s.id).sort(), ["ask", "done", "fail", "new", "work"]);
  check("and it opens normally again", fs.existsSync(path.join(DIR, "closed")), false);
  fire("ask", "PostToolUse", { tool_name: "Edit", tool_input: { b: 1, file_path: "/secret-path" } }); fire("ask", "PostToolUse", { tool_name: "Write" });
  fs.appendFileSync(chat, esc(Date.now()));
  fire("done", "SessionEnd");
  await sleep(1300);
  check("answered", status("ask"), WORK);
  check("Esc", status("work"), DONE);
  check("closed session leaves", status("done"), undefined);
  keeper.kill("SIGKILL"); await sleep(1300);
  check("killed sessions leave", view(), []);
  }
} catch (e) { failed++; console.log("FAIL", e); }
app.kill(); keeper.kill();
fs.rmSync(DIR, { recursive: true, force: true });
console.log(failed ? `${failed} failed` : "All passed"); process.exit(failed ? 1 : 0);
