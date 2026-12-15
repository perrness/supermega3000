# Agent Workspace

A native macOS workspace for an interactive shell, OpenAI Codex CLI or GitHub
Copilot CLI. M1 has **one attached terminal**. The sidebar entries are local
examples; selecting one does not start or stop a process.

## Build and run

Use macOS 14 or later, Swift 6 with Apple's Command Line Tools or Xcode, and a
recent tmux (3.3 or later recommended). If needed, install the developer tools
with `xcode-select --install` and tmux with `brew install tmux`. Use a login
shell that accepts `-il` and `-ilc`, such as zsh, bash or fish.

From the directory containing `Package.swift`:

```sh
command -v tmux
make test
make run
```

`make run` builds and opens `.build/Agent Workspace.app`. `make app` only
builds it. Quit the previous instance before rebuilding. `swift run AgentWorkspace`
is also available for development without wrapping the executable in an app.
The app includes its terminal assets; no npm setup, Node runtime, server, API
key or full Xcode installation is needed for the app itself.

Use your existing [Codex](https://developers.openai.com/codex/cli/) and
[Copilot](https://github.com/github/copilot-cli) installations. Each CLI has
its own prerequisites and sign-in. Check `codex --version` or `copilot --version`
in your normal shell. Neither CLI is required for **Shell**. If a tool is
missing, put its executable on the login shell's PATH, not just behind an
alias. Finder's PATH can differ from your terminal's.

## Use the terminal

1. Click the folder path (Command-O), choose a trusted folder, then choose
   **Shell**, **Codex** or **GitHub Copilot**. Click **Start** or press
   Command-Return. The CLI controls its own prompts and permissions.
2. Scroll with the wheel or trackpad. Press `q` to leave tmux copy mode.
   Hold Option while dragging to select terminal text, then use Command-C.
   Command-V uses xterm's paste handling. Control-C goes to the process.
   Shift-Return sends Control-J for multiline input in the agent launch modes.
   Control-B is the tmux prefix; press it twice to send it through.
3. **Stop** asks for confirmation and ends the session for every attached
   client. **Closing the window or quitting detaches instead.** The process
   can keep running. Normal shell or CLI exit ends its pane.

Before quitting, use **Copy Attach Command** and save the command or run it
in a separate terminal, including Ghostty. It looks like
`tmux -L aw-UUID attach-session -t workspace`. Control-B then `d` detaches
that client. The app does not yet track or restore detached sessions.

If you lost the command, the `aw-` socket labels are normally in
`/tmp/tmux-<your numeric user ID>/` (or below `TMUX_TMPDIR`). Substitute
the exact label in `tmux -L aw-UUID list-sessions` before attaching. A
leftover socket file does not mean the server is still running.

## Verification

`make test` runs Swift Testing, including real PTY I/O. The tmux exit test
runs when tmux is on PATH. Neither provider account nor UI automation
permissions are required. See the [investigation](.agent/investigation.md)
for the exact live checks and tested versions.

Remaining manual checks on your Mac:

- Pick a protected folder using the native panel, check macOS permission
  handling, and switch sidebar entries during a running command. Compare
  `stty size` (rows, columns) with the footer (columns, rows) after resizing.
- Try your keyboard layout, dead keys/IME, trackpad, Option-drag and real
  Command-C/V across apps, including a harmless multiline paste.
- In each signed-in CLI, check editing, Shift-Return, a harmless request,
  cancellation and an approval **decline** in a disposable directory. Test
  any provider-specific shortcuts you rely on. Account-backed turns and tool
  approvals were not exercised during M1 verification.
- Use the copied command in your preferred terminal before and after quitting.
  Exit the session when finished. The app has no dedicated Ghostty launcher.

[Product vision](docs/product-vision.md) · [Architecture and limitations](docs/architecture.md) · [Roadmap](docs/roadmap.md)
