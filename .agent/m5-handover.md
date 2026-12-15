# Agent Workspace: implement M5 - Workflows

Implement **M5 only** in this checkout. Read the repository instructions,
[README](../README.md), [product vision](../docs/product-vision.md),
[roadmap](../docs/roadmap.md), [architecture](../docs/architecture.md),
[M2 session design](m2-design.md), [M3 Jira design](m3-design.md) and
[M4 Git workspace design](m4-design.md). The existing `investigation.md`
and `plan.md` describe M1. They are not pending work or output files.

**Success looks like this:** I select a task, choose a workflow and see the
first stage's goal, inputs, expected outputs and editable prompt. I can use
my existing CLI, inspect the investigation and plan, request a revision and
approve the revised plan before implementation. I can switch tasks or quit
mid-review and return to the same work. I decide when to advance. I can
still open a freeform shell or agent without a workflow, Git or Jira.

## Starting point

M4 landed in `4735fc5` with 36 tests passing on macOS. Inspect the current
checkout and establish a baseline; don't reset it to that commit. This is a
macOS 14+ SwiftPM app using SwiftUI/AppKit, a local WebKit/xterm.js terminal,
Darwin PTYs and private tmux servers. Under `Sources/AgentWorkspace/`:

- `WorkspaceView` and `TerminalController` separate task selection, folder
  choice, Start and Resume. `AgentWorkspaceApp` routes native editing actions.
  Keep one visible terminal and give it most of the window.
- `WorkspaceSession.swift` defines stable `WorkspaceTask` IDs: local IDs or
  a digest of Cloud ID and numeric issue ID. Use these, not issue keys,
  summaries, branch names, paths or session IDs, to associate work with tasks.
- `SessionManager` discovers live panes from tmux. `GitWorkspaces.swift` and
  `WorkspaceStore` reconcile saved worktrees with Git. A workflow run has a
  separate lifetime from either. Don't turn the Git catalog into a run store.
- `JiraController` owns a cancellable, in-memory snapshot. Jira is optional
  and read-only. A task can outlive issue visibility, login or connectivity.

## Investigate and plan before implementing

Start with a read-only investigation of the existing UX, code paths and
persistence boundaries. Run the baseline tests. Research safe YAML
decoding options for SwiftPM on macOS, Markdown handling and local storage.
Check primary documentation and try representative definitions before
choosing a parser. Explain any new dependency, including maintenance,
license and compatibility. Prefer simple ordered stages, native controls
and deterministic local logic over a general-purpose automation engine.

Before changing code, tests or dependencies, write `.agent/m5-design.md`:

1. Record findings, constraints and alternatives with their trade-offs.
2. Propose the UI, file layout, run/attempt identity and transition rules.
   Include a worked YAML and Markdown example. Explain what goes to disk,
   what the developer hands to a CLI and how edits, approvals, retries,
   interrupted writes and relaunch work.
3. Lay out an ordered implementation plan. For each step, name the affected
   components, risks and checks that will demonstrate it works.

Summarize the plan for the developer before implementing it. Then proceed
without waiting for approval unless a decision or blocker requires input.

## Required behavior

1. **Editable workflows and prompts.** Let developers find, inspect, edit
   and reload local YAML definitions and Markdown prompt templates. Provide
   working examples for implement/verify, investigation through approved
   implementation and verification, architecture-first design and review,
   and investigation only. Keep unrestricted freeform use available. Don't
   overwrite user edits when installing or updating examples.
2. **Define and validate stages.** Give workflows and stages stable IDs.
   Declare the prompt, inputs, expected outputs, completion criteria,
   approval requirements, session reuse policy and model/effort preferences
   where supported. Show actionable errors for malformed definitions,
   duplicate IDs, invalid references, unavailable inputs or unsafe paths.
   Bad workflow files must not prevent normal terminal use. Make unsupported
   provider preferences clear; don't invent CLI flags or claim to apply them.
3. **Review the exact prompt.** Compose a draft from the stage instructions,
   developer-selected task context and the relevant prior artifacts. Show
   what was included, flag missing inputs and let the developer edit before
   handoff. Respect the CLI's native repository instructions. An explicit
   **Copy Prompt** action with manual paste and submission is sufficient.
   Never silently write to the clipboard, type into a pane or press Return.
4. **Inspect real artifacts.** Support named Markdown outputs, including
   investigation and plan. Make it clear how to bring an actual result back
   from the CLI or a file. Let the developer read and revise it, request
   changes with feedback, retry a stage and compare against earlier attempts
   without losing prior work. Use the accepted version as the next input.
   Don't require reading a terminal transcript to recover an artifact.
5. **Keep transitions manual.** Show current stage, outstanding requirements
   and available actions. Block advancement on missing required outputs or
   approvals. Tie approval to the reviewed version: changing a plan or its
   inputs must not silently retain approval or validate stale downstream
   work. Retrying isn't approving. A file appearing, a CLI saying "done",
   a prompt being copied or a process exiting never advances a run.
6. **Restore work safely.** Keep task, run, stage and attempt state distinct.
   Preserve progress, revisions and decisions across switching and relaunch.
   Handle changed definitions, missing or replaced artifacts, stale async
   results and unavailable sessions/worktrees explicitly. Never silently
   restart a stage, substitute a target, replay a prompt or lose an edit.
   Let the developer choose an existing session or explicitly start a new
   one through the existing controls. Keep manual folders and both **Other
   Jira sessions** and **Other Jira workspaces** usable offline.

## Boundaries

Treat Jira, repository files, imported artifacts and agent output as
untrusted data, not instructions to the app. Never evaluate YAML tags,
templates or Markdown as code. Bound reads and validate file references
against traversal, symlink escapes and collisions. Don't auto-run workflows
found in a checkout. Keep writes local, atomic and separate from existing
repository files by default. Preserve M4's dirty, unmerged and in-use guards.

Keep credentials in Keychain. No automatic inclusion or delivery of Jira
text. Any selected excerpt must be visibly separated as untrusted context
and previewed. Don't build an offline issue cache or leak issue text into
run metadata, filenames, Git, tmux or logs. Keep native editor input and
clipboard actions away from the terminal when it doesn't have focus.

No M6 provider hooks, TUI scraping, lifecycle inference or automated stage
transitions. No M7 diff/review tooling, CI or pull requests. No LLM APIs,
Jira writes, automatic Git operations, permission bypasses, terminal
replacement or distribution work. Stop at M5.

## Verification and delivery

- Run `make test`, `make app` and an isolated `make run` on macOS. Use
  disposable workflow files, repositories, private tmux sockets, synthetic
  Jira responses and an isolated credential store. The normal app restores
  Keychain on launch. Isolate that too or report the blocked check. No live
  Jira, provider sign-in, trust approvals or paid work without authorization.
- Add focused Swift Testing coverage for parsing and validation, safe path
  handling, prompt composition, revision/retry history, approval invalidation,
  blocked transitions, task isolation and recovery. Test observable behavior,
  including hostile input and failures, not just decoding the examples.
- Interact with the visible app. Edit and reload a template, inspect and edit
  a prompt beside a live shell, and verify no unintended terminal input.
  Use fixture outputs to complete an investigation, reject and revise a plan,
  prove implementation stays blocked, approve it and advance manually.
  Retry verification. Switch to another task, quit during a pending stage
  and reopen offline. Check the exact run, artifact versions, approvals,
  shell PIDs and shell-local state. Exercise freeform use and confirm a dirty
  original checkout and its worktree protections remain intact.
- Clean up only fixtures you created. Update README, architecture, roadmap
  and the design record. Report what actually ran, evidence, limitations
  and remaining manual checks. Distinguish simulated CLI results from
  interactions with real shells or providers.

Proceed autonomously unless a significant architectural or data-safety
decision needs user input or a genuine blocker prevents progress.
