# Architecture of Agent Workspace

## Decision

Use a SwiftPM macOS executable, SwiftUI `NavigationSplitView`, AppKit repository
selection and up to four `WKWebView` instances hosted by `NSViewRepresentable`.
Swift owns launch decisions, PTYs, errors and controls. Only the terminal surface is
web-rendered. No local server, runtime asset downloads, Node runtime for the
app, or JavaScript application framework.

I found no documented public AppKit or SwiftUI control for embedding Terminal.app
or a VT emulator. A PTY transports bytes; it does not draw a screen. Scripting
Terminal.app would control another window, not embed it. SwiftTerm offers an
AppKit terminal and local process support, but is excluded by the product
constraints. No private frameworks, custom emulator or external terminal
installation are used for rendering.

```
SwiftUI window -> one terminal controller -> 1–4 independent terminal panes
                     |                          local machine
    WKWebView        |       Darwin PTY         isolated tmux server
    xterm.js  <->  Swift  <->  tmux client  <->  pane PTY  <->  shell or CLI
```

## Manual workflows

`WorkflowInspector` lists independent `WorkflowStep` prompts beside the
terminal. The expanded step and edits belong to the open inspector, keyed by
the selected task or session. Opening another prompt never marks it. Hiding
the inspector doesn't replace the WebKit view. See
[usage](../README.md#use-a-workflow-optional).

`WorkflowStore.examples()` reads only the named Markdown templates from
`Workflows/` under Application Support, falling back to the app bundle per
file. Local templates must be regular, owned UTF-8 files without links,
at most 32 KiB. No checkout scan, YAML parsing, run creation, result polling
or writable library is needed. `WorkflowTextView` uses a plain AppKit editor
with per-editor undo and no rich paste, link detection or substitutions.

**Copy Prompt** checks the task and copies the edited text without file
instructions or earlier results. **Add Link to Issue** opts into one previewed
URL built from the GitHub or Jira issue identity. Recheck it against the
visible issue and task source before touching the pasteboard. Never pull URLs
or content from issue bodies. Only the developer pastes into the CLI.

**Open Markdown** keeps the chosen URL and expansion state in memory per
task or session. `WorkflowMarkdown` reuses the bounded, non-link-following
Markdown import and `IssueBlock` parser off the main actor. The read-only
`IssueBody` renders in the panel, with the same link and embedded content
rules as GitHub issues. Replacing, closing or reloading a file retires the
old view and its read. Neither the file path nor the content goes to tmux,
the prompt or a saved run.

**Recent** is shared across repositories and sessions. `WorkflowController`
keeps the last ten distinct Markdown paths in local preferences, not the
contents or session associations. Opening a recent path reuses the picker’s
read checks and only changes the current selection. Failed opens remove
stale entries. Redisplaying an already open file doesn't reorder the list
or undo a clear.

The optional mark is a session-local `@aw-workflow-v1` tmux option. Its
only value is a known step ID, never a prompt or issue link. A pre-launch
mark travels with the exact `LaunchRequest`. For live changes, check the
selected task and session, revalidate the pane and use `if-shell -F` with
the ownership marker before setting or clearing the option. Discovery reads
the mark alongside the existing metadata. A missing or unknown step means
unmarked. It is not part of session identity or agent activity. Restart
creates a new, unmarked session.

### Earlier runs

The sidebar indexes saved workflow task IDs without loading prompts.
The Markdown reader can display earlier artifacts. No prompt or pin
changes the stored run records. See the [original run format](../.agent/m5-design.md).

**Delete Saved Task** verifies the workflow record and captures the task
folder identity and record revision for confirmation. The store rechecks
both under the workflow lock before moving that folder to the macOS Trash.
The controller retires stale index reads after the move. Neither issue
provider, the worktree catalog nor tmux participates in deletion.

## Review and local handoff

`WorkspaceView` swaps the task sidebar for `ReviewFileSidebar`.
`ReviewSplitView` puts a continuous diff beside the existing terminal.
The same WebKit view, connection ID and PTY survive opening, resizing and
closing Review. The workflow inspector stays mounted so its unsaved edits
survive the switch. Without a session, the diff fills the detail column.
See [Review usage](../README.md#review-local-changes).

### Read-only comparison

- `ReviewContext` follows the selected session ID and its original checkout.
  A worktree ID must match the saved tree, task and directory. A session
  launched in the main checkout ignores any other saved worktree for the
  same task. Without a session, use the task's selected launch checkout.
  Never use a terminal's current directory or a mapping as a path.
- Additional comparisons are explicit. Keep the chosen checkout identities
  in memory by `ReviewContext` across visits.
  Accept trusted main checkout directories and registered app worktrees;
  don't scan neighboring folders, change the active repo or infer authorship.
  Recheck each independently on open, refresh and while active. A failed
  comparison doesn't replace or invalidate another.
- `ReviewGit` checks directory identities, repository and admin paths,
  registration and actual branch or detached HEAD. For managed work, also
  check the saved task association and worktree pointers. Recheck HEAD,
  the current branch and the index across each read. Comparison requires
  no other branch, shared history or remote.
- Reuse the [Git process boundary](#execution-and-removal). Before discovery,
  check storage and list config keys without following includes. Refuse
  includes, redirected storage, alternates, external filters and configured
  command hooks. Disable text conversion, external diff, index refresh,
  lazy fetch and global attributes/excludes. Use literal arguments and
  bounded output, never shell interpolation or a patch header as a path.
  Git itself and the local object database must be trusted; this isn't
  isolation from a malicious local writer.
- `git diff --cached` compares HEAD to the index, using the empty tree
  before the first commit. Match NUL-framed `--raw` and `--numstat` records by exact
  path bytes, including both names for renames.
  `ls-files --stage -v` identifies blobs, modes, stages and hidden entries.
  Use `diff-files` with `--ita-invisible-in-index` for intent-to-add and
  `ls-files --others --exclude-standard` for other non-ignored entries.
  No path is collapsed across groups. Git warnings, incomplete framing and
  unsupported encodings fail the read. Bound each pipe at 16 MiB and raw
  change, index and path listings at 16,384 NUL fields each.
- `ReviewDisk` compares actual owned regular-file bytes and owner-executable
  bits with the index, not stat-cache guesses. Open directories without
  following links, read leaves relative to them, and hash link text without
  opening targets. Match Git's blob framing and object format for index
  comparison. Raw bytes may differ from Git's normalized view. Bound disk
  reads at 16 MiB per entry and 128 MiB total. Conflicts, hidden flags,
  submodule interiors, collapsed directories and unreadable entries make
  the snapshot incomplete. This does **not** replace the stricter M4
  removal check, which also protects ignored work.
- Read Git blobs by full ID in batches and verify working files against
  the snapshot. `ReviewPatch` compares byte lines of UTF-8 source off the
  main actor. Split large edits around matching lines before computing
  bounded collection differences. Limits are 4 MiB per side, 64,000 lines
  combined and 16 KiB per line. Report binary or unsafe text, links,
  gitlinks and unsupported sizes inline.

### Refresh and navigation

`ReviewController` refreshes on open, on activation and on request. While
active, `ReviewMonitor` listens for filesystem events in the checkout and
in the common Git directory of a linked worktree. Events only trigger a
fresh read. Coalesce bursts of writes, check every 20 seconds when idle
and retry every two seconds on errors or if monitoring is unavailable.
Visit and request identities prevent late results from replacing another
checkout. An unchanged snapshot leaves
the table intact. When files change, reuse previews only for unchanged
paths, groups and versions on the same checkout and HEAD. A failed
checkout drops out of the diff until a read succeeds. These checks
are observations and cannot lock out concurrent filesystem changes.

`ReviewFileBrowser` groups files by checkout and Git status, filters by
path and retains the current path across refreshes. The same path may
have both staged and unstaged changes. Load previews near the selection
first. When estimated preview data reaches 64 MiB, evict distant previews
and load a window around the selected file. Keep the visible files and
two neighbors on each side of the selection, even if they exceed that
target. Retain line counts for evicted files. The cache is per visit.

**Viewed** marks apply to individual changes. Checking a file collapses
it, and disclosing it again leaves the mark intact. Path and status
filters set the scope for progress before **Hide viewed** removes marked
changes from navigation and the diff. To resume a review, the controller
keeps only marked file metadata in memory by context and checkout.
Restore marks on the same branch (or the same detached HEAD) only when
the group, exact path bytes, rename source, change type, modes and both
versions match. Entries with a comparison error have no restorable mark.
No patches or marks are written to disk.

`ReviewDiff` indexes file sections, hunk offsets and original line numbers.
A single `NSTableView` reuses visible rows. File headers float during
scrolling. Sidebar jumps and scroll tracking are separate, so highlighting
the visible file does not force it back to its first line. Wrapping and
syntax color affect only rendering. A rendered diff is for reading,
not patch application.

### Selection and session input

Both copy and chat actions check the current visit and document. Split
selections by file and contiguous code range. Removed lines use the
old path on renames. A mixed selection includes both ranges. Include
checkout and branch when multiple repositories are visible and use full
paths for duplicate checkout names.

**Copy** writes references and fenced source to the pasteboard. **Add to
Chat** inserts only printable, single-line references through xterm's
paste API using structured JavaScript arguments. Check the captured
session, checkout, connection ID, live attachment and agent program at
insertion. Focus the existing visible terminal and leave Return to the
user. This action is unavailable for shells. The CLI controls its own
input state. The app never interprets the terminal to detect a prompt.

Review leaves any earlier `Reviews-v1` records on disk untouched and
does not depend on workflow, Jira, XML or draft storage.

## Repository and issue identity

A selected main checkout provides a scope for every new session. Each
`repo-v1-` ID hashes the canonical checkout path and the device, inode and
birth time of both the root and its `.git` directory. The repository alone
identifies work started with **New Session**. For a local task or issue,
`WorkspaceTask.scoped(to:)` appends `--` and that repo ID to the source ID.

| Source | Identity within a checkout |
| --- | --- |
| Local | `LOCAL-01` through `LOCAL-03` |
| Jira | `jira-v1-` plus SHA-256 of `lowercase-cloud-uuid:decimal-issue-id` |
| GitHub | `github-v1-` plus SHA-256 of `lowercase-owner/repo:decimal-number` |

All digests use UTF-8 and 64 lowercase hex digits. Provider lookups use
`task.source` so the same Jira assignment remains visible across checkouts.
Sessions, earlier workflow runs and worktree associations use the full ID.
Renaming an issue leaves that ID intact. A second clone of the same repo
gets separate history. Choosing another repo preserves the Jira selection
and clears any GitHub selection.

The sidebar lists each live pane once by session ID under **Running sessions**,
above the issue and task lists. Sessions remain reachable across repositories,
filters, missing issues and legacy IDs. Session rows resolve issue keys from
the loaded provider lists before search and status filters. Branch labels
come from Git's worktree list, grouped by saved repository and matched by
the session's launch directory. A linked checkout must also match its saved
worktree ID and task. The read runs outside the tmux actor and a later
refresh supersedes earlier results. Missing labels never block attachment.
Resuming resolves the saved checkout identity from the catalog when possible.
Attachment is independent of Git, provider access and checkout availability.
**Other worktrees** and **Saved tasks** show unlisted work in this repo.
**No Repository** also exposes legacy runs without guessing their checkout.

**Hide from Sidebar** stores only task IDs in local preferences. Issues
use their provider identity across checkouts and local tasks use their
full ID. The sidebar excludes hidden items before counting and truncating
results and suppresses duplicate worktree and workflow rows. **Hidden
items** gets labels from current provider snapshots and local work. Running
sessions are listed independently.

## GitHub issues

`GitClient` reads one local `remote.origin.url` without config includes.
Accept standard github.com origins with a validated owner and repo. Pass
only `github.com/owner/repo` to `gh issue list --repo` via separate process
arguments. Run outside the checkout with prompts disabled and a fixed host.
GitHub CLI owns authentication. The app displays a generic failure without
echoing a remote URL or CLI diagnostics.

Fetch open issues in increments of 50 plus a lookahead row. Bound command
time and output, recheck the origin after fetching and reject malformed
records or duplicate numbers. Only the latest request for this checkout
can publish results. Search and issue text stay in memory. Parse the selected
description with Foundation's Markdown parser off the main actor. Use block
and inline presentation intents to populate the native issue reader. Build
the issue link from the validated slug and positive issue number.
Neither provider supplies terminal input. Suggested Git names may include
issue text and are visible before Start.

## Jira Cloud boundary

### Connection and privacy

This private single-account build uses Jira Cloud with email and a scoped
API token. See [setup and recovery](../README.md#connect-jira-cloud-optional)
and [the decision record and official sources](../.agent/m3-design.md).
The user needs Jira access, `read:jira-user`, `read:jira-work`, Browse
Projects and visibility of the requested issues, fields and comments.
No Data Center, custom domains, customer token collection, shared client
secret, MCP connection or provider sign-in.

`JiraClient` is an actor. It accepts a single ASCII tenant label under
`atlassian.net`, looks up `/_edge/tenant_info` over HTTPS **without** auth,
then pins the returned UUID. Only the fixed HTTPS gateway
`api.atlassian.com/ex/jira/{cloudId}/rest/api/3/` receives the Basic header.
Use an ephemeral `URLSession` without cookies, URL cache, shared credentials
or redirects. Never follow response URLs or render server errors. Distinguish
rejected credentials, permission and visibility failures, `429` with
`Retry-After`, connectivity and invalid responses. Retry is user-initiated.

Verify `GET myself` before saving. `JiraKeychain` performs blocking Security
calls off the main actor. The site, pinned UUID, account, field choice and
credential are together in one local generic-password item under service
`local.agentworkspace.app.jira-cloud.v1`, scoped by Cloud ID and Jira account
ID. Use the default macOS login keychain for this SwiftPM build; rebuilding
can cause macOS to ask for access again. No defaults, token files, command
arguments, environment, WebKit storage or issue database. Restore independently
of tmux and check the account ID before loading assignments again. Disconnect
cancels outstanding reads and discards the snapshot and filters before deleting
that item. A deletion failure retains the scope for retry, not an active account.
Remote token revocation remains the user's responsibility.

### Reading issues

- `GET search/jql` uses `assignee = currentUser() AND statusCategory != Done`
  across projects, ordered by update time and key. This filters by
  [Jira status category](https://support.atlassian.com/jira/kb/how-to-search-using-statuscategory-statuscategorychangeddate-function-with-jql/)
  on every page. Follow opaque `nextPageToken`s,
  reject cycles or incomplete pagination and deduplicate by numeric ID.
  Fetch key, summary, status, project and components. Search and status
  filtering are local. Large assignment sets cost more reads up front.
  There is no polling or offline issue cache.
- On a nonempty refresh, check `GET field` for one visible custom field
  matching the configured name (case-insensitive) or exact ID. Only validated
  `customfield_` IDs with decimal digits enter the request. Read
  `GET issue/{id}` with `updateHistory=false` and just the description and
  verified field. Inline criteria remain in the description, not inferred.
  `GET issue/{id}/comment` requests visible comments newest first, 20 at
  a time, advancing by actual count against `total`. Offset pages can shift
  as others comment; deduplicate IDs and refresh to reconcile.
- `JiraController` cancels superseded account, list and context work and
  checks cancellation after suspensions before publishing data. A hidden
  selection loses its context. Loss of issue access removes the affected row;
  expired access clears the snapshot. A comment-only failure can be retried
  without losing the description. Failed Jira reads never gate tmux discovery.
- All issue content is untrusted. Convert [ADF](https://developer.atlassian.com/cloud/jira/platform/apis/document/structure/)
  nodes and supported marks to the same native blocks as GitHub Markdown.
  Keep ADF text literal and retain its plain string representation.
  The reader uses selectable native text in the workspace and the popover.
  Only HTTP(S) links with a host and no credentials are active. No HTML
  execution, remote embeds, JQL from search input, terminal input or
  automatic prompt inclusion. **View in Jira** and **Add Link to Issue**
  build a browse URL from the validated account site and issue key.
  Route editing through the key window's native responder unless the attached
  terminal itself has focus. A late terminal load must not steal a field editor
  or sheet's keyboard input.

## Git workspaces

The catalog owns the association between a task and a worktree, Git owns
the checkout and refs, and tmux owns live panes. Each checkout and task
pair can have one managed worktree and many sessions. The app reads current
Git state on demand.

### Selection and persistence

- `JiraClient` decodes positive decimal project/component IDs from existing
  search results. Invalid mapping metadata doesn't discard an issue. Match
  Cloud UUID + project ID + optional component ID, never a name or key.
  Collapse multiple component hits on the same repository. One distinct hit
  wins; conflicting hits require a choice; only zero hits use the project
  default. Never substitute another checkout for a stale suggestion.
  Offer the suggestion in the repository menu without switching automatically.
- `WorkspaceStore` uses one atomically replaced `workspaces-v1.json` under
  `~/Library/Application Support/Agent Workspace/`. Store mapping keys and
  active and recent repository identities, plus task ID, workspace UUID,
  original base ref and commit, branch, path and directory identities for
  each managed tree. The names can include a slug from an issue key and title.
  Store no account credentials, descriptions, assignment history or session
  index. Reject malformed or duplicate records. For catalog changes and managed starts,
  lock the private directory across instances and reread under the lock.
- A repository must be the physical root of a main checkout with its own
  `.git` directory, separate from app storage. Resolve aliases and compare
  device, inode and birth time for the original, `.git`, linked checkout
  and worktree admin directory. Match the common Git directory, exact
  non-main registration and expected branch. No implicit adoption, repair
  or recreation. A move or filesystem identity change can require manual
  recovery even when the contents look familiar.
- The launcher binds the displayed plan, program and task together. **Current**
  leaves the checkout as it is. **Switch branch** and **New branch** recheck
  the current and selected tips, other worktrees and the intended branch name.
  Only branching from the current local branch can carry local edits. Otherwise
  require a clean checkout and protect ignored files. All sessions in that
  checkout see the switch. Verify the resulting branch and tip before launch.
- **Fetch origin** updates only `refs/remotes/origin/*`. **Get latest** and
  launches using **Latest from origin** fetch the specific same-named ref
  so a missing branch cannot fall back to a cached tip. Pin the origin by
  URL digest. Existing branches must fast-forward (`merge --ff-only`, no
  autostash); check ancestry before switching. An origin-only switch creates
  a tracking branch. New branches use `switch --no-track -c` at the resolved
  commit without switching to or moving the base.
- **Use worktree** reuses a saved association for this task and repo or
  previews a sibling directory named `<repo>-<key>-<task>`. Edit the name
  or choose a local or freshly fetched origin base before Start. Fold names into bounded
  lowercase ASCII components separated by hyphens. Prefix branches with
  `aw/` and show numbered alternatives for retained names. Refuse occupied
  directories and overlapping checkouts. Older associations under the app's
  `Worktrees/` directory stay in place and match only their original repo.
- Revalidate the preview, reserve the sibling directory exclusively in a
  user-owned parent and use `worktree add --no-track -b` with a verified
  full commit ID. Verify the result before writing the association. Git and
  JSON cannot commit together. On partial failure leave the evidence for
  manual inspection. Forgetting an association touches only the catalog.

### Execution and removal

`GitClient` runs `/usr/bin/git` via `Process` off the main actor, with
separate arguments, null stdin, bounded time and output, and a restricted
environment. No inherited Git overrides, global/system configuration,
interactive prompts, lazy network fetch, optional locks or replacement
objects. Disable hooks in the filesystem, filesystem monitors and automatic
maintenance; refuse configured command hooks and external filters. Only
explicit fetches enable HTTPS, SSH and file transports. Use the macOS
Keychain helper or batch SSH with the agent socket, not repository
credential helpers. Don't expose Git diagnostics or remote URLs in the UI.
This deliberately doesn't emulate every user configuration. Choose trusted repos.
User-launched shells and CLIs retain their own normal configuration.

Use NUL-framed `worktree list --porcelain -z` and status records. Don't
assume success with warnings means complete information. Background status
reads don't queue an attach behind Git; only publish results for the same
request and workspace. `SessionManager` serializes mutations with tmux
starts. New panes exclude inherited Git directory and index overrides.
Start and Restart revalidate the saved target before launching or ending an
old process. Restart upgrades legacy tasks only for a verified main checkout
or the original registered worktree. Otherwise the original pane keeps running.
Resume, Detach, Stop, quit, remapping and Jira changes never clean a tree.

Removal is separately confirmed against an exact snapshot. Check again:

- Match ownership, registration, branch, tips and lock/operation state.
  Require the original starting commit and current worktree tip to be
  ancestors of the current named base ref, not an inferred upstream or
  arbitrary HEAD. Track the ref namespace separately: older records use
  `refs/heads`, while origin bases use `refs/remotes/origin`. Status and
  removal never fetch. Only exit 0 from `merge-base --is-ancestor` proves reachability.
- Query all candidate app servers in the current tmux root, including
  detached panes. Check association, original directory and current path,
  including subdirectories and aliases. Fail closed on ambiguous responses
  or a missing tool. Discovery for Resume remains best effort.
- Refuse staged, unstaged, untracked and ignored changes. Check index flags
  and gitlinks, then compare the on-disk entries with the index, its parent
  directories and the `.git` link. Even a clean Git status can miss a nested
  repository inside a tracked folder. This extra walk costs time on removal
  and also refuses unexpected empty directories.
- Use only `worktree remove -- <absolute path>` without force. Verify the
  path and registration are gone and the topic branch still has its tip
  before retiring the record. Never delete a branch, prune or recursively
  clean files. App locks can't exclude outside editors, shells using another
  socket root or concurrent Git commands. Close those first; the checks
  and Git's non-forced removal are not an atomic external transaction.

## Session boundary

M2 keeps M1's independent servers. Each launch gets a random `aw-<UUID>`
socket label and one `workspace` session. The bundled tmux configuration
controls bindings, sizing, colors and scrollback without changing the user's
default server or config. The pane has a real controlling terminal and job
control. Neither the renderer nor the app's tmux client owns its lifetime.

`SessionManager` serializes short tmux commands off the main actor.
`TerminalLaunch` is only for **new processes**. It runs `new-session -d`
at the fitted grid and sets session-local user options in the same command
sequence. `@agent-workspace-v1` must match the canonical socket label.
`@aw-task`, `@aw-program` and `@aw-directory` record the task ID, program
and original absolute directory. Managed launches add an optional
`@aw-worktree-v1` UUID; unmodified M2/M3 sessions still attach without it
or any lookup in Git or the catalog. Validate `@aw-task` as a repository,
a scoped task or an older unscoped ID. See [repository and issue
identity](#repository-and-issue-identity). The hash is an opaque join key.
The path can include the suggested task slug. Base64 encoding keeps tabs,
newlines and tmux syntax out of the metadata framing. It provides no secrecy.
There is no second session index, serialized launch environment or terminal
transcript. Session IDs last until exit or reboot. The options express an
ownership convention that other programs running as the same user can change.

An optional display name lives in `@aw-name-v1` on that session only.
Renaming revalidates the live pane and uses the same ownership check as a
workflow mark. Only bounded, Base64-encoded text enters the tmux command.
Missing or invalid names fall back to the program. Names aren't part of
session identity, attach commands or provider conversations, and a fresh
launch or restart has no custom name.

On launch, activation, manual refresh and client exit, enumerate canonical
labels in the current user's private `tmux-UID` directory. Check socket type
and owner, then query tmux with `-N` (no server creation). Only an exact
live `workspace` with a matching marker and valid metadata is listed.
Ignore unmarked M1 sessions, malformed records and stale sockets; never
delete socket files. The cost is one bounded query per candidate. Client
counts are snapshots of tmux connections, not evidence of agent progress.
See the [manual M1 attach instructions](../README.md#use-the-same-pane-in-another-terminal).

Task rows select the launch context. Session rows attach without creating
anything. Revalidate the selected record and use tmux's format-only
`if-shell -F` to check ownership in the server before `attach-session -E`
or `kill-session`. Use `=workspace:` for pane targets and `=workspace` for
session targets. No prefix matching, server-wide kill, `new-session -A`
or eviction of other clients. Resume requires tmux but not the original
folder, shell or CLI. Switching, Detach, renderer failure and quit close
only the outer PTY/client. Stop and Restart require confirmation tied to
the selected session. Restart validates the original launch inputs before
Stop and creates a new UUID. This is not transactional: a subsequent spawn
failure is surfaced, never retried or treated as conversation recovery.

`TerminalController` holds up to four `TerminalPane` instances. Each has
its own connection ID, display, size, phase and PTY client. `TerminalGrid`
positions one flat collection keyed by connection ID. Moving or resizing
a pane keeps its renderer and client. A sidebar selection focuses an open
session, while selecting it from another pane's menu swaps their positions.
Single and Review hide the other displays and suspend their resize observers
until the grid returns. Removing a pane disconnects only its client.

Mouse-down selects the pane and moves the native keyboard responder before
WebKit handles the event. Only the active pane can request keyboard focus
when loading. Session actions and checkout context follow that selection.
Input, automatic terminal replies, output, geometry, failure and exit
callbacks use the originating connection ID independently of focus. Replacing
or reattaching a session creates a fresh ID and xterm instance so queued
work cannot reach a replacement. Discovery reconciles all panes, including
hidden ones, without restarting a missing process.

`PTYClient` waits for both the child's exit and output drain. tmux's default
pane cleanup also applies to nonzero exits; retaining failed panes can leave a
dead interactive shell attached indefinitely. When the client exits, tmux may
clear its alternate screen and leave a socket file. To diagnose a CLI that
exits immediately, run it from Shell so the parent shell stays open.

## Optional agent activity

`WorkspaceSession.id` identifies one launch, **not** a conversation,
attachment, task or workflow attempt. A session-local `@aw-activity-v1`
option records only the observation mode. Missing means off; an unknown
mode does not prevent attach. Shell has no provider status. See the
[evidence, alternatives and probes](../.agent/m6-design.md).

```
opted-in interactive CLI -> command hook stdin -> short-lived native helper
                                                  |
                                       private reduced signal per UUID
                                                  |
    live tmux identity + observed activity -> native labels, even detached
```

### Launch and trust

- At explicit opt-in `TerminalLaunch` probes the resolved tool's version
  and help off the main actor with null input, bounded output and timeouts.
  Require the investigated version family and advertised options. This
  cannot confirm policy, trust or delivery. Failed preflight falls back to
  plain Start with an explanation. An observed Restart fails **before**
  stopping the old pane if setup is unavailable.
- Codex uses `--no-daemon` and one invocation-scoped `-c` TOML value.
  Background commands use a restricted, quoted app path. The command stays
  stable across launches; a separate environment value supplies the app
  UUID. Codex controls hook review. The legacy `-c` option is deprecated.
- Copilot uses `--plugin-dir` pointing to a newly reserved private directory
  with a minimal manifest and direct `exec` hooks. The configured arguments
  identify the event; each hook's environment supplies its UUID. Some
  commands run synchronously with a one-second provider timeout. No
  `preToolUse`, permission decision, extra context or continuation output.
- Launch data is passed via quoted variables in fixed commands. Remove
  inherited app routing variables before a new launch. Never install a
  plugin globally, edit provider settings, bypass trust, broaden sandbox
  access or instrument an existing process. A moved executable, unusual
  login environment or disabled hooks can leave observation unavailable.

### Evidence and recovery

`WorkspaceMain` handles `--agent-workspace-hook` before constructing the
SwiftUI app or restoring Jira. The helper rejects TTY input and invalid
routes, bounds stdin to 64 KiB and 250 ms, and returns silently without
waiting for a GUI. `AgentEvent` validates discriminators and identities,
excludes subagents and compaction, hashes provider IDs and discards raw
content. Hook payloads can include sensitive conversation fragments; process
them only in memory. Never open a supplied path or read provider logs,
terminal bytes or credentials to determine activity.

`AgentActivity` pins a provider session on a session start, a root prompt
submission or a Codex root sampling request. This allows observation after
a missed startup hook. Tool results, notifications and stops cannot establish
identity. A different provider session closes the route.

- Codex tracks root turns, requests and attempts, rejecting retired turns
  and stale retries. A new root prompt or request can start another turn
  even when the previous stop was missed. `PreToolUse` and `PostToolUse`
  track up to 128 hashed tool IDs per turn. A delayed model completion,
  access check or unrelated tool result cannot clear a `request_user_input`
  question.
  A completed model request isn't a turn end. An access check precedes the
  actual permission decision.
- Copilot has no hook turn ID. Compare source milliseconds only within the
  pinned session. Submission may be queued. Prompt transformation and tool
  results report progress only with an open submission. An `ask_user`
  result can supersede an input notification; unrelated tool results cannot.
  Tied progress defers to a boundary or notification. Overlapping submissions
  cannot establish which prompt stopped.

The helper drops over-budget supplemental progress samples without losing
turn pairing. Requests may already be answered, and a reported stop is a
boundary, not quiescence. Neither provider proves success.

`AgentActivityStore` keeps one bounded snapshot in
`Activity-v1/<session-uuid>/` in app support, not an event log. Reuse the
owned, no-link file primitives, verify identity and canonical encoding,
serialize updates with a short bounded lock and atomically replace the
record. A detectable write gap disables readings. A hook can't create a
route. Stop, Restart and confirmed external exits retire matching files
only; uncertain ownership, interrupted writes or exits while the app is
away can leave unused directories. Discovery never adopts them. These
signals are advisory, not authenticated against other same-user processes.

While observed sessions exist, `TerminalController` polls about every two
seconds. `SessionManager` revalidates each live tmux identity before reading
its snapshot. Check request and session identity again when returning to
the UI. Require a new report after an observation gap or relaunch. Keep
earlier reports in Activity Details and reject future-dated signals.

`AgentReading.indicator` drives the badge, card outline, section count,
split-pane icon and terminal activity bar. During continuous observation,
silence leaves the status unchanged. Model and tool progress, including a
completed Codex request, keep **Working** visible. Questions, permissions,
errors and interruptions show **Needs attention**. Only a paired turn stop
shows **Done**. Startup, submission alone and uncertain evidence leave the
indicator neutral. Codex uses local receipt time. A missed hook can leave
the status out of date until another report arrives. No change of selection,
focus, terminal input or clipboard follows a report.

## External terminals

Copy Attach Command uses only a generated label and fixed, quoted tmux
syntax. It assumes the same tmux socket root. Open in Ghostty resolves
`com.mitchellh.ghostty` via `NSWorkspace` and requests a new application
instance with `-e`, the resolved tmux executable and separate arguments.
Use the absolute socket path so Ghostty need not inherit `TMUX_TMPDIR`.
This is the Launch Services equivalent of macOS `open -na Ghostty.app
--args ...`, as recommended by `ghostty --help`. `-e` passes arguments
directly without shell expansion. Neither approach uses Apple Events,
accessibility scripting, `attach -d` or provider-specific commands.

## Process and environment

- Use `Foundation.Process` with a real Darwin `openpty` pair for the tmux
  client. This avoids running Swift or Objective-C in a post-fork child. Connect
  all three standard streams to the slave and use nonblocking I/O on the
  master. Keep the parent's slave open until detach or until the client
  exits and the master drains. Darwin can drop queued output when the last
  slave closes while WebKit is still rendering a prior frame. Foundation
  manages the direct child and tmux owns the independent pane process.
- Set the starting size before spawning. Fit to WebKit layout with the xterm fit
  add-on; propagate positive cell dimensions with `TIOCSWINSZ` and explicitly
  notify the client with `SIGWINCH`. The outer PTY need not be the client's
  controlling terminal. Use `xterm-256color` outside, `tmux-256color` inside,
  UTF-8 and tmux history/mouse support.
- `TerminalLaunch` searches absolute entries on the inherited PATH, then
  `~/.local/bin`, `/opt/homebrew/bin` and `/usr/local/bin` for Finder launches.
  Discovery and preflight never run shell profiles, which can make network
  requests attributed to the app. Only **Shell** starts an interactive login
  shell (`SHELL`, then the account shell, then zsh). Agents use a fixed,
  noninteractive `/bin/sh -c` command to enter `"$AGENT_WORKSPACE_DIRECTORY"`
  and `exec "$AGENT_WORKSPACE_CLI"` without changing CLI permissions.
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
integration is off. `TerminalDisplay` sends the selected theme to the page
on load and updates xterm's palette in place, including during Review.
For System it resolves AppKit's effective appearance explicitly; WebKit
media queries alone did not follow a window's dark appearance override
during testing.

Each pane resolves activity from its own session. Only a visible, attached
pane reporting **Working** has a bar in the terminal's bottom inset.
The sidebar can still show work on a detached session. Both decorations
use the workspace palette and stay static when the window is inactive or
Reduce Motion is on. Neither changes the terminal grid or starts a timer
to infer progress from output.

A single `WorkspaceEffects` overlay covers the sidebar, split views and
terminal surfaces without taking clicks or focus. Christmas animates a
bounded set of Core Animation layers so each frame can reuse the rendered
workspace. Reduce Motion removes the snow and leaves neon accents static.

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
Renderer failure is separate from session exit. Neither provides a provider
turn outcome. Hook delivery in signed-in interactive sessions remains a
[manual check](../README.md#verification).

- Apple: [openpty](https://developer.apple.com/library/archive/documentation/System/Conceptual/ManPages_iPhoneOS/man3/openpty.3.html), [NSViewRepresentable](https://developer.apple.com/documentation/swiftui/nsviewrepresentable), [WKWebView](https://developer.apple.com/documentation/webkit/wkwebview), [message handlers](https://developer.apple.com/documentation/webkit/wkscriptmessagehandler)
- External launch: [NSWorkspace.OpenConfiguration](https://developer.apple.com/documentation/appkit/nsworkspace/openconfiguration), [Ghostty initial command](https://ghostty.org/docs/config/reference#initial-command)
- xterm.js: [API](https://xtermjs.org/docs/api/terminal/classes/terminal/), [security](https://xtermjs.org/docs/guides/security/), [flow control](https://xtermjs.org/docs/guides/flowcontrol/)
- tmux: [manual](https://man.openbsd.org/tmux), [TERM guidance](https://github.com/tmux/tmux/wiki/FAQ)
