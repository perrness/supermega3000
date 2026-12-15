# Agent Workspace: implement M7 - Review and delivery

Implement **M7 only** in this checkout. Preserve working M1-M6 behavior
and any existing changes. Read the repository instructions,
[README](../README.md), [product vision](../docs/product-vision.md),
[roadmap](../docs/roadmap.md), [architecture](../docs/architecture.md)
and the records for [M1](investigation.md) / [plan](plan.md),
[M2 sessions](m2-design.md), [M3 Jira](m3-design.md),
[M4 Git workspaces](m4-design.md), [M5 workflows](m5-design.md) and
[M6 agent lifecycle](m6-design.md). Keep those records. Write your
investigation, design, plan and verification in `.agent/m7-design.md`.

**Success looks like this:** I open Review for a task and can tell exactly
which checkout and changes I'm reviewing. I can inspect the proposed branch
diff separately from edits still on my Mac, examine test results, compare
the work with the approved plan and acceptance criteria, and record what
remains unverified. If an agent edits a file while I review it, the old
evidence doesn't silently apply to the new version. I can prepare, edit and
copy a pull request title and description. Nothing is published for me.

## Starting point

M6 landed in `b01fcc1` with **57 tests in 11 suites** passing on macOS.
Inspect the current checkout and run the baseline; don't reset to that
commit. This is a local macOS 14+ SwiftPM app. Under `Sources/AgentWorkspace/`:

- `WorkspaceView` keeps one interactive terminal and an optional native
  workflow inspector. `WorkspaceTask.id` is the stable local or opaque Jira
  task ID. A task can have several sessions and runs. `TerminalController`
  can have a manual launch folder different from the saved worktree or a
  live pane's original directory. None alone identifies a review target.
- `WorkspaceStore` and `GitWorkspaces.swift` reconcile a managed worktree
  with Git. `ManagedWorktree.base` records the chosen local branch and its
  **starting** tip. `WorktreeStatus.baseTip` is the current local tip.
  `GitClient.changes` returns categories for safety checks, not a file list
  or a patch. Reuse `GitClient` and `CommandOutput` safeguards; don't weaken
  the stricter checks for worktree removal.
- `JiraController` provides optional, read-only, in-memory issue context.
  Mapped acceptance criteria, inline description text and workflow stage
  criteria are different sources. A task can outlive Jira access.
- `WorkflowRun`, `WorkflowStore` and `WorkflowController` own versioned
  attempts, inputs and approvals. M6 **Check Results** checks saved file
  integrity for one attempt. A matching `verification.md` is not a test
  pass. There is no implicit link from a run or agent turn to a Git change.
- `AgentActivity` reports partial provider signals independently of tmux
  attachment. M6 verified real CLI setup and synthetic event delivery, not
  signed-in hook dispatch. Review must work with observation off, offline,
  without a running process and without a workflow.

## Investigate and plan before implementing

Start read-only. Check Git status, run `make test`, trace the existing UI,
identity, storage and failure paths, and identify what can be reused.
Consult first-party Git and test-report documentation and run focused
experiments in disposable repositories. Compare actual Git output for a
diverged base, a file with both staged and unstaged edits, and unusual paths.
Do not assume a local comparison is identical to a hosting site's PR diff.

Before changing application code, tests or dependencies, write
`.agent/m7-design.md`:

1. Record sources, versions, baseline and findings. Distinguish documented
   behavior, observed results, fixture data, assumptions and unknowns.
2. Compare approaches for the native review UI, Git comparisons, test
   evidence, criteria, draft storage and handoff. Explain trade-offs,
   limits, recovery and any dependency. Prefer small, deterministic local
   features over a Git client, CI service or new agent harness.
3. Define what a review covers and how to detect changes. Work through an
   example where tests ran on a dirty tree, the base moved, an agent edited
   the same file again and the developer switched tasks mid-refresh.
4. Critically evaluate the design. How could it show the wrong diff, imply
   tests passed, leak private data, lose edits or disrupt a live terminal?
   Give an ordered implementation and verification plan with affected
   components, risks and observable acceptance checks.

Summarize the plan, then implement it. Proceed autonomously unless a
significant architectural decision, data-safety concern or genuine blocker
requires the developer's input.

## Required behavior

1. **Choose the right target.** Provide an optional native Review surface
   for a managed worktree or explicitly chosen trusted local checkout.
   Show task, repository, path, branch or detached state, HEAD, comparison
   base and relevant commit IDs. Let the developer confirm or change the
   comparison. Never silently substitute another checkout, `main`, the
   home folder, a suggested mapping or whichever terminal is attached.
   A missing repository must not block freeform sessions or workflows.
2. **Inspect actual changes.** Show a navigable file list and readable
   text hunks with additions, deletions and context. Distinguish committed
   branch changes from the merge base to HEAD, staged changes from HEAD
   to the index, unstaged changes from index to disk, and untracked paths.
   A file can appear in several groups. Don't imply local edits are in a PR.
   Account for additions, deletions, renames, conflicts, binary files,
   symlinks, submodules and oversized output. Make omissions, truncation,
   unavailable bases and incomplete reads visible, never "clean".
3. **Show real test evidence.** Implement at least one reproducible local
   results path, such as explicitly importing a bounded, documented subset
   of JUnit XML. Show the source, available run time and scope, counts,
   failures and skipped tests. Distinguish errors, no tests, not run,
   partial, stale and unknown evidence from a pass. Keep manual notes and
   agent claims distinct from parsed results. Import time, a green report
   or a commit ID alone doesn't prove the current working tree was tested.
   Don't require CI credentials or build a general command runner.
4. **Review acceptance criteria.** Show available criteria with their
   source and allow local criteria when Jira is absent. Let the developer
   explicitly select relevant workflow versions and inspect the approved
   plan and verification artifacts if available. Support a per-criterion
   assessment with evidence or notes, starting unverified. Expose failures,
   missing inputs and remaining manual checks. Tests, model text and file
   hashes never decide acceptance or change M5 approvals.
5. **Prepare a pull request, don't publish one.** Provide an editable local
   title and Markdown body with a useful starting structure for scope,
   changes, verification, risks and open questions. Flag local-only work
   and gaps in the evidence. Never generate a passing claim from missing
   or stale results. Preview the exact text and require an explicit copy
   action. Don't silently include Jira content, raw diffs,
   logs, prompts, paths or private identifiers. Preserve developer edits
   across refresh and task switches; make save, recovery and discard
   behavior clear. A local draft isn't a remote draft PR.
6. **Keep evidence current.** Scope reads and decisions to the chosen task,
   checkout, base, HEAD, index and working changes, plus the exact workflow
   attempt and evidence versions when selected. A filename, timestamp or
   status category alone is insufficient. Discard late reads. Revalidate
   before handoff. On a change, retry, reopen, relaunch or lost source,
   flag stale or unknown evidence and allow refresh without losing notes
   or silently applying an old assessment to new work.

Keep the terminal central. Use native, keyboard-accessible controls,
selectable text, light/dark appearance and labels that don't rely on color.
Keep slow reads off the main actor. Review must not detach, restart, resize
to an unusable layout, steal terminal focus or inject input.

## Boundaries

- Review is read-only with respect to Git and the checkout. No staging,
  discarding, committing, switching, fetching, pushing, merging, branch
  deletion, PR creation, CI triggers or Jira writes. Keep existing explicit
  M4 actions separate. No live service, new credentials, LLM API, terminal
  scraping, automatic workflow transitions or permission changes.
- Treat paths, refs, Git configuration, patches, reports, Jira and agent
  output as untrusted data. Use separate arguments, literal path handling,
  unambiguous filename framing and bounded reads. Prevent external diff
  drivers, text conversion, hooks, filters and lazy network fetches. Never
  follow links outside the selected scope, execute report content, resolve
  external entities or render active markup. Don't log or cache raw private
  content. Store intentional user edits outside the checkout.

## Verification and delivery

- Add focused Swift Testing cases with real disposable Git repositories
  and linked worktrees. Cover moving bases, mixed changes to one path,
  untracked files, hostile names, unsupported content, stale results and
  switching targets. Exercise real report samples, malformed/oversized
  inputs, failures, skips, changed workflow versions and draft isolation.
  Prove a forged "all tests passed" cannot check off a criterion.
- Run `make test`, `make app` and an **isolated** `make run` on macOS.
  Follow [M6's visible app setup](m6-design.md#visible-app-interaction).
  The normal app restores Keychain on launch. Use a disposable home, app
  support, provider directories, private tmux sockets and pasteboard,
  synthetic Jira and an isolated credential store. No live accounts,
  trust grants, paid turns, real remotes or publication. Report blocked
  checks rather than touching the developer's data.
- Interact with the visible app. Review a managed worktree and a separate
  manual checkout, inspect hunks, import results, assess criteria and edit
  a draft. Change a reviewed file externally, switch tasks, quit and reopen
  offline. Verify stale evidence, draft recovery, explicit copy and the
  same running shell and local state. Compare Git refs, staged blobs,
  working and untracked bytes before and after review. Verify existing
  workflow decisions and worktree removal protections still hold.
- Clean up only your fixtures. Update README, product vision, architecture,
  roadmap and the M7 design record. Report exact evidence and remaining
  manual checks, separating real Git and visible-app behavior from
  simulated inputs.
