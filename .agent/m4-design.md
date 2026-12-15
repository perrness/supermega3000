# M4 design: local Git workspaces

## Investigation and decisions before implementation

Baseline: `76d0b0d`, macOS 26.7.3 arm64, Swift 6.4, Apple Git 2.54.0
and tmux 3.8a. All 25 M1-M3 tests passed. A task, a Git checkout and a
live process have different lifetimes. Keep M3's task IDs and M2's private
servers, attach-only Resume, ownership checks and per-connection renderer.
Do not derive Git state from a terminal, or depend on Git to find a pane.

### Evidence

- [Worktree](https://git-scm.com/docs/git-worktree) on disposable local repos:
  `list --porcelain -z` put the main checkout first, with NUL-framed fields,
  empty record separators and even a multiline lock reason intact. `add
  --no-track -b ... -- <absolute path> <commit>` left a dirty original
  untouched. A nonempty destination caused failure **after** creating the
  branch. A failing [post-checkout](https://git-scm.com/docs/githooks#_post_checkout)
  left both branch and tree. `core.hooksPath=/dev/null` bypassed the hook,
  but [config hooks](https://git-scm.com/docs/git-hook) can be independent.
- [Status](https://git-scm.com/docs/git-status) `--porcelain=v1 -z` with
  explicit untracked, ignored and submodule checks reported `MM`, `??`
  and `!!` (including an ignored directory). Ordinary status looked clean
  after a commit. [Merge-base](https://git-scm.com/docs/git-merge-base)
  `--is-ancestor <task tip> <local base tip>` returned 1, the reverse 0,
  a missing ref 128. Non-forced Git removal refused a lock but happily
  removed the clean-looking **unmerged** tree, including the ignored file,
  retaining the branch. Git's check alone is insufficient.
- Verified the [enhanced search GET](https://developer.atlassian.com/cloud/jira/platform/rest/v3/api-group-issue-search/#api-rest-api-3-search-jql-get)
  and [v3 OpenAPI](https://dac-static.atlassian.com/cloud/jira/platform/swagger-v3.v3.json):
  `fields` takes a comma-separated list; `project` is an object and
  `components` an array, with string IDs (`ProjectDetails`, `ProjectComponent`).
  No new endpoint, scope, live tenant or write is needed.

### Design

1. Match by Cloud UUID, numeric project ID and optional component ID.
   Deduplicate matching repositories across components. A single match
   wins over the project default; conflicting matches require a choice;
   only zero matches use the default. Missing metadata and stale mappings
   never authorize a fallback. Display names are temporary native text.
   Show a suggestion without running Git; explicitly inspect it or choose
   a trusted main checkout in a native panel. Saving/replacing/forgetting
   a mapping is separate from selecting a repository or creating a tree.
2. One managed tree per stable `WorkspaceTask`; many independent sessions
   can start there. Use a task-specific ASCII `aw/` branch and directory
   derived only from the local ID or M3 digest. Show collisions and any
   numbered alternative for a retained branch **before** creation. Never
   adopt another checkout or reset an existing branch. Show committed
   local heads only; choose a base explicitly in the preview. Recheck
   its exact ref and object ID and pass the full ID, not a revision
   expression, to Git. Integration always means the current tip of that
   same local branch, not HEAD, an upstream or a guessed remote.
3. Use a small versioned, atomically written JSON catalog under Application
   Support, not a database or history of Git/tmux state. Serialize changes,
   reread before writing, and fail closed on unreadable data. Save only
   mapping IDs, paths, local filesystem identities and associations
   (task, repository, base, branch, destination, workspace ID). Keep issue
   text out of records, paths, commands, logs and tmux. Keep credentials in
   Keychain. This favors a single local user and small catalogs over queries,
   sync or automatic relocation.
4. Resolve chosen aliases to physical roots. Require the main non-bare
   checkout and its own `.git` directory. Keep linked trees under a private
   app-owned directory outside the original. Check canonical paths, filesystem
   identities of checkout and Git directories, the common Git directory,
   exact linked registration and actual branch. No name-only recovery.
   Moved, replaced or missing resources, failed adds and failed catalog
   writes require inspection; leave all files and refs alone. Offer refresh,
   manual folder use or explicitly forgetting stale metadata, not repair
   or recreation. Git and the catalog cannot commit atomically.
5. Keep blocking commands off the main actor. Use Foundation `Process`
   with separate arguments, bounded output and time, no stdin, optional
   locks, interactive prompts, inherited Git overrides or lazy fetches.
   Disable filesystem hooks and monitors; reject configured command hooks
   and external filters. Require trusted local repos, not a sandbox. Treat
   paths, refs and Git bytes as data. Tie UI results to their original
   task/selection. Use compact native controls, not another terminal pane.
6. Keep manual launch choices separate per task. Restore saved workspaces
   even without a session or visible Jira issue. Tag new managed sessions
   with the association ID in addition to the original M2 metadata. Check
   the original identity again on Start and **before** ending a session on
   Restart. Neither Resume, Stop, quit, disconnect nor remapping touches Git.
7. Confirm removal separately with exact path, branch and integration
   target. Recheck the saved association, ownership, live app panes
   (including detached, original and current directories), locks, in-progress
   operations, [hidden index flags](https://git-scm.com/docs/git-ls-files),
   changes including ignored files, and both commit tips immediately before
   non-forced `worktree remove -- <absolute path>`. Unknown is not safe.
   Never delete a branch. Serialize against app starts; no CLI can make
   this atomic with arbitrary editors or external Git processes. Close
   external users first. Squash/cherry-pick equivalence is not ancestry.

## Verification plan

Use real disposable repositories, private sockets, isolated app/credential
stores and synthetic HTTP. Exercise collisions and partial failures, dirty
and clean-but-unmerged states, stale confirmations and identities, missing
dependencies, relaunch, switching and offline recovery. Run `make test`,
`make app` and an isolated `make run`; drive the visible app and distinguish
observations from remaining manual checks. No provider actions or live Jira.

## Implementation findings

- Keep the full M3 ID for identity but use `jira-` and its last 20 hex digits
  for paths and branches. This keeps the destination, shell prompt and
  confirmation readable. Check path and catalog collisions independently.
  Apple Git refused a new loose ref differing only in case on this volume;
  compare prospective names conservatively even on case-sensitive storage.
- A second disposable probe initialized a **nested repository in an already
  tracked subdirectory** and made a commit only there. Both outer
  `status --ignored=matching --untracked-files=all` and `ls-files --others`
  were empty. After backing up the fixture, ordinary non-forced removal
  deleted the inner repository. Now compare the directory walk to the
  index, its parent directories and the linked `.git` file before removing.
  The cost is a full walk on removal and refusal even for stray empty
  directories. The regression test verifies the inner commit survives.
- Cap Git output at 16 MiB per stream and time at 10 seconds per invocation
  (30 for worktree commands). Drain stdout and stderr together. Treat
  warnings, overflow, timeouts and unsupported state as inconclusive.
  Background inspection is independent of tmux attachment. Mutations and
  managed launches share the session actor and a nonblocking directory
  lock. Neither that lock nor the final Git checks exclude external writers.

## Verification on macOS 26.7.3 arm64

`make test` passed **36 tests in four suites**, including all 25 M1-M3
tests. The new tests use synthetic HTTP, real disposable Git repositories
and private tmux sockets. They cover site/component precedence and conflicts,
renames, committed base selection, aliases and collisions, hooks, a failure
after Git added a tree, reuse, moved/replaced resources, damaged catalog,
missing tools, hidden/ignored changes, clean unmerged commits, changed tips,
locks, nested history and detached or manual sessions. Failed managed
Restart left the old PID running, including with Git unavailable.

One parallel test run encountered a transient lock failure on immediate
reuse. Explicitly unlock before closing the descriptor and handle interrupted
lock calls. The focused 18-test set then passed five repetitions under
parallel process load, followed by the full suite. `make app`, bundled
resource and plist checks, Swift formatting (four spaces, 120 columns)
and patch whitespace checks passed. The existing Command Line Tools linker
warnings about missing Xcode search paths remain.

**Visible application:** ran `make run` in a temporary build with a distinct
bundle ID, private home, catalog and socket root, synthetic Jira transport
and in-memory credentials. The final copy used the same app sources except
for delegate injection and an in-process AppKit/WebKit driver. It opened
visible windows through Launch Services in separate processes. The normal
bundle was built, not launched against the user's Keychain.

| Exercise | Observed |
| --- | --- |
| Creation and mapping | The first local preview used a fixture URL in place of accepting the folder panel. Selected `main` and created `aw/local-01`. Seeded the project mapping through the application service. A subsequent launch restored it. Native controls inspected the suggestion, saved and forgot a component override, then previewed and created `aw/jira-e846534f29f89c380f6a`. Creation did not start a pane. |
| Start and switch | Two Start actions launched `/bin/sh` in the two linked directories. xterm returned PID `11318` with shell-local `alpha` and `12219` with `bravo`. Switching, Detach and Resume preserved both. Independent Git and tmux queries matched the branches, directories and separate untracked edits. The catalog contained no fixture issue key, summary or project/component names. |
| Quit and reopen | Both private panes had zero clients. A fresh process with Jira offline resumed the same PIDs and shell variables via the sidebar. Confirming Stop ended only the Jira pane. Both worktrees remained; the issue workspace could be reopened offline without a session. Making the fallback sections siblings resolved an early AppKit table reentrancy warning; the final online/offline runs had empty stderr. |
| Removal | Dirty removal was disabled and rejected by the service. After clearing the test edit, opened the native removal dialog and created a new file **while it was open**. Confirming refused removal and preserved that file. After clearing only that fixture edit and refreshing, a fresh confirmation removed the clean linked tree and kept its branch. |
| Retained name and original | A subsequent preview offered `-2`, not a reset of the retained ref. Repeated offline recovery and guarded removal with Jira PID `23661`. Local `11318`, `alpha` and its edit survived. Both Jira branches and the local branch still pointed to `a58c3e77e91c`. The original stayed on `main` with the exact staged blob, different unstaged contents (`MM note.txt`) and original `?? private.txt`. |

Stopped the last test pane, verified no servers remained on the private
sockets and removed the disposable repos, app copy and driver. No live Jira,
real Keychain restore, agent sign-in, trust approval or paid work. AppKit events,
control actions and xterm input are not physical typing. Manual checks remain
for accepting the native folder panel and macOS privacy prompts, physical
keyboard/IME and clipboard behavior, Ghostty, real provider CLIs, authorized
Jira fields/permissions, and other macOS/Git versions. Use the same tmux
socket root and close external processes before removal: the app cannot
atomically detect every process or protect against a concurrent external edit.
