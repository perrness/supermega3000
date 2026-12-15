# Agent Workspace: implement M4 - Git workspaces

Implement **M4 only** in this checkout. Read the repository instructions,
[README](../README.md), [product vision](../docs/product-vision.md),
[roadmap](../docs/roadmap.md), [architecture](../docs/architecture.md),
[M2 session design](m2-design.md) and [M3 Jira design](m3-design.md).
`investigation.md` and `plan.md` describe M1, not pending work.

**Success looks like this:** I select a Jira issue, see a suggested local
repository, confirm the base branch and create an isolated worktree. I start
a shell or agent there, switch tasks and come back after quitting the app.
My original checkout and its uncommitted changes are untouched. I can find
the worktree even after the shell exits, and resume a live shell without
Jira. I can still choose any folder and work without Git or Jira.

## Starting point

M3 landed in `76d0b0d` with 25 tests passing on macOS. Jira verification
used fixtures, not a live tenant. Inspect the current checkout before editing.
This is a macOS 14+ SwiftPM app using SwiftUI/AppKit, a local WebKit/xterm.js
terminal, Darwin PTYs and private tmux servers. Under `Sources/AgentWorkspace/`:

- `JiraClient.assignments` requests `key,summary,status`. `JiraIssue` has no
  project or component data yet. `JiraController` owns the in-memory snapshot,
  selection and cancellation. Keep Jira optional and read-only.
- `WorkspaceSession.swift` defines stable `WorkspaceTask` IDs: `LOCAL-01`
  through `LOCAL-03` and `jira-v1-` plus a digest of Cloud ID and numeric issue
  ID. Do not replace these with mutable issue keys, branch names or paths.
- `WorkspaceView` separates task selection, folder choice, Start and Resume.
  `TerminalController.directory` is currently one shared launch choice.
  Never silently carry a managed worktree over to a different task.
- `SessionManager` discovers live sessions from tmux, not a database.
  `TerminalLaunch` sets the original working directory for new processes.
  Preserve the existing ownership checks, `@aw-task`, `@aw-directory` and
  attach-only resume path. Worktrees outlive processes and are not sessions.

## Investigate and design first

Check the installed Git version and official [worktree](https://git-scm.com/docs/git-worktree),
[status](https://git-scm.com/docs/git-status) and [merge-base](https://git-scm.com/docs/git-merge-base)
semantics using disposable repositories. Verify Jira Cloud project/component
fields against the supported API. Before coding, briefly document decisions
and trade-offs in `.agent/m4-design.md`: mapping precedence, repository and
task identity, base selection, naming, storage, recovery and removal safety.
Prefer the installed Git CLI via Foundation `Process`, native controls and
minimal local records (system SQLite if warranted). Avoid a second source of
truth for Git or tmux state.

## Required behavior

1. **Map repositories.** Let the developer choose trusted existing local
   repositories and save, edit or forget mappings for a Jira project and
   optionally a component. Scope mappings to the site and use stable IDs.
   Prefer a unique component match over a project default. For conflicting,
   missing or stale matches, explain and let the user choose. Allow manual
   selection and override, including for local tasks. A mapping is a
   suggestion, not authorization to run Git or start an agent.
2. **Preview and create.** Show the repository, explicit local base branch,
   predictable task-specific branch and destination before making changes.
   Use safe, stable identifiers, not raw Jira text. On explicit action,
   create a linked worktree outside the original checkout from the selected
   committed base. Never switch, stash, reset or clean the original checkout.
   Detect invalid refs, occupied paths and branches already in use. Reuse a
   verified existing workspace rather than duplicating or overwriting it.
   Surface partial failures with a safe retry or manual recovery path.
3. **Associate and restore.** Remember the task, repository, base, branch and
   worktree across launches. Reconcile with Git before use; handle moved,
   removed, renamed or replaced resources without silently recreating them.
   Launch Shell, Codex or Copilot in the chosen worktree only on Start. Keep
   multiple sessions distinct. Resume never creates a worktree or process.
   Restart must validate the original target before ending the old session.
   Preserve manual folders, native editing, switching, Detach, confirmed
   Stop/Restart, Copy Attach Command, Ghostty and **Other Jira sessions**.
   Filtering, reassignment, disconnect or missing Git must not hide live panes.
4. **Protect work.** Show the actual branch, path, change status and whether
   the worktree tip is reachable from the intended integration branch. A clean
   tree can still contain unmerged commits. Never remove a worktree on Stop,
   quit, disconnect or mapping changes. Removal requires a separate explicit
   confirmation naming the exact target. Recheck ownership, Git state and
   live sessions immediately before acting. Refuse the main checkout, foreign,
   locked or in-use trees (including detached sessions), staged, unstaged,
   untracked or ignored files at risk, unmerged commits and uncertain state.
   Use Git's non-forced worktree removal only; leave the branch intact.

## Boundaries

Keep Git local and off the UI thread. Use separate arguments, validated refs
and canonical paths, machine-readable output and bounded process handling.
Account for spaces, option-like names, symlinks, Git hooks and stale async
results. Treat Jira content and Git output as data, never shell syntax,
terminal input or agent instructions. Keep credentials in Keychain and issue
text out of persistent workspace records, Git, tmux and logs.

No automatic fetch, clone or pull. No push, merge, branch deletion, force,
prune or recursive filesystem cleanup in the app. No Jira writes, workflow
engine, prompt automation, provider hooks, LLM APIs, diff review, PR tooling,
CI, distribution or terminal replacement. Stop at M4.

## Verification and delivery

- Run `make test`, `make app` and `make run` on macOS. Use isolated app data,
  synthetic Jira responses, private tmux sockets and disposable local Git
  repositories. The app restores Keychain on launch: isolate that too, or
  report any launch check that cannot safely run. Never test mutations on
  this checkout or the user's repositories, sessions or account.
- Add focused Swift Testing coverage for mapping precedence and ambiguity,
  stable naming, collisions, relaunch and stale records, missing dependencies,
  partial failure and removal guards. Exercise real Git, not just mocked
  commands. Include a clean but unmerged tree and changes after confirmation.
- Interact with the visible app. Start two shells for different tasks in
  separate worktrees of one disposable repo, one via a Jira fixture. Verify
  paths, branches, isolated edits and an unchanged dirty original checkout.
  Switch, detach, quit and reopen offline. Verify PIDs and shell-local state.
  Stop one, reopen its workspace, demonstrate refused and safe removal, and
  verify the other shell, original files and retained branches are intact.
- Clean up only fixtures you created. Update README, architecture, roadmap
  and the design record. Report what actually ran, evidence, limitations and
  remaining manual checks. No live Jira, provider sign-in, trust approvals or
  paid agent work without explicit authorization.

Proceed autonomously unless a significant architectural or data-safety
decision needs user input or a genuine blocker prevents progress.
