# M6: evidence about an agent, not a workflow decision

## Investigation before implementation (2026-12-15)

Clean `main` at `2c9bea1`, including M5 `c99e05c`. No additional tracked
repository instruction file. macOS 26.7.3 arm64, Swift 6.4 (Command Line
Tools), tmux 3.8a, Apple Git 2.54.0. `make test`: **47 tests in nine
suites** passed before changes. Scope: the M6 brief at `2c9bea1`
(`git show 2c9bea1:.agent/m6-handover.md`),
[vision](../docs/product-vision.md), [roadmap](../docs/roadmap.md),
[architecture](../docs/architecture.md). No delivery/review tooling.

### Existing boundaries

- [M1](investigation.md) / [plan](plan.md): `TerminalLaunch` validates the
  directory and login shell, resolves executables including a bounded login
  PATH fallback, then starts the real shell or `exec`s the installed TUI in
  a separate tmux server. `PTYClient` and `TerminalView` are byte transport
  and rendering, **not** an agent protocol. Don't touch their data path.
- [M2](m2-design.md): `SessionManager` creates and tags an exact private
  `workspace`, discovers live owned sockets with `-N`, revalidates on
  attach/stop and preflights a replacement before killing the old pane.
  `WorkspaceSession.id` survives other clients, detach and app quit, not
  Restart. `TerminalController.connectionID` changes even on reattachment
  to that same process. Selecting a task detaches, a session row resumes;
  activation, refresh and client exit reconcile. Renderer failure, client
  count and process exit say nothing about a turn. Preserve old metadata.
- [M3](m3-design.md): `WorkspaceView` restores Jira independently, including
  Keychain on a normal launch. Opaque `WorkspaceTask.id` groups rows even
  offline; an issue disappearing isn't a process or provider event. No
  issue content in observations. Use injected test credentials and HTTP.
- [M4](m4-design.md): `SessionManager` also serializes managed starts with
  Git mutations. Keep `WorkspaceStore`'s catalog, original directory and
  association checks, manual overrides and fail-closed `requireUnused`,
  dirty/ignored-file and ancestry checks. No agent-driven Git operations.
- [M5](m5-design.md): a task has many runs **and** many panes. There is
  no edge between a run and a pane. `WorkflowController.visit` and its edit
  generation guard asynchronous work, including saves on leave/quit.
  `WorkflowStore` checks the task record revision, reads bounded, owned
  immutable Markdown and hashes its exact bytes. `WorkflowRun.validate`
  checks the accepted prefix, producer IDs, input hashes and fingerprints.
  Submit, approval and Advance/Finish are separate explicit decisions;
  Retry, Revise, Request Changes and Reopen make new attempts. A copied
  prompt says nothing about paste, submission or even the intended pane.

### Evidence key

**D** = first-party documentation, **S** = released source/schema or local
help, **O** = observed here with the real CLI, **F** = synthetic data only,
**?** = not established. Not finding a supported interface is not proof
that no private one exists. Authentication, trust grants, paid turns and
real user permissions are out of bounds for this investigation.

### OpenAI Codex CLI

Sources: [CLI](https://developers.openai.com/codex/cli/reference/),
[hooks, including trust, background behavior and event fields](https://developers.openai.com/codex/hooks/),
[non-interactive JSONL](https://developers.openai.com/codex/noninteractive/),
[app-server](https://developers.openai.com/codex/app-server/),
[0.177.0 changes](https://github.com/openai/codex/releases/tag/rust-v0.177.0)
and [0.177.4 release](https://github.com/openai/codex/releases/tag/rust-v0.177.4).
The former includes conversation switching and hook fixes; the patch
notes alone don't establish event semantics. Checked the tagged
[discovery](https://github.com/openai/codex/blob/rust-v0.177.4/codex-rs/hooks/src/engine/discovery.rs),
[runner](https://github.com/openai/codex/blob/rust-v0.177.4/codex-rs/hooks/src/engine/command_runner.rs),
[model hook](https://github.com/openai/codex/blob/rust-v0.177.4/codex-rs/hooks/src/events/model_request.rs)
and [legacy notifier](https://github.com/openai/codex/blob/rust-v0.177.4/codex-rs/hooks/src/legacy_notify.rs),
not just `main`.

`codex --version` was not on PATH. Used only a disposable official
`@openai/codex@0.177.4-darwin-arm64` binary after verifying the npm
archive against its published SHA-512. Empty HOME, CODEX_HOME, cwd and
allowlisted environment. **O** `--version` = `codex-cli 0.177.4`;
`features list` reported hooks and daemon auto-start stable and enabled.
The real `--no-daemon` TUI stayed live on an isolated detached tmux server
without input. No screen or transcript inspection. `app-server
generate-json-schema` included hook listing, thread status, turn start,
completion (including failed/interrupted), interrupt and approval APIs.
A separate stdio client initialized and read `hooks/list` for an empty
profile: zero hooks, zero errors. No thread/turn created. This verifies
discovery, **not** delivery to a TUI.

| Capability | Evidence and limit |
| --- | --- |
| Structured events | **D/O** `exec --json` advertises JSONL (`thread.started`, `turn.started`, `turn.completed`, `turn.failed`, items and errors); top-level `codex --json` was rejected. App-server JSON-RPC is a client protocol with history, prompts and bidirectional approval authority. No established passive subscription scoped to this ordinary TUI. |
| Interactive setup | **D/S** local `hooks.json`, inline `config.toml` hooks, plugins and managed hooks; matching sources accumulate. Non-managed definitions require the user's exact-hash review in `/hooks`; policy can suppress them. `-c` is invocation-scoped TOML, **deprecated** in 0.177.4 help. Source lists session flags as their own non-managed layer. `--no-daemon` avoids reusing another launch's server. Verify additive discovery before relying on this route. |
| Session/turn identity | **D/S** `session_id`, `hook_event_name`, `turn_id` for turn hooks. `SessionStart` source startup/resume/clear/compact/fork. Subagents can share the parent's session ID; reject subagent fields and subagent events. `PreModelRequest` provides a request and attempt within a turn; exclude compaction. A request starts, not necessarily a whole new turn. |
| Waiting | **D/S** `PermissionRequest` is **before** an approval decision. Another hook or guardian can decide it. Show a permission check, not proof the user is blocked. No equivalent reliable general input-wait or answer hook found. Never send a decision. |
| End/cancellation/error | **D/S** `Stop` reports a main turn stop; another hook can request continuation. `Interrupt` indicates user interruption of an active main turn. `PostModelRequest` failed/cancelled is request-level only (retries possible), completed isn't a turn end. `SessionEnd` can be delayed and is synchronous; not a pane-exit detector. No general terminal failure claim. |
| Replay | **D/S** `resume` and `fork` are provider operations, not tmux attach. No documented lossless, ordered hook replay or source timestamp on these hooks. Background hooks can run out of order or be cancelled. Never read `transcript_path`. |
| Privacy and unknowns | **D** stdin can contain prompts, tool inputs, paths, errors and assistant text. `notify` even puts prompt/answer material in argv. Don't use it. **?** Actual signed-in hook timing, ordering, shell environment, trust persistence, policy, daemon, multi-thread and continuation behavior in this user's setup. |

### GitHub Copilot CLI

Sources: GitHub's [CLI commands](https://docs.github.com/en/copilot/reference/copilot-cli-reference/cli-command-reference),
[hooks including CLI-only notifications and sandbox restrictions](https://docs.github.com/en/copilot/reference/hooks-reference),
[plugin manifest](https://docs.github.com/en/copilot/how-tos/copilot-cli/customize-copilot/plugins-creating),
[plugin commands](https://docs.github.com/en/copilot/reference/copilot-cli-reference/cli-plugin-reference),
[changelog](https://github.com/github/copilot-cli/blob/main/changelog.md)
(notably changes in 1.0.111/115 to permission notifications and 1.0.119
to plugin hooks vs folder trust), [1.0.126](https://github.com/github/copilot-cli/releases/tag/v1.0.126)
and [1.0.127](https://github.com/github/copilot-cli/releases/tag/v1.0.127).
Also compared built-in 1.0.127 guides for hooks, sessions, ACP,
extensions and flags with the **installed binary**.

**O** `/opt/homebrew/bin/copilot --version` reported **1.0.126** in a
clean environment with disposable HOME, COPILOT_HOME, cache and gh config,
not 1.0.127. Checked `--help`, `help hooks`, `help config`, `help
extensions`, `sessions list --help`, `plugin list --help`. An empty
`--plugin-dir` produced a missing-manifest warning and no fixture plugin
in `plugin list --json`. Both normal startup and a separate TTY startup
with `--output-format json` stayed live on private sockets before any
interaction; this does **not** prove JSON events beside the UI. Local
`sessions list --local --json` in the first profile returned zero sessions
after ending that pre-trust probe. No trust, login, prompt or tool call.

| Capability | Evidence and limit |
| --- | --- |
| Structured events | **D/S** JSONL stdout, `-p` programmatic execution, ACP server and SDK aren't a side channel for a running TUI. ACP clients can opt into `assistant.turn_start`, `assistant.idle`, `session.idle`; individual model turns aren't foreground completion. Local JS extensions are experimental, require trust/approval and an SDK process. A custom status line would replace user UI and doesn't establish turn boundaries. |
| Interactive setup | **D/S** command hooks from policy, user, admitted repository and plugins can coexist. `--plugin-dir` mounts a local plugin for that invocation without install. Use a minimal manifest and hooks file, direct `exec`/`args` (CLI only), short `timeoutSec`. No inline settings changes. Trust, sandbox, disabled hooks and enterprise restrictions still apply. A plugin can load independently of repository hooks; never grant folder trust or broaden file grants. |
| Session/turn identity | **D/S** camelCase `sessionId`, epoch-ms `timestamp`, `cwd`, event-specific payloads; `sessionStart` startup/new/resume. No documented turn ID for these command hooks. `userPromptSubmitted` says submitted, **not** necessarily running (queue/steering). Exclude subagent fields. Don't assign our own provider turn ID. |
| Waiting | **D** async `notification` types `permission_prompt` and `elicitation_dialog` signal attention, not that a request remains unanswered. Delivery/notification preferences **?**. `permissionRequest` is **before** the rules engine and can affect permissions. Don't install it or fail-closed `preToolUse`. Shell/subagent notifications are not main-agent stops. |
| End/cancellation/error | **D/S** `agentStop` + `stopReason: end_turn` reports a main stop, not quiescence; other hooks can continue. `errorOccurred` includes context and recoverability; no inference from a message. `sessionEnd` reason includes abort/error/user_exit; `/clear` can end a session while the CLI lives. No dependable per-turn cancellation hook found. |
| Replay | **D/S** `--resume`, `--continue`, `--session-id`, `/resume`, `/clear`, switching, local and remote history are different from reattaching this pane. Passing an ID can resume existing work and permissions. No documented hook replay cursor. Do not consult private event logs. |
| Privacy and unknowns | **D** stdin can contain prompts, error stacks, paths and notification text. Empty output is neutral; no `additionalContext`. **?** Authenticated session creation, actual hook dispatch under local policy, input/notification pairing, queues, sandboxed helper access, subagent and continuation timing. |

## Proposed design and trade-offs

**One opt-in per launch.** Default and old launches stay exactly as they
are. Shell never gets an observer. Offer a compact native checkbox and
explanation for the selected agent. Restart without observation stays
available; observing a replacement requires an explicit choice. No
in-place modifications to a live pane. Check for supporting CLI options
only at opt-in, bounded, off the main actor; don't assume installation
means support. A missing option or unsafe setup should leave plain Start
usable with an actionable unavailable state. Do not destroy a live pane
to experiment with a failed setup. Avoid automatic relaunch on an error.

1. Opted-in sessions get a versioned optional tmux marker, no event data.
   Keep `exec` and separate arguments via quoted variables. For Codex
   try invocation-only additive `-c` hooks, `--no-daemon`, stable trusted
   command path and app-generated session routing value. Use background
   handlers, no hook-trust bypass. For Copilot mount a new private plugin
   containing only command hooks for this launch. No other plugin,
   setting, permission, provider home or repository file is changed.
   Verify hook discovery with sibling hooks intact in disposable profiles.
   If a flag doesn't work, **don't ship a guessed flag**: validate an
   additive user-reviewed alternative or report that path unavailable.
2. Use a short-lived command mode of the native executable **before**
   SwiftUI/delegate startup. No new package, runtime or helper installation.
   Read one bounded stdin object with a deadline. Select only provider
   identity, discriminators, status and event ordering fields. Discard
   everything else in memory. No prompts, tool data, prose, cwd or external
   path in storage, UI, argv or logs. Never open a payload path. Validate
   the route independently of stdin. Return success and no output even
   when unavailable; never wait for the UI. Short provider timeouts as a
   second bound. Copilot can wait briefly for a local command, not the app.
3. Use a single **bounded, replaceable snapshot** per opt-in under private
   app storage, not a transcript, workflow record, database or append log.
   Reserve an exclusive launch identity before starting. Reuse M5's owned
   descriptor-relative, no-link file primitives and nonblocking lock.
   Require an existing matching route and provider; no directory creation
   by event handlers. Store only state, hashed identifiers, bounded
   duplicate/retirement information and freshness. No credentials. Never
   adopt old folders. Clean up only known files on confirmed retirement;
   leave ambiguous ownership and interrupted leftovers alone. A moved
   build, denied writes, incompatible schema or lost helper means partial
   or unknown, not a reason to change the CLI's access.
4. Pin one provider session to the app session on a supported start.
   Conflicting sessions, ambiguous ordering, malformed/missing evidence
   or stream closure invalidate claims, never migrate them. For Codex,
   track explicit root turn and request/attempt identities. Ignore
   duplicates without refreshing; a late event for a retired ID cannot
   revive it. Require a working signal before reporting a matching end.
   For Copilot, display **session-scoped reports** only. Use provider time
   to filter old/duplicate signals **within a pinned identity**, never to
   join identities. A tied conflict or overlapping submissions cannot
   reliably pair a stop to a prompt. Use unknown rather than guess.
   Show request failures as such, not as failed tasks. Attention messages
   identify a request, not an answer. A stop is reported, not final.
5. Read snapshots off the main actor for marked live tmux sessions,
   even detached ones. Reconcile independently of events; prune by exact
   identity on exit/Stop/Restart. Discard late reads. Reject evidence
   before this app launch, stale timestamps and implausible clock values;
   age to **unknown**, never idle. A fresh event is required after
   interruption. Show compact native text, time and accessible details
   (hook/source, partial coverage, reason, recovery) separately from
   connection and workflow. Never change selection, focus, clipboard,
   terminal input or workflow in response to activity.
6. **No turn-to-run association.** Add an explicit **Check Results** in
   M5's Results view for the saved task/run/stage/attempt. Verify revision,
   prefix and approvals and re-read every required active file; distinguish
   absent, unsafe/changed, draft-only and matching versions, with producer
   and digest evidence. Show what remains unverified (criteria, correctness
   and tests). Scope to visit/version, invalidate on edits, decisions,
   switches and changed files. Keep it ephemeral. Recheck at decision time
   regardless of prior report. Keep M5 usable without observations or this
   optional summary. No results created, approved or advanced by checking.

**Example:** two panes S and T on the same issue. S pins Codex P,
receives request R in turn A, permission check A, then Stop A. T reports
a Copilot input request. Neither is linked to plan attempt X. The developer
checks X, then explicitly retries it as Y. A duplicate Stop A cannot
refresh the clock or check Y. Restart S as S2: even a valid delayed event
for S/P/A has no route to S2. T and the pending unapproved Y are unchanged.
Quit and reattach: connection starts detached; old activity is not current
evidence. A changed accepted input blocks approval even after a new stop.

**Alternatives.** No integration preserves everything but can't distinguish
attention across panes. TUI scraping, rollouts/event logs, titles, exit
status and model prose are neither allowed nor reliable. `notify` is
single-purpose, sensitive and can replace a user's configuration. Global
hooks can observe unrelated sessions. A proxy, SDK, ACP or app-server
client would take ownership of transport, consent, secrets and recovery.
Local HTTP adds a listener and sensitive payload traffic. A FIFO/datagram
avoids storage but loses provider binding and retirement fences on quit.
A small sanitized snapshot costs occasional local reads and temporary
metadata but avoids a running service, raw IPC and backpressure on tmux.

## Critical review before implementation

- A plausible `done`, a valid stop, or even a forged same-user snapshot
  could mislead. No success color/verdict or actionable authority; the
  observer must have **no call path to a workflow command**. Hashes detect
  changes, not malicious same-user rewrites. Read decisions through M5.
- Session switches, queues, delayed background handlers and simultaneous
  clients invalidate naive last-writer-wins. Reject contradictions, bound
  memory and prefer losing coverage to joining by folder, PID, time, task
  or selection. No hook promises exactly-once delivery; an undetected loss
  cannot be repaired from silence. Time-limit all current claims.
- A hook could leak on stdout/stderr, interpret shell metacharacters, follow
  a symlink, modify context or hold up an approval. Restrict generated
  paths, prefer direct exec, use no decisions, deadlines and no GUI on that
  path. Do not run untrusted scripts from support storage. A user changing
  their own shell, binary or policy remains outside app control.
- A past integrity check can go stale immediately. Show time and scope,
  invalidate on changes, never persist a pass bit or replace live gate
  checks. File integrity proves neither provenance nor quality. There is
  no atomic transaction with arbitrary external editors.
- Only presentation, expiry and read-only refresh can safely be automatic
  here. Even draft import or submitting for review would require explicit
  per-attempt targeting and consent, a replay-resistant authenticated
  delivery receipt and verified named artifacts. Advancement additionally
  needs independent criteria evidence and explicit authorization for that
  exact transition. Approval, destructive actions and CLI permissions stay
  developer decisions. **No automated workflow transition in M6.**

## Ordered implementation and verification plan

1. Probe the proposed invocation-only surfaces with inert definitions,
   isolated homes and existing sibling fixtures. Check actual registered
   source, trust, additive behavior and interactive startup without
   granting anything. Revisit the plan if the released parser disagrees.
2. Implement provider decoding, reduction, freshness and bounded private
   storage/command entry. Exercise real wire *shapes* with **F** inputs:
   malformed, huge, subagent, hostile paths/text, conflict, interruption,
   duplicates, late turns, expiry and quit. Inspect what reaches disk.
3. Integrate opt-in `TerminalLaunch`, compatible `WorkspaceSession` tags,
   `SessionManager` lifecycle and independent monitoring. Exercise private
   tmux, older/off/unsupported tools, quoting, concurrent same-task agents,
   failed preflight, exit, relaunch and old IDs after replacement.
4. Add explicit `WorkflowStore`/`WorkflowController` integrity reporting
   and invalidation. Test accepted inputs, modified/missing files before
   and after approval, retry/revision/reopen, stale visits and forged
   completion. Assert neither agent events nor exit can affect a run.
5. Add native workspace labels, launch/confirmation choices, explanations
   and Results controls. Check layout, focus, visible evidence, recovery
   and manual decisions. Run `make test`, `make app`, formatting, bundle
   and patch checks, including the packaged headless hook path.
6. Run isolated `make run` per [M5](m5-design.md#verification-on-macos-2673-arm64):
   distinct build and bundle ID, injected support, home, provider dirs,
   in-memory credentials, synthetic HTTP, private sockets/pasteboard and
   dirty disposable checkout. Drive the visible app, two same-task agent
   fixtures and a real shell. Switch/detach/quit/offline reopen/resume;
   compare PIDs and local state, pending approval, changed artifacts, old
   events after restart, terminal and checkout integrity. No live Jira,
   Keychain restore, sign-in, trust or account work.
7. Retire only our fixtures. Update README, architecture, roadmap and this
   record with actual evidence, deviations, remaining uncertainties and
   manual checks. Keep previous milestone records intact.

## Implementation record

The proposal above predates the source changes. The following are the
results of implementing and exercising it. No new dependency, provider
client, workflow schema change or automatic transition.

### Real provider checks after the design

- **O — Codex 0.177.4.** In the disposable profile, supplied an inert user
  `SessionStart` in `hooks.json` and `Stop` in `config.toml`. Probed the
  invocation layer first with inert commands, then checked the exact
  generated `-c` value from the GUI fixture. Sent only `initialize`,
  `initialized` and `hooks/list` to a separate `--no-daemon app-server`
  over stdio. With the flag, discovery listed **eight** commands: the two
  user entries plus six `sessionFlags` entries (`sessionStart`,
  `preModelRequest`, `postModelRequest`, `permissionRequest`, `stop`,
  `interrupt`). All six were async with one-second timeouts. Without the
  flag, only the **two** user entries remained. All were **untrusted**.
  Both listings had zero errors and one warning with the mixed-format
  user fixture. TTY startup with invocation hooks stayed live. The real
  TUI added a screen-reader detection preference in its disposable home;
  don't claim the provider itself never writes settings.
- **S — Codex identity.** The tagged [session implementation](https://github.com/openai/codex/blob/rust-v0.177.4/codex-rs/core/src/session/session.rs)
  equates the shared session ID to the root thread ID. The
  [hook schema](https://github.com/openai/codex/blob/rust-v0.177.4/codex-rs/hooks/src/schema.rs)
  and model request code distinguish root turns and one-based attempts.
  The runner replays a filtered environment; the
  [exclusion list](https://github.com/openai/codex/blob/rust-v0.177.4/codex-rs/protocol/src/shell_environment.rs)
  doesn't name the app route. This is not a guarantee that a particular
  shell or execution environment preserves it.
- **O — Copilot 1.0.126.** Tested a directory with spaces, an inert sibling
  user hook and a local plugin. Also ran
  `copilot --plugin-dir <generated-directory> plugin list --json` with
  the GUI-generated manifest and six command definitions. The listing
  included `agent-workspace-activity` as enabled and external. Without
  that option the external entry disappeared; only the disabled built-ins
  remained. The option goes **before** `plugin list`. The real TTY startup
  probe with an inert plugin stayed live. Listing a plugin doesn't establish
  which commands actually ran or that sibling dispatch succeeded.
- **? — Both.** These are discovery and startup checks, **not** passive
  subscriptions or authenticated event traces. No sign-in, credential
  retrieval by the app, trust grant, submitted prompt, paid turn, permission
  decision or live Jira request. No TUI scraping, provider log or transcript
  inspection. The successful end-to-end event deliveries below are **F**.

### What shipped and where it can fail

- **Opt-in and isolation.** `TerminalLaunch` checks version and help,
  with a two-second, 128 KiB per-stream bound per probe. Accept candidates
  in Codex 0.x from 0.177.4 advertising `--config` and `--no-daemon`, or
  Copilot 1.x from 1.0.126 advertising `--plugin-dir`. These thresholds
  describe the tested baseline, not guaranteed compatibility. Shell, off
  and pre-M6 sessions need none of this. `@aw-activity-v1` describes setup,
  not liveness. Unsupported or failed setup falls back to an unobserved
  Start. A requested observed Restart instead fails preflight with the
  old session intact. The ordinary M2 caveat about failure **after** a
  successful preflight still applies.
- **Command boundary.** `WorkspaceMain` dispatches the hook argument
  before the app delegate, UI and Keychain. `AGENT_WORKSPACE_SESSION`
  must be a canonical app UUID, supplied separately from stdin. Codex
  receives it at launch, Copilot via the generated hook's environment.
  No shell command contains an event field or checkout path. Reject TTY
  input, read at most a 64 KiB object within a 250 ms input deadline,
  use no stdout/stderr response, and return without contacting the GUI.
  Some Copilot hooks can add local command latency. The provider's
  one-second timeout is a second bound, not a delivery guarantee.
- **Bounded storage.** Reserve a fresh private UUID directory. Accept only
  a matching, canonical `signal.json` (48 KiB read limit). Keep provider,
  app UUID, times, reduced kind/problem, SHA-256 provider identities,
  request attempts, bounded retirement history and a Copilot submission
  bit. No raw JSON, paths from stdin, prose, tool args, credentials or
  transcripts. Reuse descriptor-relative M5 primitives. Allow up to 50 ms
  contention on a hook write; a detectable gap marks the route interrupted
  rather than displaying an older report as current. Refuse new evidence past 128
  retired Codex turns or 256 request identities in a turn. Use a new
  observed session after a closed route. Stop and confirmed exits remove
  matching known files only. A busy, modified, abandoned or no-longer-live
  directory may remain. It is neither a session index nor a source of new
  identities. Never recursively delete app support.
- **Reports, not inferred states.** Begin with a provider start. Exclude
  subagent markers and compaction requests. Require a matching Codex root
  request before a turn outcome. A completed request clears **Working**
  to **Unknown: request ended**, not a turn stop; don't clear a permission
  check with a delayed request completion. Failed/cancelled attempts are
  distinct from `Interrupt`. A retired turn or replayed request can't
  refresh the time. Copilot notifications are attention cues. No turn
  pairing by clock: suppress a stop without a submission or after ambiguous
  submissions. Even delayed `sessionEnd` breaks continuity. A different
  provider session closes observation, not the pane. No silent rebinding.
- **Freshness.** The sidebar and selected workspace use the same reading.
  Revalidate marked sessions against tmux about every two seconds,
  including detached ones. Require a new signal after app launch or a
  read interruption. Reports expire at 90 seconds (a display policy, not
  an idle detector). Codex has local receipt time only; Copilot supplies
  event milliseconds. A lost or delayed hook can still leave a report
  incomplete. The native details show the last accepted time, precise
  source, limitations and recovery. No selection, focus or input action.
- **Independent verification.** `Check Results` flushes pending drafts,
  compares the saved document revision and validates producers, digests
  and exact approvals. Re-read every active result, including accepted
  inputs; report missing, different, unsafe/unreadable, empty, draft and
  matching separately. Use the pinned task/run/stage/attempt and visit,
  not the selected CLI. Clear the in-memory report on edits, changes of
  visit, decisions and detected changes to files or revision (about two
  seconds while the inspector holds a report). No persisted pass flag.
  Decisions still read the files themselves. This verifies saved versions,
  not authorship, quality, tests or acceptance criteria.

## Verification on macOS 26.7.3 arm64

### Automated and packaged checks

- `make test`: **57 tests in 11 suites**, including the original 47.
  `Tests/AgentWorkspaceTests/AgentActivityTests.swift` uses synthetic,
  clock-controlled hook data and real private tmux with CLI stand-ins.
  Cases cover unsupported/off launches, failed observed restart, simultaneous
  same-task panes, stale reads, lost/restored storage, conflicts, duplicates,
  old attempts, subagents, interrupted writes, unsafe files, oversized and
  malformed payloads, detached stop, app reopen, late events and external
  exit. No turn or exit produced a result check, approval or advancement.
  `WorkflowTests.swift` covers draft vs submitted, exact identity, edits,
  approval, revise, retry, reopen, stale visits, changed record, links,
  missing and replaced results/inputs. The normal M1-M5 tests still use
  real PTYs, local Git fixtures, synthetic Jira and private pasteboards.
- Strict `swift format lint` (four spaces, 120 columns) on changed Swift
  files, `git diff --check` and `make app` passed. The local Command Line
  Tools linker warned about absent search directories. Verified the bundle
  plist with `plutil` and compared the executable, plist and resource tree
  with build inputs. Didn't open the normal GUI against the user's Keychain.
- **F — packaged helper.** Ran the built app executable in hook mode with
  a private support root, pipe input and synthetic events for both
  providers. Checked silent zero exits, ignored noncanonical route, no
  mutation with TTY stdin, no duplicate refresh, unknown on 150,000 bytes
  or an open pipe without EOF, and no private marker in either snapshot.
  The held pipe returned in about 294 ms in this run, not a timing promise.

### Visible app interaction

Used `make run` in a disposable copy with a distinct bundle ID. The
temporary launcher supplied private HOME, CFFIXED_USER_HOME, TMPDIR, zsh
startup, CLI profiles, PATH and tmux sockets. Injected an in-memory Jira
credential store, synthetic HTTP and a unique pasteboard. A temporary
in-process AppKit driver pressed native controls, selected rows, edited
native result views, resized the window and quit through the app. It set
the disposable directory directly and omitted the WebKit terminal from
accessibility traversal. No test driver or fixture wiring ships in the app.
The first driver attempts needed corrected SwiftUI accessibility traversal
and row-based offline assertions rather than a section heading.

1. **Synthetic Jira available.** Real zsh for LOCAL-02 detached and
   resumed. Started two opt-in CLI stand-ins for the same Jira issue.
   They checked the generated launch arguments and invoked the real
   packaged helper with **F** payloads. **Working** and **Permission
   requested** were simultaneously visible. Submitted an investigation,
   advanced explicitly and submitted a plan. A synthetic Codex stop with
   forged completion text left focus, selection, attachment, saved
   revision, pending approval and lack of a check unchanged. Checked the
   draft and submitted versions. Advance remained disabled. Quit left
   all three panes detached with zero clients.
2. **Offline relaunch.** Saw three detached rows and the saved workflow,
   no auto-attach, both old reports stale, no restored check. A window
   resize signalled the same zsh PID **53088** with the same unexported
   local variable. Copilot **53137** and Codex **53116** resumed; fresh
   synthetic signals restored distinct labels. Restart with hooks replaced
   only Codex (new UUID, PID **54937**). A late old-route stop exited
   silently without changing either reading or the pending plan.
3. **Exact version.** For run `B144630D…`, plan `E5438F98…`, accepted
   investigation `C9EDBB55…`, removing the plan invalidated the visible
   report and blocked decisions. Restored the exact file, then **Approve**
   stayed on the same plan. Replacing the accepted investigation invalidated
   the check and blocked progress despite approval. Restored its exact bytes
   and explicitly pressed **Advance**. The implementation draft referenced
   the approved attempt.
4. **Final build, still offline.** A synthetic model completion showed
   **Unknown: request ended**; opened Activity Details and checked its
   `PostModelRequest` explanation. A later turn stop did not check the
   implementation draft. Replacing the approved plan blocked downstream
   submission until restoration. A third fixture on LOCAL-01 reused the
   synthetic Codex provider IDs: **Working**, **Turn stop reported** and
   **Input requested** appeared separately across the two tasks. Restart
   Without Hooks removed observation and its launch variables. Stopped all
   remaining fixture panes with native confirmations. The saved workflow
   revision stayed unchanged; `Activity-v1` was empty.
5. The fixture CLIs checked pending TTY bytes without reading input:
   **zero** at the audit points. Private pasteboard sentinel intact; no
   fixture prompt, issue or raw identity markers in app support. Git still
   showed `AM keep.txt` and `?? extra.txt`, index blob `ca433dca…` and
   unchanged working SHA-256 prefixes `1ce87036…` and `7b580962…`.
   Both Markdown digests matched their names after restoration. Confirmed
   no server on all twelve private sockets and no open fixture files. Removed
   the task-owned lab, profiles, downloaded Codex archive and executable,
   and verified that the disposable root was gone.

### Remaining checks with explicit authorization

Use disposable folders and compare a plain and an observed launch with
each signed-in CLI. Inspect the actual hook commands, trust and sibling
hooks, including after an upgrade or changed app location. Check a benign
turn, a genuine request for input, a permission **decline**, interruption,
retry, continuation, subagent work, provider switching and detached use
with another terminal. Compare the live CLI with the partial reports;
don't loosen policy, rely on a missing notification or expect a reason
for every exit. Check keyboard focus, VoiceOver, narrow windows and the
native file picker on the target Mac. Live Jira, real Keychain access,
Ghostty interaction and account-backed event delivery were not part of
the isolated M6 exercise. No M7 diff, CI or delivery tooling.
