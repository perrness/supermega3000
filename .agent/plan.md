# M1 implementation plan

1. Create a macOS 14+ SwiftPM executable and Swift Testing target. Bundle only
   the pinned xterm.js, fit add-on, CSS, licenses, local page and tmux config.
   Provide local launch instructions without a distribution pipeline.
2. Implement launch validation and executable resolution: selected directory,
   inherited shell and PATH, login startup fallback, missing/non-executable
   tools, isolation from parent tmux and safe argument boundaries.
3. Connect one private tmux client to a Darwin PTY. Handle initial geometry,
   resize, nonblocking reads/writes, partial writes, termination and cleanup.
   Keep detach separate from explicit session destruction. Do not infer an
   agent's state from its display.
4. Wire a restricted WebKit renderer to the byte stream. Check fit, focus,
   keyboard input, scrolling, Unicode, clipboard, multiline and alternate
   screen behavior. Preserve the session across view/context changes.
5. Add a native single-window SwiftUI shell with clearly local task examples,
   directory selection, program choice, Start/Stop and actionable errors.
6. Test launch decisions, missing dependencies, unsafe-looking paths and
   dimensions. Exercise the real terminal and process lifetime, build and
   launch locally, and attempt safe interaction with both real CLIs. Record
   evidence separately from manual checks and blockers.

Acceptance is a runnable native application with a real usable shell, both CLI
launch paths, correct resizing and input, graceful errors, passing deterministic
tests and documented limitations. A successful build or `--version` is not
interactive verification. No Jira, worktrees, workflow engine, persistence
layer, session browser, provider orchestration or release automation in M1.
