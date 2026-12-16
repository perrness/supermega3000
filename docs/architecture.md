# Architecture of Agent Workspace

## Decision

Use a SwiftPM macOS executable, SwiftUI `NavigationSplitView`, AppKit repository
selection and one visible `WKWebView` hosted by `NSViewRepresentable`. Swift owns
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

## Manual workflows

`WorkspaceTask.id` joins a repository and task to their runs. Switching
branches or sessions within that pair preserves the history. `WorkspaceDelegate` owns a separate
`WorkflowController`. The sidebar discovers saved task IDs without loading
prompts. Opening the native inspector loads the local library and selected
task. Hiding it doesn't replace the WebKit view. A run never starts, attaches
to, writes to or stops a session. Use the existing launch and session controls.
See [usage](../README.md#use-a-workflow-optional) and the
[design, alternatives and verification](../.agent/m5-design.md).

### Library and handoff

- `Workflows/` under `~/Library/Application Support/Agent Workspace/` is the
  only library. Seed bundled examples when creating it; explicit reinstall
  fills gaps only. Scan at most 128 entries. Parse `.yaml`/`.yml` definitions
  independently, report errors by file and exclude every conflicting ID.
  Starting a run rechecks the selected definition and pins its parsed stages
  and template text. Reload detects changes but never rewrites a run.
- SwiftPM pins [Yams 6.3.0](https://github.com/jpsim/Yams/tree/6.3.0) (MIT).
  Review both Swift and bundled C parser changes on upgrade. Bound input and
  nesting and reject tag, anchor and alias syntax **before** composition.
  Validate a single document with explicit keys, lists and approval literals.
  Names are 1-48 lowercase ASCII letters, digits or hyphens, starting with a
  letter. Templates are flat `.md` names. Each of 1-12 ordered stages has
  up to four distinct inputs and one to four required outputs. A unique
  earlier producer is required for every input.
- `WorkflowPrompt` composes literal instructions, goal, criteria and the
  declared inputs. Quote accepted results and rejected drafts line by
  line under plain Markdown headings. On opening an editable draft, update
  older generated headings. Preserve reviewed prompts and their approvals.
  A developer can replace an intact excerpt with a short reference to the
  same chat and restore it later. This keeps the file and its digest in the
  run. The switch leaves edited excerpts and approval-gated results alone.
  `WorkflowTextView` uses a plain AppKit text view with per-editor undo,
  no rich paste, link detection or automatic substitutions. Markdown is
  source, not HTML, executable templates or links to load. Import explicitly
  copies or appends text, never adopts a file path.
- **Copy Prompt** appends the previewed output instructions and hands the
  prompt to the pasteboard. Generate paths from the current attempt at copy
  time so retries and revisions never inherit an old destination. **Add Link
  to Issue** selects a temporary URL built from the current GitHub or Jira
  issue identity. The controller rechecks the visible link and task after
  validating the saved results. The URL is appended only to the clipboard
  copy. The workflow never reads issue body links or embeds provider text.
  Review before manual paste and submission. Workflows don't
  generate CLI flags, override repository instructions, parse transcripts
  or consume provider state. Model, effort and session policies are advice.

### Working files and chat context

Each editable attempt has a working directory under
`Workflow Runs/<task-id>/<run-uuid>/<stage>-<attempt-uuid>/`. It follows the
run across terminals and app launches. Agent prompts specify absolute paths
for the declared outputs, such as `investigation.md`. CLI permissions still
apply. The app reads just these names on entry, during **Check Results** and
about every two seconds while the stage is open. It uses the same file type,
ownership, size and UTF-8 checks as manual import. Discard results from stale
requests, visits and edit generations.

A working file fills an absent draft. During that visit, subsequent writes
update it until a developer edit, including clearing the editor. An existing
draft wins on reload. **Use File…** explicitly replaces an edited draft.
Submitting preserves the editor contents as a separate immutable result
and creates any absent working file. The working copy has no authority over
submitted files, decisions, checks or Review.

**Chat only** is available on intermediate stages with no approval requirement
and no result text. The `chatDraft` state persists the selection and stops
file instructions and loading for that stage. Continuing stores the prompt
and a `chatOnly` decision without result text, file, approval or digest.
Each dependent input points to
the producer attempt with a nil digest. Validate this against the ordered
predecessors and distinguish it from a missing file in Workflow and Review.
The new prompt references the conversation. No CLI conversation is captured,
identified or transferred. Reopening this step starts with empty results and
retires downstream decisions just like a file-backed step.

### Decisions and recovery

Each run has a UUID, an ordered accepted prefix, a current attempt and
retained history. The final accepted attempt stays current on completion.
Every attempt has its own UUID and references its inputs by producing
attempt and, for saved files, SHA-256 digest.

| Action | Result |
| --- | --- |
| Submit for Review | Require a nonblank prompt and every named result. Seal the results as immutable Markdown. |
| Continue in Same Chat | Record a chat-only decision and prepare the next prompt. |
| Request Changes | Preserve the rejected version and feedback. Open a new attempt with that revision context. |
| Approve | Bind the decision to a fingerprint of the reviewed attempt, including stage, prompt, input versions and output digests. Do not advance. |
| Advance / Finish | Require intact results, no pending feedback and any required approval. Accept just that version. Prepare the next draft or complete the run. |
| Retry / Revise / Reopen | Start unapproved with empty results or an editable copy. Reopening a prior stage moves it and everything downstream to history. No historical approval authorizes new work. |

`WorkflowStore` is independent of the Git catalog. `Workflow Runs/<task-id>/`
holds `runs-v1.json` (selected run, other runs, snapshots, prompts, drafts,
feedback, decisions, artifact references and checksum) and
`<attempt-uuid>-<output>-<digest>.md` files. These are local, not encrypted.
Manually entered or imported content is persisted. No automatic issue cache,
credentials, session target, terminal transcript or live import path.

- Use owned directories and descriptor-relative file operations. Reject
  traversal, symlinks, hard-linked or nonregular files, invalid UTF-8 and
  unsafe controls. Limit YAML, templates and feedback to 32 KiB each, results
  to 64 KiB each, saved prompts to 640 KiB and the task document to 16 MiB.
  Limit each run to 256 attempts and 256 submitted results. Report limits
  rather than evicting history.
- Verify the record, task identity, ordered references and approvals on
  load. Recheck active files before copying or deciding. Missing or replaced
  bytes block use, even after approval. If availability changes during a
  decision, refresh the affected state instead of silently changing the
  action. Restore exact bytes or deliberately start a new attempt.
- Under a nonblocking directory lock compare the on-disk revision with the
  opened one. Synchronize temporary files, publish new results exclusively,
  then atomically replace the record. An interruption can leave unreferenced
  files; never adopt arbitrary results or overwrite a collision. A retry may
  reuse byte-identical content. Checksums detect damage, not a malicious
  same-user rewrite. The lock coordinates app instances, not outside editors.
- File work runs off the main actor. Scope callbacks to a visit and edits
  to a generation so stale reads, imports or saves can't replace newer work.
  Debounce draft saves, flush before loading another task or changing state,
  and defer quit for pending writes. Keep failed edits in memory; discarding
  them or quitting without saving requires an explicit decision.

### Independent result checks

**Check Results** flushes pending edits, compares the exact saved task
revision, validates the run's producer references and approval fingerprints
and re-reads the accepted prefix and current attempt. Hash the bytes before
decoding Markdown. Distinguish missing, differing and unsafe/unreadable files
from matching files, empty outputs and unsubmitted drafts. Output names are
unique across a definition. Existing file-backed inputs retain their original
encoding and approval fingerprints. A chat-only input binds an approval to
the preceding attempt ID without claiming to verify chat content.

`WorkflowCheck` is a time-stamped, in-memory report for one task, revision,
run, stage and attempt. An edit, decision, reload or departure clears it.
While the inspector holds a report, recheck about every two seconds. Discard
late reads by report ID and invalidate on a revision, availability or digest
status change. This is not a filesystem transaction. Copy and decisions
still recheck at use, with or without a report. A matching hash says nothing
about the author, tests, implementation or satisfaction of criteria. There
is **no edge** from an agent event or terminal exit to a check or decision.

## Review and local handoff

`WorkspaceView` replaces the session sidebar with changed files and covers
the terminal and optional Workflow inspector with `ReviewView`. The hidden
WebKit display loses focus but stays attached with the same connection ID.
`ReviewController` is owned by the delegate, not a pane. It has no terminal
client, provider connection or workflow mutation path. See
[usage](../README.md#review-changes-and-prepare-a-pr-optional) and
[M7 research, safety analysis and verification](../.agent/m7-design.md).

### Read-only comparison

- `ReviewContext` follows the selected session ID and its original checkout.
  A worktree ID must match the saved tree, task and directory. A session
  launched in the main checkout ignores any other saved worktree for the
  same task. Without a session, use the task's selected launch checkout.
  Never use a terminal's current directory, a mapping or a draft as a path.
- Additional comparisons are explicit. Keep the chosen checkout identities
  in memory by `ReviewContext` across visits, not in the task's draft.
  Accept trusted main checkout directories and registered app worktrees;
  don't scan neighboring folders, change the active repo or infer authorship.
  Recheck each independently on open, refresh and while active. A failed
  comparison doesn't replace or invalidate another. Only the first
  comparison participates in assessment, reports and PR text.
- `ReviewGit` checks directory identities, repository and admin paths,
  registration and actual branch or detached HEAD. For managed work, also
  check the saved task association and worktree pointers. On every open,
  resolve local `main` and HEAD to full commit IDs; recheck them and
  the index across the read. Require exactly one `merge-base --all` result.
  The creation tip is historical. No fetch or claim about a hosting site.
- Reuse the [Git process boundary](#execution-and-removal). Before discovery,
  check storage and list config keys without following includes. Refuse
  includes, redirected storage, alternates, external filters and configured
  command hooks. Disable text conversion, external diff, index refresh,
  lazy fetch and global attributes/excludes. Use literal arguments and
  bounded output, never shell interpolation or a patch header as a path.
  Git itself and the local object database must be trusted; this isn't
  isolation from a malicious local writer.
- `diff-tree` compares merge base to HEAD. `diff-index --cached` compares
  HEAD to index. Match NUL-framed `--raw` and `--numstat` records by exact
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
- For the selected file only, read Git blobs by full ID and verify on-disk
  versions against the observation. `ReviewPatch` compares byte lines of
  UTF-8 source off the main actor. Split large edits around matching lines
  before computing bounded collection differences. Limits: 4 MiB per side,
  64,000 lines combined and 16 KiB per line. Binary, unsafe text, links,
  gitlinks and limits have explicit omissions.
- Reuse visible table rows for the three-line-context hunks or full file.
  Copy reads the selected rows' source text and old/new positions, not the
  formatted gutters. Keep disjoint selections separate and use the original
  path for removed lines of a rename. Filter and step across repositories,
  retaining selection by checkout, group and exact path bytes on refresh.
  Include the checkout and branch in multi-repository excerpts, using
  full paths to distinguish duplicate names. No automatic paste, persistent diff
  cache or active Markdown. A display hunk isn't an applicable patch.

### Evidence and decisions

`ReviewReport` imports **one** explicitly selected, owned, non-linked UTF-8
XML file up to 1 MiB. `XMLParser` never resolves external entities; reject
DTDs, entity declarations, processing instructions, unsupported outcomes
and malformed suffixes. Accept a `testsuite` or flat `testsuites` with named
`testcase` elements. Count observed cases with at most one failure, error
or skip each and compare available aggregate counters. Missing suite test
counts, conflicting totals or unfamiliar suite fields give partial evidence.
Logs, traces and properties are not results. Bound parsing to 20,000
elements, 32 attributes per element, depth five, 128 suite/report labels
and 5,000 cases. Display at most 100 exception and 100 other case labels,
truncating individual values after 320 Unicode scalars. The source digest,
import time, reported times and Git observation are distinct; none
authenticates the test environment, coverage or tested checkout.

`ReviewIssue` uses the current in-memory Jira details, never a cached issue.
Keep inline description and mapped field independent (32 KiB each, at most
64 mapped lines). Each retrieval has a new identity. `WorkflowStore`
can list saved versions without hydrating artifacts. Reading a selected run
checks its saved revision, accepted prefix, current attempt, producer IDs,
approval fingerprints and files **on a copy**. Selection in M5 doesn't
change. Drafts and submitted results are labelled separately; a retry or
reopen makes a new attempt. Old attempts remain in Workflow History.

`ReviewScope` binds an explicit decision to a visit/evidence generation,
Git snapshot, visible Jira version, selected run/attempt and task record
revision, plus the optional XML digest and import ID. The snapshot hashes
the task and physical identities, branch, named base and tip, HEAD, merge
base, framed comparison and index data, paths, modes and SHA-256 disk
content. Evidence reads run off the main actor. Ignore superseded requests
and stale callbacks. Recheck about five seconds after the previous check
while active, on activation and before assessment, PR preview and PR copy. This
is an observation, not a transaction across independent writers.

Only an explicit **Assess** with a note can record a non-default decision.
Changing that criterion or note resets it. Changing manual verification
notes, evidence selections, observed sources or visits retires prior
decisions. Retain notes but count unmatched decisions as **Unverified**.
An incomplete Git scan, failed import or stale selected source blocks new
decisions and PR copy until resolved or, for optional sources, deselected.
A successfully parsed report can still be partial or show failures. These
are visible gaps, not automatic acceptance or rejection.

### Local edits and copy

Store deliberate edits, comparison metadata and assessment references in
`Reviews-v1/<task-id>.json` under private app support, never in a checkout.
Match drafts by physical checkout identity, branch/detached state and base
name, not a mutable tip. No automatic issue text, XML path, logs, artifacts
or diffs in a draft. Limit each task to 4 MiB and 64 comparisons, each
comparison to 256 assessments, titles to one line/512 UTF-8 bytes, bodies
to 64 KiB and manual notes to 32 KiB. Reuse owned directories, locking,
checksums and atomic replacement with a saved-revision check. Debounce
writes, flush on departure and defer quit for both stores. Preserve
unsaved edits on conflict. Recovery reads text without opening a repository.

The Markdown template makes no passing claim. Preview is a frozen copy of
the editor strings, not rendered output. A change invalidates it. Before
writing one string to the pasteboard, verify the preview ID, current scope,
visit and on-disk draft revision again. No publication, PR API, Git write
or terminal input is involved.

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
Sessions, workflows, review drafts and worktree associations use the full ID.
Renaming an issue leaves that ID intact. A second clone of the same repo
gets separate history. Choosing another repo preserves the Jira selection
and clears any GitHub selection.

The sidebar lists each live pane once by session ID under **Running sessions**,
above the issue and task lists. Sessions remain reachable across repositories,
filters, missing issues and legacy IDs.
Resuming resolves the saved checkout identity from the catalog when possible.
Attachment is independent of Git, provider access and checkout availability.
**Other worktrees** and **Saved tasks** show unlisted work in this repo.
**No Repository** also exposes legacy runs and reviews without assigning
them to a checkout based on a guess.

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
  Keep ADF text literal and retain separate plain strings for Review.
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

`TerminalController` scopes each attachment to a new connection ID, even
when returning to the same session. SwiftUI keys the WebKit view by that ID.
Reloading local assets costs a page load, but queued writes and clipboard
calls stay on the old xterm instance. Check the ID at async boundaries and
on input, geometry, display failure, render and exit callbacks. Refit and
focus the new view before attaching. Only the current client can update the
visible connection.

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
        live tmux identity + fresh signal -> native labels, even detached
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

`AgentActivity` pins a provider session on a supported start. Codex tracks
root turn, request and attempt, rejecting retired turns and stale retries.
A completed model request ends the working indication, not the turn.
Permission checks precede decisions. Copilot has no hook turn ID: use source
milliseconds only within the pinned session, never for joining identities.
Submission may be queued. Notifications report a request, not whether it's
still pending. Conflicting or overlapping evidence is unknown. A stop
reports a boundary, not quiescence. Neither provider proves success.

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
the UI. Require fresh evidence after an interruption or relaunch. A report
older than 90 seconds or implausibly dated is unknown, not idle. Use local
receipt time for Codex; delayed or lost hooks cannot be reconstructed.
No change of selection, focus, terminal input or clipboard follows a report.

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
  command changes back to `"$AGENT_WORKSPACE_DIRECTORY"` after shell
  startup, then runs `exec "$AGENT_WORKSPACE_CLI"` with its resolved path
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
Renderer failure is separate from session exit. Neither provides a provider
turn outcome. Hook delivery in signed-in interactive sessions remains a
[manual check](../README.md#verification).

- Apple: [openpty](https://developer.apple.com/library/archive/documentation/System/Conceptual/ManPages_iPhoneOS/man3/openpty.3.html), [NSViewRepresentable](https://developer.apple.com/documentation/swiftui/nsviewrepresentable), [WKWebView](https://developer.apple.com/documentation/webkit/wkwebview), [message handlers](https://developer.apple.com/documentation/webkit/wkscriptmessagehandler)
- External launch: [NSWorkspace.OpenConfiguration](https://developer.apple.com/documentation/appkit/nsworkspace/openconfiguration), [Ghostty initial command](https://ghostty.org/docs/config/reference#initial-command)
- xterm.js: [API](https://xtermjs.org/docs/api/terminal/classes/terminal/), [security](https://xtermjs.org/docs/guides/security/), [flow control](https://xtermjs.org/docs/guides/flowcontrol/)
- tmux: [manual](https://man.openbsd.org/tmux), [TERM guidance](https://github.com/tmux/tmux/wiki/FAQ)
