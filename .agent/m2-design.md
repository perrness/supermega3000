# M2 design: persistent local sessions

M1 already leaves the pane in tmux. Keep its private `aw-<UUID>` servers,
one `workspace` session per server, PTY client, and local xterm.js renderer.
The unit of persistence is a **live tmux session**, not a transcript or a
provider conversation.

- Create detached at the fitted grid and set session options in the same
  tmux command sequence. Store a versioned ownership marker matching the
  socket UUID, a known local task, program, and original absolute directory
  (base64 for lossless framing). Use the same attach-only path for new and
  existing sessions. A disposable probe confirmed that `set-option` and
  `if-shell -F` need the pane target `=workspace:`, whereas `attach-session`
  and `kill-session` accept the exact session target `=workspace`.
- Enumerate only candidate sockets under the user's tmux directory. Ask
  tmux without starting a server; validate the exact live session and all
  metadata. Recheck ownership in tmux for attach/stop. No index to go stale,
  environment dump, or saved terminal data. The cost is a query per candidate
  and no record after exit/reboot. Unmarked M1 sessions remain manual-only.
- Task rows select launch context; session rows resume existing processes.
  Keep one visible terminal. Give each attachment a fresh view and connection
  ID, including when returning to the same session. This trades a local page
  load for isolation of queued xterm writes, keyboard events, and PTY exits.
  Fit and focus before connecting. Refresh on launch, foreground, client
  exit and explicit request. Show connection state, never inferred CLI state.
- Detach on switch, renderer loss, and quit. Confirm Stop and Restart against
  the selected identity. Validate launch prerequisites before ending the old
  session; a restart gets a new UUID. Never retry a launch automatically.
- Ghostty's macOS help recommends `open -na ... --args`, not direct CLI
  launch. Use Launch Services' new-instance equivalent and `-e` with separate
  arguments (no shell expansion per `+explain-config initial-command`).
  Attach without evicting clients. Keep Copy Attach Command independent.

Verify with disposable sockets, two interactive shells across reattachment
and relaunch, external clients and exits, failed and successful restart,
renderer and input checks, and only unauthenticated CLI startup prompts.

## Verification on macOS 26.7.3 arm64

Swift 6.4, tmux 3.8a. `make test` passed 12 tests (M1 baseline: 8), including
unmarked and mismatched ownership, stale callbacks, two clients, missing
shell and moved-directory preflight, and isolated restart/stop. `make app`
and `make run` succeeded; Launch Services reported the packaged app finished
launching. Swift formatting, JS syntax and plist checks passed. The Command
Line Tools linker still warns about unused Xcode search paths.

A temporary in-process driver exercised the same SwiftUI app in visible
windows across separate launches, using private `TMUX_TMPDIR` roots. The
driver, test sessions and temporary CLI state were removed.

| Check | Observation |
| --- | --- |
| Two `/bin/sh` sessions | LOCAL-01: `echo $$` = `33033`, `m2var=alpha`. LOCAL-02: `33055`, `m2var=bravo`. Both values and PIDs survived sidebar switches, rapid switching, quit (zero attached clients) and reopening. Injecting the renderer-failure callback, reloading and resuming also preserved the shell. |
| Interaction | Command-Return, AppKit key events, focus after switches, private pasteboard copy and multiline paste worked. `stty size` followed the fitted grid from 22 x 86 to 31 x 105 (rows x columns). Wheel events scrolled 15 lines in tmux; `q` returned to the shell. |
| External clients | Ghostty 1.4.0 joined the same server alongside `xterm-256color` as `xterm-ghostty`. It stayed attached through app detach/resume. Simulated missing bundle lookup showed the fallback. A second PTY running the copied command via zsh typed into the original shell. |
| Destructive actions | Restart changed only `33033` to `33194` and cleared its local variable. Stop left `33055` and `bravo` intact. External `exit` removed that session without relaunch. Separate AppKit clicks verified Detach, Resume, and both cancel and confirm for Restart and Stop. |
| Providers | Shell `33256` and Copilot 1.0.126 `33276` survived switching and app relaunch. Up/Down moved the folder-trust prompt selection before and after. Codex was not installed; the missing-tool error was verified, not its interactive UI. No trust, sign-in, approval or paid work was submitted. |

Physical keyboard/IME, cross-app clipboard, trackpad, protected folders,
authenticated provider turns and other macOS versions remain manual checks.
