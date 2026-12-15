# M5 design: developer-controlled workflows

## Investigation before implementation

Starting point: clean `main` at `e387dc4`, including M4 `4735fc5`. On macOS
26.7.3 arm64, Swift 6.4 and tmux 3.8a, `make test` passed all 36 tests in
four suites. There is no separate repository instruction file. The
[brief](m5-handover.md), [vision](../docs/product-vision.md) and
[roadmap](../docs/roadmap.md) describe a companion to existing CLIs, not
an agent, provider protocol, permissions layer or automation engine.

- [M1](investigation.md) and [M2](m2-design.md): `WorkspaceView` keeps one
  WebKit renderer. Its connection ID scopes asynchronous display events.
  `WorkspaceDelegate.edit` checks the window's actual first responder;
  `TerminalDisplay.prepare` avoids stealing an `NSText` editor or sheet.
  Selecting a task detaches; a session row resumes that exact process;
  Start creates a new one; discovery is independent of the launch directory.
  **Don't** replace that view when showing a workflow, call terminal input
  or infer anything about a stage from sessions, clipboard or terminal output.
- [M3](m3-design.md): the app restores the user's Keychain on launch.
  `JiraController` discards hidden or superseded issue context; even a
  failed refresh can remove the selection. Only `WorkspaceTask.id` is a
  stable join: a fixed local ID or digest of site UUID and issue number.
  Preserve the read-only client, not issue data. Never use the normal app
  launch for an unattended test.
- [M4](m4-design.md): `WorkspaceStore` owns a small catalog, not a history.
  `SessionManager` coordinates new managed panes with Git mutations. Live
  sessions, saved trees and manual folders have independent lifetimes.
  Keep both offline sidebar fallbacks; add a task row for a saved Jira run
  even when **neither** a session nor a worktree remains. The current Start
  guard needs to distinguish an explicit offline folder from the default
  home directory. Do not change Git inspection, removal or ownership checks.

## Research and alternatives

**YAML.** The [YAML 1.2.2 model](https://yaml.org/spec/1.2.2/) distinguishes
ordered sequences, unique mapping keys and a graph with tags, anchors and
aliases. Mapping order must not determine execution. Probed a two-stage
definition like the one below with the installed Ruby Psych 5.3.1 and its
syntax tree. Flow lists, block lists, quoted colons and folded goals worked.
`safe_load` with aliases disabled refused the alias but returned a value for
a duplicate key, a custom-tagged string and the first of two documents.
The syntax tree retained both keys, the tag and the extra document. Ruby is
only an independent probe, **not** an app dependency.

Use [Yams 6.3.0](https://github.com/jpsim/Yams/releases/tag/6.3.0) pinned in
SwiftPM and commit the resolution. MIT, actively maintained (December 2026
release), [tools 5.7](https://github.com/jpsim/Yams/blob/6.3.0/Package.swift),
no external dependencies, includes a C YAML parser. First build needs a
fetch; updates require reviewing both Swift and C changes, license notices
and rerunning hostile-input tests. Its [single-document composer](https://github.com/jpsim/Yams/blob/6.3.0/Sources/Yams/Parser.swift)
checks duplicate keys but resolves aliases and recurses **before** returning
nodes. Limit bytes, indentation, compact/flow complexity and exclude tag,
anchor and alias syntax *before* composition. Prefer a conservative rejection
with a useful error over handling the whole language. Use `.basic` resolution,
explicit UTF-8 and a small allowlist of node shapes, keys and values. No
untyped object construction, automatic bool/date coercion, merge, expression,
includes, scripts or general template interpolation.

- `YAMLDecoder` alone misses unknown keys and gives less control over scalar
  syntax. A home-grown line splitter would mishandle comments, quoting,
  sequences and folded values. JSON is a YAML subset but a poor YAML editor
  experience. [swift-yaml](https://github.com/mackoj/swift-yaml/blob/main/Package.swift)
  offers parser limits and events but currently requires macOS 26 / Swift
  6.2, not this package's macOS 14 / Swift 6 baseline.
- [AttributedString Markdown](https://developer.apple.com/documentation/foundation/instantiating-attributed-strings-with-markdown-syntax)
  turned a 70-byte fixture into 30 bytes of characters and a link attribute.
  Use editable literal Markdown in a native [text editor](https://developer.apple.com/documentation/swiftui/texteditor)
  and `Text(verbatim:)` for reading. No HTML, WebKit preview, URL handlers,
  attachment loads, syntax execution or automatic file writes into a checkout.
  Swift string equality considered two differently encoded accents equal;
  compare the **UTF-8 bytes** for version checks.
- [SQLite transactions](https://www.sqlite.org/atomiccommit.html) would suit
  querying very large histories but add schema, bindings and migration work,
  and still can't commit external Markdown atomically. Avoid a shared mutable
  `plan.md`, an event log and a second Git catalog. Use a small checked
  per-task document and immutable Markdown versions. Apple's
  [atomic write](https://developer.apple.com/documentation/foundation/nsdata/writingoptions/atomic)
  replaces an existing file; that's **wrong** for examples and reviewed
  results. Local Darwin `open(2)` / `rename(2)` and SDK probes confirm
  `O_NOFOLLOW_ANY`, `openat` and `renameatx_np(..., RENAME_EXCL)`; use
  same-directory temporary files and exclusive publication for new files.
  `NSFileCoordinator` alone would not exclude arbitrary CLI writers.

## Proposed experience and format

Keep freeform as the default. Put a **Workflow** switch on the workspace
and use a collapsible, resizable [native inspector](https://developer.apple.com/documentation/swiftui/view/inspector(ispresented:content:))
beside the terminal. Never show a second terminal. Offer **Show Files** in
Finder for editing YAML and Markdown with the developer's editor, **Reload**,
install missing examples, an explicit new run and a choice of existing runs
for this task. Show filename-specific problems without discarding other
workflows. Preserve the active definition and prompts if edited, invalidated
or removed on disk. Explain the difference and offer the reloaded version
for a **new** run, not an automatic migration.

Example `structured.yaml` (abbreviated to two stages):

```yaml
id: structured
title: Investigation and plan
stages:
  - id: investigate
    goal: Identify the cause without making changes.
    prompt: investigate.md
    inputs: []
    outputs: [investigation]
    criteria: Identify evidence and remaining uncertainties.
    approval: false
    session: choice
  - id: plan
    goal: Propose a small change.
    prompt: plan.md
    inputs: [investigation]
    outputs: [plan]
    criteria: Include risks, affected files and verification.
    approval: true
    session: reuse
    effort: high
```

Example `plan.md`:

```markdown
# Plan only
Use the investigation to propose an ordered implementation plan.
Do not modify the checkout. Stop for developer review.
```

Require stable lowercase ASCII IDs and flat `.md` prompt names. Require
each input to be a unique output of a strictly earlier stage; no cycles,
forward references or ambiguous producers. Require nonempty goals, prompts,
criteria and outputs and explicit `true`/`false` approval. `session` is a
recommendation (`choice`, `reuse`, `new`); optional `model` and `effort`
are preferences **not applied** by manual handoff. No generated flags.
Bundle four runnable examples: implement/verify, investigation/plan with
approval/implement/verify, architecture/design review, and investigation alone.

Show the current stage, progress, attempt, goal, criteria, named inputs and
outputs, policy, available actions and what still blocks advancement. Use
the existing sidebar and launch controls for actual session choice. Show
the current connection or how to choose another; a workflow has **no**
implicit process or checkout target. A missing pane, detached client, stale
worktree or offline issue is not a request for a replacement.

Compose the literal template, goal, criteria, result names and only the
declared accepted Markdown inputs. Label and quote untrusted text line by
line, including earlier rejected output. For example, plan attempt 2 gets
the accepted investigation, the rejected plan and the developer's feedback,
not the terminal transcript. The developer edits the draft and can include
task context explicitly. Don't read or override native repository instructions.
Any opt-in Jira excerpt is a separate, clearly marked, previewed, **temporary**
suffix to that draft, scoped to the visible issue and attempt. No Jira data
in saved drafts, feedback, run metadata, logs, paths, tmux or Git from this
selection. Discard the selection on context loss, task change or relaunch.
Text manually typed or pasted into persistent editors is developer content;
label this distinction. **Copy Prompt** copies exactly the preview to the
pasteboard on request only. The developer chooses where to paste, edits
and submits in the CLI. A paste into a shell can execute commands.

## Records, decisions and recovery

Under `~/Library/Application Support/Agent Workspace/`, independently of
`Worktrees/` and `workspaces-v1.json`:

1. `Workflows/`: explicit local library only. Seed missing bundled examples
   at first use; never overwrite a collision or restore a deleted file on
   ordinary reload. A checkout is not a source of workflows. Restrict and
   bound scans, reads and parsed structure. Check actual file types, encoding,
   ownership, path components, link counts and conflicts; no following
   symlinks or opening special files as text.
2. `Workflow Runs/<full-task-id>/`: one versioned, atomically replaced
   task document with a [SHA-256](https://developer.apple.com/documentation/cryptokit/sha256)
   integrity check. Store selected run UUID, runs, frozen definitions including
   prompt sources, ordered accepted prefix, current attempt, retained history,
   input version references, developer-edited prompt and draft outputs,
   feedback, decisions and immutable artifact references. No credential,
   issue snapshot, external path dependency or process state. Validate
   identities, schema, sizes and relationships on restore.
3. Each submitted output gets a generated, immutable `.md` file under that
   task, identified by attempt, validated output name and content digest.
   Explicit paste or import through a native panel **copies** the contents,
   never adopts a path. Verify reviewed bytes on restore and before using
   them. A deleted source import is irrelevant. A missing or replaced
   reviewed file is a visible problem: do not trust a stale approval,
   compose from another version or fill it back silently. Allow restoration
   of the exact bytes or an explicit new attempt at the affected stage.

| Developer action | Effect and invariant |
| --- | --- |
| Start run | New UUID and first editable attempt. No terminal or Git action. |
| Edit, paste or import | Save drafts locally, never overwrite a sealed version or silently replace existing edits. Nothing is approved. |
| Submit for review | All expected Markdown results must be nonblank; freeze the prompt, input versions and results. |
| Request changes | Require feedback; preserve the rejected attempt and open a new, unapproved draft with revision context. |
| Revise / Retry | Keep previous attempts visible. Revise starts with the reviewed text, Retry with empty results. Neither carries approval. |
| Approve | Only a reviewed gated version with verified inputs and outputs. Bind the decision to that version, not a stage name or a Boolean in UI state. Do not advance. |
| Advance / Finish | Explicit only. Check the prefix, required outputs and applicable approval again. Accept exactly that version. Only then create the next draft or mark complete. |
| Reopen earlier work | Explain the impact. Retain that version and the entire downstream path as history. A new attempt starts there; no superseded decision counts on the new path. |

Use a short nonblocking lock and compare the on-disk revision before
committing. Publish immutable results **before** the document. Interrupted
work can leave unreferenced files, never a new decision referencing an
unwritten result. Preserve collisions and damage for inspection. Don't
publish a failed transition in memory. Debounce draft writes, flush before
switching or quitting and keep unsaved edits with a visible error on failure;
[cancel quit](https://developer.apple.com/documentation/appkit/nsapplicationdelegate/applicationshouldterminate(_:))
rather than silently dropping them. Scope asynchronous reads and panel
results to a request, task, run and attempt; don't let a late result replace
edits. Reopening never sends the prompt, reruns a stage or launches a pane.

## Critical review before implementation

- A mutable plan plus `approved = true` fails after edits, retries and even
  an edit to an earlier investigation. Freezing a version and invalidating
  the **whole suffix** is stricter than dependency-graph invalidation but
  easier to explain and safer for implicit human decisions.
- Including a Jira field in the same autosaved prompt would create an issue
  cache. Keep it out of the persisted model entirely. Quoting distinguishes
  context; it cannot make an LLM immune to instructions in data. Human
  review and manual paste are the boundary. A developer can still paste
  sensitive content manually; local files and the system clipboard aren't
  secret storage.
- Whole-document updates favor modest local histories. Bound data, avoid
  per-keystroke disk work, surface limits and never truncate or silently
  evict history. File hashes detect damage, not same-user forgery. Locks
  coordinate this app, not arbitrary editors. Recheck before decisions;
  a referenced file can still change afterwards. No automatic cleanup.
- A resizable inspector may squeeze a small window and late WebKit focus
  may disrupt editing. Keep it optional, test the actual native layout and
  responder routing, and keep controls usable without the workflow store.
  Don't add provider lifecycle, transcript parsing, diff, CI or PR features.

## Ordered implementation and verification plan

1. **Package, library and example resources.** Pin and resolve Yams, implement
   bounded storage primitives, schema/semantic validation and non-destructive
   example installation. Check the actual parser on valid block/flow examples,
   duplicate IDs/keys, hostile tags, depth, invalid paths, failed reads and
   edits across reload. Check both SwiftPM and app resource layouts.
2. **Run model and composer.** Implement the ordered transitions, version
   references, exact literal prompt and temporary context. Exercise missing
   outputs, rejection and revision, approval replay, retries, changed upstream
   results, history comparison and a full finish. Assert the actual next
   prompt uses accepted content and excludes unrelated text.
3. **Persistence and controller.** Save checked snapshots and immutable
   files; restore without live dependencies. Test task isolation, relaunch,
   multiple runs, changed definitions, interrupted/conflicting writes,
   missing or replaced results, stale callbacks and save failures.
4. **Native UI integration.** Add inspector, file discovery, run selection,
   editors, explicit Copy, import/review and history, offline navigation and
   quit handling. Keep the M1-M4 input, session and Git paths independent.
   Verify the original suite, formatting, `make test` and `make app`.
5. **Visible app.** In a disposable build with a distinct bundle ID, injected
   private support/credentials, synthetic Jira transport, private pasteboard,
   private tmux sockets and disposable dirty Git checkout, run `make run`.
   Exercise example editing/reload, live shell focus, freeform, revision and
   gates, verification retry, switching, quit and offline resume. Check real
   pane PIDs and shell-local state, artifact versions and Git guards. No
   live Jira, real Keychain, provider, trust prompt or paid action.
6. **Delivery.** Remove only owned fixtures. Update README, architecture,
   roadmap and this record with observed results, deviations and unverified
   checks. Distinguish real app/shell actions from simulated CLI output.

## Implementation findings

- `WorkflowDefinition` validates the composed YAML and saved snapshots.
  `WorkflowFiles` handles the library and bounded local I/O. `WorkflowRun`
  owns the composer and decisions; `WorkflowStore` publishes them separately
  from `WorkspaceStore`'s Git catalog. `WorkflowController` coordinates the
  native inspector, saves, reloads, imports and explicit clipboard handoff.
  There are no Git, PTY, tmux or provider commands in the workflow engine.
- Use Finder and the developer's editor for YAML/templates, a plain
  `NSTextView` for prompts, results and feedback, and side-by-side source
  views for comparison, not a diff engine. AppKit gives explicit control
  over substitutions, paste and per-editor undo. Import appends to a
  nonempty draft. A revision carries the previous prompt, rejected results
  and feedback; a retry keeps the editable prompt, not the results.
- The library deliberately limits YAML to 32 KiB, spaces instead of tabs,
  at most 16 leading spaces and 16 `-`/`:`/`?` characters per line, and 32
  opening flow delimiters overall. Even quoted `!`, `&` and `*` are refused
  in YAML. Put prose and punctuation in Markdown. The limits and the
  [persistence contract](../docs/architecture.md#manual-workflows) favor
  small local workflows over unbounded history. A full record or failed
  save is reported, not silently truncated or overwritten.
- A failing regression test showed a previously intact **Reopen** could
  silently become an empty draft if its source disappeared after inspection.
  A change in active result availability now stops the decision and updates
  the inspector. The developer can restore the bytes or knowingly reopen
  with empty results. The pending downstream draft stays intact.
- SwiftUI can construct hidden inspector content. Gate creation explicitly
  so freeform use only looks up task IDs. Also constrain the content's
  minimum width, not just the column's. With a changed-template warning
  AppKit had measured wrapped text at zero width and grown a 680-point
  window to 1,371 points. The same probe now stays at 680 points with a
  576-point minimum. No change to WebKit focus or transport was needed.

## Verification on macOS 26.7.3 arm64

**Automated:** `make test` passed **47 tests in nine suites**: all 36
M1-M4 tests plus 11 workflow tests. Coverage includes hostile and ambiguous
YAML, unsafe links and special files, installation collisions, accepted
inputs, opt-in context, missing results, failed approvals, revisions, retries,
reopening, stale callbacks and writes, checked records, interrupted result
publication, missing or byte-replaced Markdown and failed-save recovery.
M4's real Git tests include clean but unmerged commits and live sessions.
`make app` passed; checked the executable, plist and resource tree against
the sources. Swift formatting (four spaces, 120 columns) and patch whitespace
checks passed. The existing Command Line Tools linker warnings for missing
Xcode search paths remain.

**Visible application:** ran `make run` in a disposable copy with a distinct
bundle ID, private home, support directory, pasteboard and tmux root. Used
in-memory credentials and injected synthetic Jira responses, then a simulated
network failure in a fresh process. Compared the app sources and package
pins with the checkout; only delegate injection and a temporary in-process
AppKit/WebKit driver differed in the app sources. The packaged normal app
was built, not launched against the user's Keychain.

| Exercise | Evidence |
| --- | --- |
| Library and layout | The inspector was initially unloaded, then offered all four examples. Edited `investigate.md` directly in the fixture library and clicked Reload. The prior run stayed pinned; a new structured run used the marker and literal `{{no-execution}}`. |
| Real shells and handoff | Started `/bin/sh` through the app in a linked checkout and a freeform manual folder. Used xterm input and fresh shell responses. Edited the native prompt beside the live shell; the private pasteboard sentinel stayed until Copy Prompt. The copy equaled the preview, with zero xterm input events and unchanged tmux pane contents. |
| Issue context | Selected Summary from the real Add Jira Excerpt menu and checked the separate untrusted preview. Copy included exactly the suffix. Filtering out the issue removed it; the next copy omitted it. No fixture key, summary or description markers in saved records or Markdown. |
| Simulated CLI results | Supplied a fixture URL to the import handler for the investigation, then used the native result and feedback editors. Submitted plan A, requested a narrower revision and submitted B. Advance was disabled for both before approval. Compared A and B in the sheet. Approve alone stayed on plan; Advance prepared implementation with B, not A. Submitted implementation and verification and retried verification. |
| Switching and quit | Switched to the other task and back. Command-Q arrived with a pending verification edit and the delegate flushed it. A separate native window-close action saved pending review feedback. Another quit during Submit restored the reviewed attempt, not an automatic finish. |
| Offline relaunch | Selected the workflow-only Jira fallback (a second record seeded via the store), checked that Start needed an explicit folder, and exercised Other Jira workspaces and Other Jira sessions. No automatic attach or clipboard replay. The pending result was visible. The same shells answered with PIDs `76016` / `76098` and unexported values `bravo` / `alpha`. Finish was a separate control action. |
| Exact versions | The final pair of launches matched run `BC0721D3`, attempt `B3E715E0`, all three accepted predecessor IDs, both historical IDs and the full approval (`a450ad77d742...`). Independently hashed all six Markdown versions, including rejected A, approved B, both verifications and the final two-line result. |
| M4 guards | Used the app service with a disposable `main` checkout. Removal refused a clean in-use tree, then a tree with an untracked edit. Both refs still pointed to `68db524`. `MM note.txt` retained index blob `54310abc...` and working SHA-256 `0e2095fc...`; `?? private.txt` retained `1ea7114d...`. |

The driver needed to post Command-Q through the event loop, not call
`terminate` from inside a main-actor task, and wait for disk decisions rather
than assume a fixed UI delay. An immediate synthetic assignment response
occasionally triggered an AppKit table reentrancy warning during startup,
also reproduced with the unmodified M4 `WorkspaceView` and no workflow
index. The final online/offline exercise, with a short simulated search
delay, had empty stderr. After verifying zero attached clients, stopped
only the two identified fixture shells, confirmed both private servers
exited and removed the disposable build, driver, stores and repositories.

**Still manual:** Finder and external-editor integration, accepting the
native file/folder panels and macOS privacy prompts, physical keyboard and
IME input, Command-W (the close check used `performClose`), cross-app system
clipboard, Ghostty, small displays and other macOS versions. No live Jira,
real Keychain, signed-in provider interaction, trust approvals or paid
turns. The fixture results verify the review workflow, not an agent's
ability to produce a correct investigation, plan or implementation.
