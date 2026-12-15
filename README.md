# Agent Workspace

A native macOS workspace for an interactive shell, OpenAI Codex CLI or GitHub
Copilot CLI. **M2** keeps multiple independent sessions running in tmux with
one terminal visible in the app. The tasks are local examples, not issue data.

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

## Start, switch and return

1. Select a task such as **LOCAL-01**. Click the folder path (Command-O),
   choose a trusted folder and select **Shell**, **Codex** or **GitHub
   Copilot**. Click **Start** or press Command-Return. The CLI controls its
   own prompts and permissions.
2. Select **LOCAL-02** to start another session. Selecting a task opens the
   launch controls; it never launches or kills a process. Each session gets
   its own row under its task, with a short ID and connection state.
3. Select a **session row** to switch to that running process. **Detach**
   disconnects just the app; **Resume** reconnects. Switching, closing the
   window, quitting and losing the display leave the pane running.
4. Reopen the app and select a discovered session to return to it. Use
   **Refresh Sessions** (Command-R) to reconcile external changes. The app
   also checks when it becomes active and when a client exits. It never
   relaunches an exited shell or agent.

**Stop** ends only the selected session, for *all* connected terminals.
**Restart** checks the original folder, shell and tools first, then ends that
session and starts a fresh process with a new ID. It does not resume a CLI
conversation. Both actions require confirmation. If a folder or CLI has gone
away you can still attach to a running session with tmux. Detached processes
use resources until they exit or are stopped. Sessions do not survive reboot.

Scroll with the wheel or trackpad; press `q` to leave tmux copy mode.
Option-drag selects text for Command-C. Command-V uses xterm's paste handling.
Control-C goes to the process. Shift-Return sends Control-J in agent launch
modes. Control-B is the tmux prefix; press it twice to send it through.

## Use the same pane in another terminal

**Open in Ghostty** opens a new instance of the optional macOS app. Or use
**Copy Attach Command** and paste it in a shell with tmux on PATH. Both
clients can type into the same pane; neither evicts the other. Control-B
then `d` detaches that client. Clients can affect the shared pane size.

Discovery uses the current user's tmux directory under `/tmp` or
`TMUX_TMPDIR`. If you customize `TMUX_TMPDIR`, use the same short absolute
path on relaunch and in the shell running a copied command. A socket file
alone does not establish ownership or liveness.

**M1 sessions are unmarked** and are deliberately not imported. Use your
saved command, or look for the original `aw-` label in the `tmux-<numeric
user ID>` directory under that root. After identifying your own label,
substitute it for `aw-UUID` below:

```sh
tmux -N -L aw-UUID list-sessions
tmux -N -L aw-UUID attach-session -t '=workspace'
```

## Verification

`make test` runs Swift Testing, including real PTY I/O. With tmux on PATH
it also runs isolated session, reconciliation, switching, exit and restart
tests on private sockets. No provider account or UI automation permissions
are required. See the [M2 design and verification](.agent/m2-design.md)
and [M1 investigation](.agent/investigation.md) for live checks and versions.

Remaining manual checks on your Mac:

- Pick a protected folder using the native panel, check macOS permission
  handling and try your own login shell setup.
- Try your keyboard layout, dead keys/IME, trackpad, Option-drag and real
  Command-C/V across apps, including a harmless multiline paste.
- In each signed-in CLI, check editing, Shift-Return, a harmless request,
  cancellation and an approval **decline** in a disposable directory. Test
  any provider-specific shortcuts you rely on. Account-backed turns and tool
  approvals were not exercised during verification.

[Product vision](docs/product-vision.md) · [Architecture and limitations](docs/architecture.md) · [Roadmap](docs/roadmap.md)
