# Agent Workspace: implement M6 - Agent lifecycle

Implement **M6 only** in this checkout. Read the repository instructions,
[README](../README.md), [product vision](../docs/product-vision.md),
[roadmap](../docs/roadmap.md), [architecture](../docs/architecture.md),
[M2 sessions](m2-design.md), [M3 Jira](m3-design.md),
[M4 Git workspaces](m4-design.md) and [M5 workflows](m5-design.md).
`investigation.md` and `plan.md` describe M1. Keep the earlier records;
write your findings in `.agent/m6-design.md`.

**Success looks like this:** I have two agents working on different tasks.
Without switching terminals I can tell which one needs my attention, which
is still working and when the app simply doesn't know. I can see what
evidence supports that status. When a turn ends I can check the actual
results for the right workflow attempt. An agent saying "done" cannot
approve a plan, prove a successful implementation or start the next stage.
My existing CLIs and freeform shells still work without lifecycle support.

## Starting point

M5 landed in `c99e05c` with 47 tests passing in nine suites on macOS. Check
the current tree and run the baseline; don't reset to that commit. This is
a local macOS 14+ SwiftPM app. Under `Sources/AgentWorkspace/`:

- `TerminalLaunch` starts the installed interactive `codex` or `copilot`
  in a login shell. `SessionManager` discovers live, private tmux sessions.
  `WorkspaceSession.id` lasts for that session. Restart creates a new ID;
  Resume reattaches and does **not** resume a provider conversation by ID.
- `TerminalController.phase` and `connectionID` describe the app's current
  attachment. `PTYClient` and `TerminalView` transport and render terminal
  bytes. Detaching, switching, losing WebKit or quitting can leave the
  agent running. Another client, including Ghostty, can use the same pane.
- `WorkspaceView` groups sessions by `WorkspaceTask.id`. A task can have
  several sessions and runs. `WorkflowController`, `WorkflowRun` and
  `WorkflowStore` own independent runs, attempts, versioned Markdown and
  approvals. M5's **Copy Prompt** proves neither delivery nor submission.
  The workflow currently has no implicit session or worktree target.
- `JiraController` owns optional, read-only issue context. `WorkspaceStore`
  and `GitWorkspaces.swift` protect local checkouts. Neither is an agent
  event store. Keep one visible terminal and the optional native inspector.

## Investigate and plan before implementing

Start read-only. Trace launch, discovery, attachment, task switching, exit,
relaunch and M5's review gates. Run `make test`. Research **OpenAI Codex
CLI and GitHub Copilot CLI separately** using current first-party docs,
release notes, installed version/help where available and safe, isolated
probes. Don't assume a capability of an SDK, headless command, IDE or
remote agent is available in the interactive CLI running inside tmux.

Before changing code, tests, dependencies or provider configuration, write
`.agent/m6-design.md`:

1. Record sources, versions and a capability matrix for each provider:
   structured events, hooks, session/turn identity, waiting for input or
   permission, completion, cancellation, errors, reconnect and replay.
   Describe setup, trust requirements, payload sensitivity and what each
   signal actually proves. Distinguish documented, observed, simulated,
   unsupported and unknown behavior.
2. Compare viable approaches and trade-offs, including no integration.
   Explain the chosen UI, data flow, state transitions, correlation rules,
   independent checks, recovery and cleanup. Include a worked event sequence
   with a late event after retry or restart. Justify any new dependency.
3. Critically review the design. How could the app show a false success,
   attribute work to the wrong attempt, expose private content or disrupt a
   live CLI? Give an ordered implementation and verification plan with the
   affected components, risks and observable checks for each step.

Summarize the plan for the developer, then proceed autonomously. Ask only
for a significant architectural or data-safety decision or a genuine blocker.

## Required behavior

1. **Report capabilities honestly.** Implement a working integration for
   each provider with a safe, supported interactive signal. Show when
   observation is off, unavailable or only partial, why, and how to recover.
   Never invent flags, events or provider parity. If neither provider has a
   usable path, show the evidence and raise the blocker rather than shipping
   a simulator as the feature or silently replacing interactive mode.
2. **Show status per session.** Keep connection state, agent activity and
   workflow progress distinct. Use compact, accessible native labels in the
   sidebar and selected workspace. Show working, waiting, turn ended, failed
   or cancelled only where supported. Show the source and freshness. Missing,
   stale or ambiguous evidence means unknown, not idle or successful. A
   plain Shell remains a shell. Don't steal focus or auto-select a session.
3. **Correlate and recover safely.** Scope observations to the exact app
   session and, where available, provider session and turn. Never guess
   from a PID, folder, task, timestamp or selected row. Handle concurrent
   sessions for one task, duplicate, delayed, out-of-order and missing
   events, disconnects, app relaunch, Stop, Restart and external exit.
   Reconcile with live tmux state. Don't replay input or revive stale
   activity. Existing sessions without instrumentation must still attach.
4. **Verify independently.** A turn ending is a cue to inspect, not proof
   that requirements are met. Provide a concrete check the developer can
   use for the exact task, run, stage and attempt. For example, re-read
   required results and accepted inputs through M5's store, verify their
   digests and approval requirements, and show what passed, failed, changed
   or remains unverified. File integrity is not code correctness or a test
   pass. Invalidate stale evidence on changes, retry, revision or reopening.
   Never associate a turn with an attempt without a reliable, explicit link.
5. **Keep the developer in control.** Preserve M5's manual path even when
   observation fails. A status update may suggest the next action; it must
   not submit results, accept a version, approve, advance, finish, retry,
   launch a process or answer a CLI prompt. Document which transitions
   could safely be automated and what proof and consent they would require.
   Don't enable automatic workflow transitions without explicit authorization.

## Boundaries

- No TUI scraping, transcript parsing, screen capture, keystroke monitoring
  or inference from silence, pane titles, output volume, exit codes or a
  model's words. Never inject terminal input or change the clipboard.
- Make any provider setup explicit, scoped and reversible. Don't silently
  edit user, repository or global configuration, replace existing hooks,
  override native instructions, change permissions or bypass trust prompts.
  Observation failure must not block a CLI or leave it waiting on the app.
- Treat all events, paths, repository files, Jira text and agent output as
  untrusted data. Bound reads, validate identity and schema, reject unsafe
  paths and never execute payloads. Minimize local state. Don't collect or
  log raw prompts, tool arguments, transcripts, issue text or credentials.
  No automatic Jira inclusion, provider credential access or new cloud service.
- Preserve offline Jira fallbacks, manual folders, M4's dirty, unmerged and
  in-use guards, and M5's saved work and exact-version approvals. No Jira
  writes, automatic Git operations, LLM APIs, terminal replacement or M7
  diff, CI, review or pull-request tooling.

## Verification and delivery

- Add focused Swift Testing cases for observable behavior: supported and
  unsupported providers, malformed or oversized events, stale and conflicting
  identities, interrupted observation, retries and changed results. Prove
  that forged "done" text, turn completion and process exit cannot advance
  a workflow or count as verification. Use deterministic fixtures, not sleeps.
- Run `make test`, `make app` and an **isolated** `make run` on macOS. See
  [M5's visible-app setup](m5-design.md#verification-on-macos-2673-arm64).
  Use disposable repos, home, support and provider directories, private tmux
  sockets and pasteboard, synthetic Jira and an isolated credential store.
  The normal app restores Keychain on launch. Isolate it or report the check
  blocked. No live Jira, sign-in, trust grants or paid turns without permission.
- Interact with the visible app. Exercise two sessions, including two for
  one task, a real freeform shell and reproducible provider event fixtures.
  Switch, detach, quit, reopen offline and resume. Check the same shell PIDs
  and local state. Restart one session and deliver a late event for its old
  identity. Show that the other session and pending workflow are untouched.
  Verify missing and replaced results block progress, approval is still
  explicit and no observer writes to the terminal or alters the checkout.
- Clean up only your fixtures. Update README, architecture, roadmap and
  the M6 design record. Report exact evidence, limitations and remaining
  manual checks. Separate real provider observations from synthetic events,
  and visible app interaction from automated model tests.
