<img src="docs/icon.png" width="120" alt="Tally icon: a robot looking over a terminal window">

# Tally

Small pop-ups on your Mac when a Claude Code session needs you. The rest of the time it's just an icon in the menu bar.

<img src="docs/preview.png" width="310" alt="The Tally list with four sessions: one needs an answer, two are done, one is working">

| Status | Meaning | Pop-up |
|---|---|---|
| **Needs your answer** | Claude is asking for permission or has a question. Plays a sound. | Stays until you answer, open or dismiss it |
| **Done, waiting for you** | Claude has finished | Leaves after 6 seconds |
| **Working** | Nothing to do yet | None |

Each session gets its own pop-up at the top right. Click it to open the session: the exact VS Code chat or Terminal tab. Other terminal apps just come to the front. The × dismisses it.

The time next to the title is how long the job has been running since your message. When it's done, it's how long it took.

There's no pop-up for a session you're already looking at. Tally can tell exactly which Terminal tab you're on once you've allowed it to control Terminal (see below). In other apps, or without that permission, it skips the pop-up only if the app is in front and has just one session.

The number in the menu bar is how many sessions are waiting for you. Click the icon or press **⌥⌘T** in any app to show or hide the full list. Click a session in it to open that session. While Tally is open, other apps can't use that shortcut.

The speaker in the list mutes the sound. The power button closes Tally, not your sessions. It stays closed while you keep chatting and comes back with the first message of a new session. To open it sooner, double-click `Tally.app` in the `tally` folder.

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

- The first time you open a Terminal session from Tally, macOS may ask if Tally can control Terminal. Tally uses this only to see which tab is selected and to select the right one. If you say no, it just brings Terminal to the front.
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
