# Architecture: terminal foundation

## Decision

Use a SwiftPM macOS executable, SwiftUI `NavigationSplitView`, AppKit folder
selection and a single `WKWebView` hosted by `NSViewRepresentable`. Swift owns
launch decisions, the PTY, errors and controls. Only the terminal surface is
web-rendered. No local server, runtime asset downloads, Node runtime for the
app, or JavaScript application framework.

I found no documented public AppKit or SwiftUI control for embedding Terminal.app
or a VT emulator. A PTY transports bytes; it does not draw a screen. Scripting
Terminal.app would control another window, not embed it. SwiftTerm offers an
AppKit terminal and local process support, but is excluded by the product
constraints. No private frameworks, custom emulator or external terminal
installation are used for rendering.

```
SwiftUI window -> one terminal controller
                     |                          local machine
    WKWebView        |       Darwin PTY         isolated tmux server
    xterm.js  <->  Swift  <->  tmux client  <->  pane PTY  <->  shell or CLI
```

## Session boundary

M1 attaches **one** client at a time. Each launch uses a fresh, app-generated
`tmux -L` socket label and one named session. An app-owned tmux configuration
keeps bindings, sizing, colors and scrollback predictable without changing the
user's default server or config. The pane has a real controlling terminal and
job control. The renderer never owns the shell or agent. Task selection changes
context only. A stopped client is not evidence that the agent completed work.

Closing the window or losing the client detaches, not kills, the pane. The
developer can copy a `tmux ... attach-session` command for another terminal.
Explicit Stop targets only that launch's session; normal program exit is
handled by tmux. Detached sessions can consume resources until ended, and do
not survive reboot. No saved session index, automatic reconnection, task/session
mapping, multi-session UI or Ghostty launcher yet.

`TerminalController` tracks the local client's connection, not the agent.
`PTYClient` waits for both the child's exit and output drain. tmux's default
pane cleanup also applies to nonzero exits; retaining failed panes can leave a
dead interactive shell attached indefinitely. When the client exits, tmux may
clear its alternate screen and leave a socket file. To diagnose a CLI that
exits immediately, run it from Shell so the parent shell stays open.

## Process and environment

- Use `Foundation.Process` with a real Darwin `openpty` pair for the tmux
  client. This avoids running Swift or Objective-C in a post-fork child. Connect
  all three standard streams to the slave, close the parent's slave and use
  nonblocking I/O on the master. Foundation manages the direct child; tmux
  owns the independent pane process.
- Set the starting size before spawning. Fit to WebKit layout with the xterm fit
  add-on; propagate positive cell dimensions with `TIOCSWINSZ` and explicitly
  notify the client with `SIGWINCH`. The outer PTY need not be the client's
  controlling terminal. Use `xterm-256color` outside, `tmux-256color` inside,
  UTF-8 and tmux history/mouse support.
- `TerminalLaunch` uses `SHELL`, falling back to the account shell and then
  zsh. Finder does not necessarily inherit an interactive shell's PATH. Try
  inherited absolute PATH entries first. If a tool is missing, run a bounded
  five-second login probe off the main thread, with null stdin, to read PATH
  after a NUL marker. No other environment variables need to be dumped.
  Run the real interactive login shell in the pane. For an agent, the fixed
  command `exec "$AGENT_WORKSPACE_CLI"` uses its resolved executable path
  from the environment, with no prompt or permission overrides. Shell startup
  is user code; it may run twice, depend on a TTY or change directories.
  Shell aliases are not standalone executables.
- Pass the chosen working directory through the process API, not shell text or
  a tmux format. Use argument arrays, fixed commands and data values, never
  interpolated titles, prompts, paths or issue text. Do not read CLI credential
  stores or forward terminal output to a service.

## Renderer and trust

Bundle the MIT-licensed `@xterm/xterm` **6.0.0** (JS and CSS) and
`@xterm/addon-fit` **0.11.0** (JS) with their upstream licenses. Only these
browser artifacts are needed. Review upstream releases, verify npm package
integrity, update the pair together and repeat keyboard, resize and agent
checks before upgrading. They are dependencies with access to sensitive
terminal input; pinning avoids drift, not maintenance. WebKit is updated by
macOS. tmux and each CLI are separately maintained user installations.

The npm archives were verified against registry integrity values before
extracting `lib/xterm.js`, `css/xterm.css`, `lib/addon-fit.js` and the two
`LICENSE` files into `Sources/AgentWorkspace/Resources/Terminal/{xterm,fit}`.

| npm archive | SHA-256 |
| --- | --- |
| `xterm-xterm-6.0.0.tgz` | `908e66e04af6c8dc6b00dd3b54de088e2e81e5ed866284fd6c2fb3c2d1c7a3f6` |
| `xterm-addon-fit-0.11.0.tgz` | `26003b4517a132b64e4ff228fd88a5fda3fff5e606c76093f6dcff772e9ecec0` |

Load the local page with read access limited to its asset directory, a
nonpersistent web data store, restrictive CSP and navigation policy. Only the
main terminal frame can deliver input and geometry. Pass output as bytes via
base64 and structured `callAsyncJavaScript` arguments, never as executable
source or HTML. xterm decodes the byte stream across chunk boundaries. Bound
outstanding output using its write callback. Pass keystrokes, paste and
terminal responses back to the PTY, including binary mouse reports. Only
user-initiated copy/paste accesses the system pasteboard. tmux's clipboard
integration is off. `TerminalDisplay` explicitly sends AppKit's effective
appearance to the page; WebKit media queries alone did not follow a window's
dark appearance override during testing.

This local developer app is not App Sandbox isolation. Commands have the
user's normal permissions and macOS privacy controls still apply. Select
trusted folders, review CLI approval prompts and grant only required file
access. No Accessibility, Screen Recording, Automation or Full Disk Access is
needed for normal terminal operation. Existing CLIs may require their own
network, runtime, account and permissions.

## Limitations and references

tmux mediates escape sequences, alternate buffers, prefix keys and mouse
selection. Terminal features, IME/dead keys, font widths and modified Return
depend on WebKit, tmux and the CLI versions; test the actual combination.
Renderer failure is separate from session exit. A future lifecycle integration
must evaluate provider hooks and structured events rather than scrape the TUI.

- Apple: [openpty](https://developer.apple.com/library/archive/documentation/System/Conceptual/ManPages_iPhoneOS/man3/openpty.3.html), [NSViewRepresentable](https://developer.apple.com/documentation/swiftui/nsviewrepresentable), [WKWebView](https://developer.apple.com/documentation/webkit/wkwebview), [message handlers](https://developer.apple.com/documentation/webkit/wkscriptmessagehandler)
- xterm.js: [API](https://xtermjs.org/docs/api/terminal/classes/terminal/), [security](https://xtermjs.org/docs/guides/security/), [flow control](https://xtermjs.org/docs/guides/flowcontrol/)
- tmux: [manual](https://man.openbsd.org/tmux), [TERM guidance](https://github.com/tmux/tmux/wiki/FAQ)
