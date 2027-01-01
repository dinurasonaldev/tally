<img src="docs/icon.png" width="120" alt="Tally icon: a robot looking over a terminal window">

# Tally

A small floating window for your Mac that shows which Claude Code sessions need you.

<img src="docs/preview.png" width="310" alt="Tally showing four sessions: one needs an answer, one is done, two are working">

| Status | Meaning |
|---|---|
| **Needs your answer** | Claude is asking for permission or has a question. Plays a sound. |
| **Done, waiting for you** | Claude has finished |
| **Working** | Nothing to do yet |

Sessions that need you go to the top. The ↗ button opens the session: the exact VS Code chat or Terminal tab. Other terminal apps just come to the front. The speaker mutes the sound and the arrow shrinks the window to one row.

The × closes Tally, not your sessions. It stays closed while you keep chatting and comes back with the first message of a new session. To open it sooner, double-click `Tally.app` in the `tally` folder.

Drag the window from anywhere to move it, on any screen. It remembers its spot.

Tally only shows status. It can't approve, answer or change anything in Claude Code.

## Install

You need a Mac with macOS 13 or newer, [Claude Code](https://code.claude.com/docs), [Node.js](https://nodejs.org) 18 or newer, and Apple's command line tools (`xcode-select --install`).

**Tally only watches projects in the folder you put it in.** So go to the folder that holds your projects first:

```bash
cd ~/path/to/your/projects
git clone https://github.com/dinurasonaldev/tally.git
cd tally
./install.sh
```

Then start a Claude Code session in any project in that folder and send a message.

- The first time you press ↗, macOS may ask if Tally can control Terminal. Tally uses this only to find and select the right tab. If you say no, ↗ just brings Terminal to the front.
- Don't move or rename the `tally` folder. If you do, run `./install.sh` again.
- Tally opens when you use Claude Code and quits about a minute after the last session closes.

Update: `git pull && ./install.sh`

## Remove

```bash
./uninstall.sh
```

Then delete the `tally` folder.

## Privacy

- No internet or network code, no analytics, no login item.
- It adds hooks to `~/.claude/settings.json`. They check the folder first and ignore sessions anywhere else. Your other settings stay as they are.
- The hooks write event names, times, tool names, and project and chat file paths to a private temp folder. They never save your prompts, commands or code.
- The app reads Claude Code's own chat files on your Mac, for session titles and to notice when you press Esc.

## Good to know

- Tested on macOS 27 with Claude Code 2.1.358. Older versions should work but haven't been tested.
- Run the tests with `./build.sh && node test.mjs`.
- This is an independent project. It isn't made or endorsed by Anthropic.

## License

[MIT](LICENSE)
