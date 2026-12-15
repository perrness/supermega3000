# M1 investigation

## Starting point

The workspace was empty, with no Git metadata, Swift project, instructions,
tests or conventions to preserve. The development machine reported macOS
26.7.3 arm64, Swift 6.4 and Command Line Tools (no full Xcode), tmux 3.8a
and Copilot CLI 1.0.126. `codex --version` failed; neither zsh nor fish
found it. The Command Line Tools include the Swift Testing framework for
SwiftPM, even though a bare `swift -e 'import Testing'` did not resolve it.

## Findings before implementation

- Independent public API research found no documented Apple terminal-emulator
  view. Use public SwiftUI/AppKit hosting and local WebKit, not Terminal.app
  automation. [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm) has an
  AppKit view, selection, colors and a local PTY view. It is explicitly excluded;
  its API transition and [accessibility issue](https://github.com/migueldeicaza/SwiftTerm/issues/12)
  would also require evaluation.
- xterm.js provides VT emulation, keyboard and mouse reports, alternate buffers,
  selection, Unicode decoding and fit support. It needs an actual PTY, output
  backpressure and a restricted local page. Upstream reports for
  [dead keys](https://github.com/xtermjs/xterm.js/issues/5894) and
  [Korean IME](https://github.com/xtermjs/xterm.js/issues/6284) warrant manual
  checks, not a blanket compatibility claim.
- A disposable Swift `openpty` + `Process` probe opened `/bin/sh -i` inside a
  private tmux session. `tty` returned a slave device and `stty size` returned
  27 x 87 for a 28 x 87 outer PTY with the default status line. The outer
  foreground process group was 0; explicit `SIGWINCH` after `TIOCSWINSZ`
  triggered a redraw. Disable the tmux status line and check the actual pane size.
- Local `man tmux` confirms that multiple shell-command arguments are executed
  directly. A separate `-L` server and `-f` config isolate the app. Do not pass
  arbitrary directory names as tmux formats. `infocmp` found `xterm-256color`
  and `tmux-256color`. The tmux client uses the alternate screen, so xterm
  scrollback alone is insufficient; use tmux mouse and history support.
- The inherited shell was fish, while the account shell was zsh. Both found
  Homebrew tools via `-ilc`; a minimal GUI-like PATH was different before
  startup. Interactive login startup also worked with bash and null stdin,
  with a job-control warning. GUI launches cannot assume terminal PATH or
  assume that dotfiles never block. Preserve user configuration and auth.
- [Codex CLI](https://developers.openai.com/codex/cli/) starts a TUI with
  `codex`, not `codex exec`. Copilot's local CLI help describes interactive
  `copilot`, `/help`, Ctrl-J multiline, Escape to reject a permission prompt
  and Ctrl-D to leave an empty prompt. Both need terminal response bytes,
  resize and raw input, not line-based stdout. These are documentation findings,
  not verification of either agent inside this app.
- The developer app launches local programs with user privileges, subject to
  macOS privacy protections. Keep the file URL, navigation, message and
  pasteboard boundaries small. Never grant provider permissions or treat output
  as structured status. See [architecture](../docs/architecture.md).

## Implementation and verification evidence

On the machine above, `make run` built and opened the final `.app` through
Launch Services. The CLI-only SDK lacked the SwiftUI `@State` macro plugin,
so `WorkspaceView` uses the public `SwiftUI.State` property wrapper through
a typealias. The test target uses the bundled Swift Testing framework;
`make test` adds its plugin path when present in standalone Command Line
Tools. The linker reported unused Xcode search paths on this installation.

`make test` passed **8 tests**. The launch cases exercise PATH fallback,
directory and shell checks, non-executable tools, nested tmux isolation and
paths with spaces and shell/tmux metacharacters. The I/O cases cover invalid
geometry, a real shell, input, resize, exit/output ordering, a 128 KiB paste
with a delayed consumer, and tmux cleanup after `exit 7`. Swift formatting,
JavaScript syntax and Info.plist checks passed.

Temporary in-process probes drove the actual SwiftUI app and real processes
with AppKit key events, a private pasteboard and WebKit snapshots. Inspecting
only the xterm buffer in a hidden test window was insufficient: WebKit had
not painted the rows. The following checks used visible app windows. The
probes, snapshots, temporary CLI and test sessions were removed afterwards.

| Path | Observed |
| --- | --- |
| Shell | Started zsh with Command-Return from a minimal PATH and a noisy login profile. `pwd` preserved the selected path with spaces, a quote and `#()`. A typed character, Return, Escape, Control-C, Command-A, Unicode, red ANSI output, selection, private pasteboard copy and multiline paste worked. |
| Display | A resize changed `stty size` from 31 x 108 to 21 x 83 in agreement with the fitted grid. Wheel events moved back 20 lines in tmux history. A transient alternate screen restored the prior content. Light and dark snapshots showed rendered text. The Edit menu exposed enabled Copy and Paste actions. |
| Lifetime | A second PTY client reattached to the original pane after detach. Quitting the actual app left an unattached session with the expected shell output. Explicit Stop ended test sessions. A failed-shell-exit hang with `remain-on-exit failed` was reproduced, fixed by removing that setting and covered by a regression test. |
| Missing executable | With no `codex`, launch returned an actionable PATH error. Shell could then start and exit normally without restarting the app. |
| OpenAI Codex CLI | Used a temporary official `@openai/codex@0.177.4-darwin-arm64` binary with isolated `CODEX_HOME`. The rendered sign-in menu visibly moved from ChatGPT to Device Code on Down and back on Up. No sign-in was performed. Codex was not installed globally. |
| GitHub Copilot CLI | The installed `copilot` 1.0.126 launched with isolated CLI state, including through fish. Up/Down moved the highlight in the folder-trust prompt. No trust was granted. |

These are startup and interaction checks, not end-to-end authenticated agent
verification. No model prompts, tool approvals or repository work were
submitted. See the [manual checks](../README.md#verification) for account,
physical keyboard, system clipboard, folder permission and external-terminal
coverage still needed. Other macOS versions and Intel Macs were not tested.
