# Architecture of supermega3000

## Decision

The SwiftPM macOS app uses a SwiftUI `NavigationSplitView` and up to four
AppKit Ghostty views hosted by `NSViewRepresentable`. Each display uses
an in-memory Ghostty session connected to a local tmux client through
`PTYClient`. Swift owns the task, checkout, layout and attachment. Ghostty
handles terminal emulation, rendering and input.

```
SwiftUI workspace → TerminalController → 1–4 TerminalPane attachments
                                              |
    embedded Ghostty ↔ in-memory transport ↔ Darwin PTY ↔ tmux client
                                                           |
                                        isolated workspace session
                                            ├─ window 1 → shell → codex
                                            ├─ window 2 → shell → tests
                                            └─ window 3 → shell → copilot
```

## macOS releases and updates

The manual release job runs only on `main`. It checks out the dispatch SHA
with full history, validates the latest stable release tag and its ancestry,
tests the pinned SwiftPM graph, and builds optimized arm64 and x86_64
executables. The package script combines the slices with `lipo`, copies the
runtime resources and licenses, sets the release plist marker and version,
then ad hoc signs the helper and app bundle. The publish job in the
`release` environment receives the tested ZIP and notes from the read-only
build job. It rechecks the release plan and main SHA, signs the ZIP with a
dedicated Ed25519 key and publishes both assets together. See
[Publish a release](../README.md#publish-a-release). Once a dispatch confirms
that signing works using the environment secret, remove the duplicate
repository-level signing secret.

`WorkspaceDelegate` owns the update controller and keeps checks quiet until
a release is available or the user asks for a result. An ephemeral URL session
checks the fixed GitHub API endpoint without cookies, credentials or a cache.
The client accepts stable releases with strictly numeric versions and the
exact ZIP and signature names. When the user requests installation, the
controller refreshes the latest stable release relative to the installed
version, updates the sheet and downloads the full ZIP and signature for the
refreshed tag. An absent offer clears the cached update. A refresh error
allows a retry. The client reports bytes accepted across both assets and
allows HTTPS redirects only to GitHub release asset hosts. Each metadata request is limited
to 512 KiB and 20 seconds. Each asset is limited to its validated size and 180
seconds. After downloading, the client verifies
the signature over the ZIP bytes using the pinned public key, then verifies
the extracted bundle identity, release version and macOS code signature.

Only normal termination approval hands the download and destination identity
to the embedded helper. Keeping the editor open clears that request. The
helper derives the app path from its executable, waits for the original
process to exit, then acquires the destination lock. A nonactivating progress
window shows verification, staging, installation and startup. The helper
repeats the signature and bundle checks off the main actor while staging on
the destination volume. It exchanges the app bundles atomically and
reopens the destination through Launch Services. The helper retains the old
app until the new process acknowledges startup. A failed restart rolls back
after the helper confirms the replacement process exited and verifies both
bundle identities. If the replacement is still running without an
acknowledgement, the helper keeps it open, retains the old app and shows
where to recover it. Local debug builds omit the release marker.

## Library

`LibraryInspector` takes an optional checkout identity from `ReviewContext`
and keeps document selection and search state per task or session.
Changing checkout hides its previous entries and selection immediately.
Changing to a newly launched session transfers its task’s Library state.
See [Library usage](../README.md#browse-the-library).

`LibraryCatalog` scans metadata off the main actor in explicit personal
and checkout locations. Descriptor-based directory enumeration bounds depth
and entry counts and reports partial scans. Checkout scans and reads verify
the saved repository and checkout identities against open directory descriptors,
then traverse from the checkout descriptor without following links. For managed
worktrees, these checks also verify the Git administrative directory and its
pointers. A configured personal location inside the active checkout follows
checkout rules. Personal skill directories and Copilot agent files can be
linked at their installation entries. Resolved targets go through the same
file checks. The scan reads no configuration files and runs no commands.
The Library scans on opening,
activation and refresh, and every five seconds while visible in the active
scene. Stale or cancelled scan results are discarded.

The reader checks each file again on opening, reload and metadata changes.
`WorkflowDirectory` restricts reads to regular, owned UTF-8 files up to 64 KiB
with one hard link and supported characters. The reader renders Markdown as
read-only `IssueBody`, with front matter shown as text. TOML stays selectable
source text. Changes to selection or the checkout retire previous reads.

**Recent** is shared across repositories and sessions. `WorkflowController`
keeps the last ten distinct manually opened paths in local preferences.
Opening a recent path reuses the picker checks and failed opens remove stale
entries. Redisplaying a file that was already open does not reorder the list
or undo a clear.

### Earlier runs

The sidebar indexes saved workflow task IDs without loading prompts.
The Library can display earlier Markdown artifacts. The app still reads
legacy run records and tmux metadata. See the [original run format](../.agent/m5-design.md).

**Delete Saved Task** verifies the workflow record and captures the task
folder identity and record revision for confirmation. The store rechecks
both under the workflow lock before moving that folder to the macOS Trash.
The controller retires stale index reads after the move. Neither issue
provider, the worktree catalog nor tmux participates in deletion.

## Review and local handoff

`WorkspaceView` swaps the task sidebar for `ReviewFileSidebar`.
`ReviewSplitView` puts a continuous diff beside the existing terminal.
The same Ghostty view, connection ID and PTY survive opening, resizing and
closing Review. The Library stays mounted to preserve its selection and
pauses scanning during Review. Without a session, the diff fills the detail
column.
See [Review usage](../README.md#review-local-changes).

### Structural review

The optional Structural Changes panel shares the bundled Tree-sitter grammars,
verified source loader, source ranges, and cancellable off-main parser pass used
by Affected Methods. Difftastic would supply a general-purpose structural
differencer, but would add an executable, its own grammar versions and output
mapping, and executable discovery and packaging. The shared parser keeps the
feature local and requires no additional installation or repository commands.

Review compares node shape and exact token bytes, including the full text of
comments and literals. Kotlin keeps newline bytes between tokens. Preprocessor
directives, Java Unicode escapes, parser failures and differences between raw
working source and normalized comparison bytes produce an unavailable summary.
Moves are conservative candidates for unique declarations whose relative order
changed and whose ranges intersect raw changed lines on both sides. Existing
preview and parser limits apply, along with structural node, range, and matching
work limits. The panel links to exact raw rows from the active comparison.

### Read-only comparison

- `ReviewContext` follows the selected session ID and its original checkout.
  A worktree ID must match the saved tree, task and directory. A session
  launched in the main checkout ignores any other saved worktree for the
  same task. Without a session, use the task's selected launch checkout.
  On each visit, refresh inventory and sample that session before reading
  the first diff. Select the sole verified non-launch checkout in live use,
  or the uniquely most recent verified non-launch checkout if no others
  are live. When several are live or the latest history is tied, start
  at launch. Only pinned identities with matching
  branch bytes count as evidence. The picker includes every verified
  checkout in the same repository and puts live and last-used choices
  first. Inventory and activity updates refresh the menu during Review.
  Checkout selection stays fixed until the user chooses again or starts
  another visit. The original context identifies the visit, task,
  terminal, Library and PRs.
  A failed switch retains the previous comparison. An invalidated
  selection requires another explicit choice or a return to launch.
- Additional comparisons are explicit. Keep the chosen checkout identities
  in memory by `ReviewContext` across visits.
  Accept trusted main checkout directories and registered app worktrees;
  don't scan neighboring folders, change the active repo or infer authorship.
  Recheck each independently on open, refresh and while active. A failed
  comparison doesn't replace or invalidate another.
- `ReviewGit` checks directory identities, repository and admin paths,
  registration and actual branch or detached HEAD. For managed work, also
  check the saved task association. For linked worktrees, require the
  directory and admin identities, worktree pointer, backlink, common
  directory and safe local storage before running Git in the checkout.
  Recheck HEAD, the current branch, the index and effective line-ending
  attributes across each read. Local Changes requires no shared history
  or remote.
- Reuse the [Git process boundary](#execution-and-removal). Before discovery,
  check storage and list config keys without following includes. Refuse
  includes, redirected storage, alternates, external filters and configured
  command hooks. In a verified external linked checkout's admin
  `config.worktree`, permit one `core.worktree` value that exactly matches
  the pinned physical checkout path. Other config keys and storage still
  undergo the same checks. Disable text conversion, external diff, index refresh,
  lazy fetch, system attributes and global attributes/excludes. Use
  literal path arguments and bounded output, never shell interpolation
  or a patch header as a path.
  Git itself and the local object database must be trusted; this isn't
  isolation from a malicious local writer.
- `git diff --cached` compares HEAD to the index, using the empty tree
  before the first commit. Match NUL-framed `--raw` and `--numstat` records by exact
  path bytes, including both names for renames.
  `ls-files --stage -v` identifies blobs, modes, stages and hidden entries.
  A bounded `ls-files --format` listing supplies effective line-ending
  attributes by exact path bytes. Its fixed attribute pathspecs skip
  paths with active working-tree encoding or `ident` rules.
  Use `diff-files` with `--ita-invisible-in-index` for intent-to-add and
  `ls-files --others --exclude-standard` for other non-ignored entries.
  No path is collapsed across groups. Git warnings, incomplete framing and
  unsupported encodings fail the read. Bound each pipe at 16 MiB and raw
  change, index and path listings at 16,384 NUL fields each.
- Branch Review enumerates commit refs from local heads, remote-tracking
  refs and tags. Pin the full ref, its object ID, the resolved merge base
  and HEAD. Use the same raw parser for merge-base-to-HEAD changes.
  To include the disk, read merge-base-to-index changes by exact path
  with renames disabled, overlay the verified disk scan, discard unchanged
  paths, and pair unambiguous exact renames. Normalize working bytes
  against the real index version before comparing to the merge base.
  Ref, merge base and HEAD identity are revalidated for reads and previews.
  Working-tree previews also check the index, line-ending attributes and
  untracked paths, then verify raw disk bytes for the selected files.
- `ReviewDisk` compares actual owned regular-file bytes and owner-executable
  bits with the index, not stat-cache guesses. Open directories without
  following links, read leaves relative to them, and hash link text without
  opening targets. Match Git's blob framing and object format for index
  comparison. For tracked regular files marked as text, convert CRLF to LF
  before comparing working bytes with the index. For automatic text
  attributes, require ordinary UTF-8 text and preserve legacy CRLF index
  contents in patches. Working-tree encoding and `ident` retain raw comparisons.
  Raw bytes and modes supply the working-tree fingerprint and verify
  subsequent patch reads. Bound disk reads at
  16 MiB per entry and 128 MiB total. Conflicts, hidden flags,
  submodule interiors, collapsed directories and unreadable entries make
  the snapshot incomplete. This does **not** replace the stricter M4
  removal check, which also protects ignored work.
- Read Git blobs by full ID in batches and apply the snapshot's line-ending
  rules after verifying working files. `ReviewPatch` compares byte lines of
  UTF-8 source off the main actor. Split large edits around matching lines
  before computing bounded collection differences. Limits are 4 MiB per
  side, 64,000 lines combined and 16 KiB per line. Report binary or unsafe text, links,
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
paths, groups and versions on the same checkout, HEAD and comparison. A failed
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
changes from navigation and the diff. Explicit marks atomically update
the private `ReviewCheckpoints-v1/checkpoints.json` under the workspace
support root. `Reviews-v1` is independent. Checkpoints are limited to
512 entries, 4 MiB and 30 days. Saving compacts expired and excess
entries. The Review options menu clears all checkpoint data.

Scope includes the task and session, physical checkout and Git
directory identities, branch bytes or detached commit, and Branch
Review base ref, resolved merge base and working-tree mode. A mark
matches the exact path bytes, group, rename source, status, modes and
both content identities. An unrelated commit can change HEAD while
leaving a mark valid on the same branch. Changed marks remain open
and count toward remaining progress. Explicit marking revalidates the
live comparison, verifies its text preview and rejects incomplete
comparisons. Reads are checked against the current visit and file
identity before applying results.

The incremental panel compares each side of the viewed patch to the
corresponding current side, including absent files and modes. It reads
immutable Git blob references while the objects remain available, and
can recover up to 64 KiB of raw working-file text for the disk side.
The panel applies each version’s line-ending rules and shows when
those rules changed. If previous content is unavailable, the full diff is the re-review
surface. Review creates no Git objects and makes no index changes.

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
Chat** uses Ghostty’s paste API for a single printable reference. Capture
the checkout, session, connection, tab, pane and invocation. For agents
started at a shell prompt, query tmux again on insertion and check the
helper is still in its terminal’s foreground process group. Recheck the
selection and attachment after the asynchronous query. The user controls
submission. A plain shell has only Copy. The app cannot see whether a CLI
is accepting a prompt.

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
above the provider issue lists. Sessions remain reachable across repositories,
filters, missing issues and legacy IDs. Session rows resolve issue keys from
the loaded provider lists before search and status filters. Branch labels
come from Git's worktree list, grouped by saved repository and matched by
the session's launch directory. A linked checkout must also match its saved
worktree ID and task. The read runs outside the tmux actor and a later
refresh supersedes earlier results. Missing labels never block attachment.
Resuming resolves the saved checkout identity from the catalog when possible.
Attachment is independent of Git, provider access and checkout availability.

**⌘O** seeds the picker from the catalog's recent repositories and scans
configured parent folders off the main actor using filesystem metadata.
It retains the saved checkout identity when a scanned path matches a recent
entry. After a pick, the session manager validates the checkout and probes
the relevant tmux sockets. It reuses the latest live terminal for the exact
repository task and directory, using in-app focus and tmux timestamps, or
starts a shell in the main checkout. An inconclusive probe prevents a new
launch. **Browse…** selects a checkout through the native folder picker.

**⌘K** lists loaded provider issues, worktrees and saved workflows for the
current checkout, deduplicated by task. **No Repository** also exposes
legacy runs without guessing their checkout.

**Hide from Sidebar** stores task IDs in local preferences. An issue uses
its provider identity across checkouts. The sidebar excludes hidden issues
before counting and truncating results. **Hidden items** shows hidden
issues from loaded provider results regardless of filters. A hidden issue
with a worktree or saved workflow in the current checkout also appears
there if it has left the provider results. Restoring it makes that work
available in **⌘K**.
Older local hide preferences are retained and real local work remains
searchable in **⌘K**.

## Pull requests

`WorkspaceView` owns a `PullRequestsController` and switches the detail
split’s inspector between Library and Pull Requests. Review hides either
inspector. Session selection changes the link section while leaving search
results and pagination intact.

`GitHubPullRequestClient` runs bounded, noninteractive GitHub CLI GraphQL
queries against github.com from outside the checkout. Search always
uses `author:@me` and adds `user:@me` in the default personal scope. Each
response identifies the viewer. The client verifies that every PR was
authored by that viewer and that the viewer owns its base repository in
personal scope. Explicit opt-in is stored in local preferences. Raw
search totals and CLI diagnostics stay out of the inspector. A search
response can retain verified rows and pagination when GitHub reports a
failure on a recognized optional PR signal. That signal is shown as
unavailable when displayed. Errors affecting viewer identity, verification
fields, or search data invalidate the page.

Only confirmed PR node IDs are stored in local preferences, keyed by
scope, viewer ID and session UUID. The inspector clears account data when
its scene deactivates and refreshes the viewer before showing it again.
The client checks the current viewer before sending a batch of saved IDs.
It validates each returned node against the requested ID and scope. An
optional signal failure suppresses that signal. A verification or state
failure makes that link unavailable while other verified links can appear. The
controller reports all merged only when every link is verified and merged.
Context changes cancel linked lookups and invalidate late results.
Search cursors stop after 20 pages of 50 results, per GitHub’s search cap.

Suggestions use the focused attached session’s verified Review checkout
and local `origin`. A suggestion requires the PR’s head repository and
byte-exact head branch to match the checkout. Git verification runs off
the main actor on opening, refresh, context changes and app activation.
Suggestions become associations only when the user clicks Link.

## GitHub issues

`GitClient` reads one local `remote.origin.url` without config includes.
Accept standard github.com origins with a validated owner and repo. Pass
only `github.com/owner/repo` to `gh issue list --repo` via separate process
arguments. Run outside the checkout with prompts disabled and a fixed host.
GitHub CLI owns authentication. The app displays a generic failure without
echoing a remote URL or CLI diagnostics.

Fetch up to 50 open issues on first selection, including a lookahead row.
The window controller keeps pending requests, paginated results, empty
lists and errors in memory for each physical checkout. Locally verify
the repository and origin off the main actor on return, and discard
results when the project or checkout changes or fails verification.
**Refresh GitHub Issues** starts at 50 and **Load More Issues** increases
the current limit by 50. Bind each request to the validated GitHub project,
bound command time and output, check the origin before and after fetching,
and reject malformed records or duplicate numbers. Search
and issue text stay in memory. Parse the selected description with
Foundation's Markdown parser off the main actor. Use block
and inline presentation intents to populate the native issue reader. Build
the issue link from the validated slug and positive issue number.
Neither provider supplies terminal input. Suggested Git names may include
issue text and are visible before opening the terminal.

## Jira Cloud boundary

### Connection and privacy

The Jira integration supports one Jira Cloud account using an email address
and a scoped API token. See [setup and recovery](../README.md#connect-jira-cloud-optional)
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
arguments, environment or an issue database. Restore independently
of tmux and check the account ID before loading assignments again. The window
presents connection setup from the app menu with or without a repository,
and the sidebar shows assignments when connected. Disconnect cancels reads
and discards the snapshot and filters before deleting the item. Restore and
deletion failures have alert and app-menu recovery. A deletion failure retains
the scope for retry. Remote token revocation remains the user's responsibility.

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
- The launcher binds the displayed plan and task together. **Current**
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
  or choose a local or freshly fetched origin base before opening the terminal. Fold names into bounded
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
Open Terminal and Restart revalidate the saved target before launching or ending an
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

`SessionManager` serializes tmux mutations and targeted checks off the main
actor. Ordinary discovery runs its read-only tmux probes on a queue shared
by all refreshes of one manager, with two workers. Each command has a
two-second deadline and a 64 KiB output limit per stream. A timed-out
session skips the fallback exit probe. Tab changes can use the manager
while unrelated sockets are being probed. The manager checks the refresh
generation and socket fingerprints before committing discovery changes.
Cancellation and commit compete for the same request. A refresh that claims
commit first can update the stale socket cache and retire hook files.
A replaced socket is reported as unknown. If a live result's socket keeps
the same identity but its change time moves when clients attach or detach,
discovery retries that probe once. Further changes to the same socket or
to another live socket during the retry cause discovery to discard the
refresh and preserve the attached clients.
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
Renaming revalidates the live pane and checks its ownership marker.
Only bounded, Base64-encoded text enters the tmux command.
Missing or invalid names fall back to the program. Names aren't part of
session identity, attach commands or provider conversations, and a fresh
launch or restart has no custom name.

### Terminal tabs

Each shell session starts with one tmux window. **New Tab** creates
another login shell in the session’s original folder (`#{session_path}`)
after revalidating the repository or managed worktree. No Git switch,
new task, separate workflow, extra client or additional Ghostty view is
required. Tab selection is shared by attached clients. The app shows
the active pane of each window, including windows created outside the UI.

`TerminalTab` uses a server-assigned window ID for selection and closure.
Indices can be reused and are for display only. A single query reads live
session metadata and lists the windows. Check the exact owner, membership
and active pane. Use fixed tmux commands and numeric IDs, then verify the
result. Closing a tab requires confirmation and ends that window’s commands.
A server-side guard reserves the final window for the session Stop action.
Exiting a shell also closes its window.

On launch, activation, manual refresh and client exit, enumerate canonical
labels in the current user's private `tmux-UID` directory. Check socket type
and owner, then query tmux with `-N` (no server creation). Only an exact
live `workspace` with a matching marker and valid metadata is listed.
Ignore unmarked M1 sessions, malformed records and stale sockets; never
delete socket files. Discovery makes one bounded query per candidate and
may make a second, unfiltered query to confirm a hook session's exit. Client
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
Ghostty handles the event. Only the active pane can request keyboard focus
when loading. Session actions and checkout context follow that selection.
Input, automatic terminal replies, output, geometry, failure and exit
callbacks use the originating connection ID independently of focus. Replacing
or reattaching a session creates a fresh ID and Ghostty view so queued
work cannot reach a replacement. Discovery reconciles all panes, including
hidden ones, without restarting a missing process.

`PTYClient` waits for both the child's exit and output drain. tmux's default
pane cleanup also applies to nonzero exits; retaining failed panes can leave a
dead interactive shell attached indefinitely. When the client exits, tmux may
clear its alternate screen and leave a socket file. To diagnose a CLI that
exits immediately, start it in a terminal tab to keep the parent shell open.

## Optional agent activity

A session ID follows a workspace across attachments. A separate invocation
UUID follows one interactive agent command in one tab. The session option
`@aw-activity-v1` is `terminal` for new shells with tracking. Missing or
unknown metadata never prevents attach. Earlier direct CLI sessions retain
their existing hook mode and session UUID. See the
[original provider probes](../.agent/m6-design.md).

```
shell command → foreground helper → installed CLI → provider hook stdin
                        |                                  |
             pane marker with UUID               reduced signal per UUID
                        |                                  |
                        └──────→ per-tab and sidebar status ←──────┘
```

### Launch and trust

- Tracking is enabled by default for new sessions. The Terminal menu
  controls future launches. The server retains the setting for its tabs.
  `Resources/Shell` uses zsh startup and a first-prompt callback, Bash
  `PROMPT_COMMAND`, macOS sh `ENV` or fish `-C` to define temporary
  functions after the user’s profile runs. Leave existing functions
  intact. Unsupported shells, explicit `command` invocations, absolute
  paths and custom launchers can bypass tracking.
- `WorkspaceMain` routes `--agent-workspace-run` to a headless helper.
  Resolve the installed CLI on the current shell PATH. Require the
  original terminal ID, pane ID and foreground TTY. Skip known utility
  commands, redirected input and explicit hook options. Probe version
  and help with null input, bounded output and timeouts. Failed probes
  leave the CLI available without app hooks.
- Publish `@aw-agent-v1` on the originating tmux pane only after checking
  the server’s owner and observation mode. Its fields are the program,
  invocation UUID, helper PID and hook mode. Spawn the CLI in the same
  process group on the original TTY. Preserve the arguments and exit
  status. Remove only the matching marker and retire that invocation’s
  hook files on return. The shell stays open.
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
excludes child events and compaction from the root reading, hashes provider IDs and discards raw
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
  track up to 128 hashed tool IDs per turn and keep a bounded history of
  168 retired turns. A delayed model completion,
  access check or unrelated tool result cannot clear a `request_user_input`
  question.
  A completed model request isn't a turn end. An access check precedes the
  actual permission decision. A matching return can clear an access check
  by tool-use ID. For Bash checks without an ID, the helper can correlate
  an unambiguous open call by hashing the command and tool name. Separate
  pending call identities keep attention visible across parallel approvals
  and questions. Reserve slots for attention after the ordinary tool budget.
- Copilot has no hook turn ID. Compare source milliseconds only within the
  pinned session. Submission may be queued. Prompt transformation and tool
  results report progress only with an open submission. An `ask_user`
  result can supersede an input notification; unrelated tool results cannot.
  A transformation at the submission millisecond can advance a single
  open prompt. Other tied progress defers to a boundary or notification.
  Overlapping submissions
  cannot establish which prompt stopped.

The helper drops over-budget supplemental progress samples without losing
turn pairing. Requests may already be answered, and a reported stop is a
boundary, not quiescence. Neither provider proves success.

`AgentActivityStore` keeps one bounded snapshot in
`Activity-v1/<invocation-uuid>/` in app support. Reuse the
owned, no-link file primitives, verify identity and canonical encoding,
serialize updates with a short bounded lock and atomically replace the
record. A detectable write gap disables readings. A hook can't create a
route. Stop, Restart and confirmed external exits retire matching files
only; uncertain ownership, interrupted writes or exits while the app is
away can leave unused directories. Discovery never adopts them. These
signals are advisory, not authenticated against other same-user processes.

`TerminalController` polls running sessions about every two seconds. `SessionManager` revalidates the live session before
reading the signal for each registered foreground job. A suspended job
does not receive Review actions. For the sidebar, attention takes
precedence over working, then done, then a neutral reading. Check request and session identity again when returning to
the UI. Require a new report after an observation gap or relaunch. Keep
earlier reports in Activity Details and reject future-dated signals.

The specialist route classifies dedicated lifecycle commands and marked
child samples before the root decoder or lock error handling. It updates
an optional canonical `specialists.json` under the same invocation and
lock after the root pins the matching provider session. Codex workers
correlate by hashed child and turn, and Copilot workers by hashed child
when supplied. Child-local Copilot tool reports require the pinned parent
session. Codex launch requests use hashed session, turn and tool
call identities and expire after 30 seconds. A matching return clears the
request independently of other calls. Copilot starts without an ID produce
a short notice outside the worker counts. Missing or corrupt specialist
records leave the root reading available.

The snapshot retains up to 24 workers and five recent action summaries per
worker. Outstanding calls remain separate from history, so a returned tool
cannot obscure a newer running tool or waiting specialist. Bounded eviction
prefers stopped and quiet records and retains tombstones. The app uses
recognized tool and input shapes for action labels and carefully filtered
file basenames. It discards raw paths, commands, prompts, arguments and
results, and never verifies success by examining output.

The terminal overlay belongs to a workspace session and stable tmux window,
or to a direct CLI session. The controller merges fresh observations into
up to 24 recent workers per tab in memory. The invocation UUID, hashed
provider session and row digest distinguish workers across CLI replacements.
A gap or exit clears live status. Done reflects an explicit CLI stop.
History survives tab switches and observation gaps and is removed when
the tab or session closes or the app quits.

Working and waiting specialists appear as individual buttons in a vertical
stack. The stack uses compact rows in small panes and scrolls when those
rows exceed the available space. When work is quiet, the latest specialist
has a single compact button. The chevron opens a list of recent workers and
provisional hook notices. A worker choice pins the identity in the popover.
The terminal keeps its full size and the overlay sits below the tab bar
without changing terminal focus when reports arrive.

Opening worker output starts a cancellable local reader. Codex rows can
carry validated child and turn hashes whose combined digest matches the
row key. The reader uses those hashes to verify the rollout filename,
session metadata and exact turn. Copilot output matches the parent session
and envelope agent ID in its event log. The reader uses the configured
provider homes, rejects symbolic links and requires regular, owned files
with a single link. It validates records in order so intervening session
and turn boundaries are checked. A refresh reads up to 64 MiB, up to 8 MiB
per record, with a two-second deadline. It ignores incomplete lines,
marks output truncated when a read limit is reached, and displays only
matched assistant text in memory. An open popover reuses the parsed output
while the verified file revision stays the same. Hook events determine
specialist status.

`AgentReading.indicator` drives the badge, card outline, section count,
split-pane icon and terminal activity bar. During continuous observation,
silence leaves the status unchanged. Model and tool progress, including a
completed Codex request, keep **Working** visible. Questions, permissions,
errors and interruptions show **Needs attention**. Only a paired turn stop
shows **Done**. Startup, submission alone and uncertain evidence leave the
indicator neutral. Codex uses local receipt time. A missed hook can leave
the status out of date until another report arrives. No change of selection,
focus, terminal input or clipboard follows a report.

### Processes and checkout evidence

A verified tmux query supplies each pane PID and its server PID.
`TerminalProcessScanner` runs off the UI and session manager actors. It
samples bounded same-user descendant trees and checks parent and start
identity before keeping observations. It reads executable basenames,
working directories and TCP listen sockets. Process arguments, terminal
output and network payloads stay outside the scan. Group known runtimes
with their listening children and deduplicate ports. Incomplete scans
remain visible as partial evidence.

`SessionManager.sessionBranches` groups lookups by verified local
repository. Git supplies the set of registered candidates, including
independently created linked worktrees. The controller matches the longest
component prefix, pins the root and admin identities, and keeps the most
recent inactive checkout alongside simultaneous live checkouts. Each
session has its own history. The inventory refresh runs separately from
hook polling.

The optional `locations.json` record shares the hook lock and has its own
size limit. Confirmed root and specialist tool returns can record hashed
absolute directory prefixes using explicit workdir fields, a narrow
literal command or patch shape, or the supplied cwd. The helper never
opens or resolves those strings. These reports supply historical evidence.
Process scans establish live use, and Git registration supplies each
checkout path used by Review.

## External terminals

Copy Attach Command uses only a generated label and fixed, quoted tmux
syntax. It assumes the same tmux socket root. Open in Ghostty.app resolves
`com.mitchellh.ghostty` via `NSWorkspace` and requests a new application
instance with `-e`, the resolved tmux executable and separate arguments.
Use the absolute socket path so Ghostty need not inherit `TMUX_TMPDIR`.
This is the Launch Services equivalent of macOS `open -na Ghostty.app
--args ...`, as recommended by `ghostty --help`. `-e` passes arguments
directly without shell expansion. Neither approach uses Apple Events,
accessibility scripting, `attach -d` or provider-specific commands.

## Managed agent runs

`AgentRunning` runs one agent on one request and returns one result.
`CodexRunner` is the only implementation and uses `codex exec`. Nothing in
the app starts a run yet. There is no scheduler, resume or interface.

### Request and launch

A request names the run, stage and attempt, a checkout, a personal Codex role,
an optional main skill and up to four supporting skills, a prompt, a model, an
effort, read-only or workspace-write access, an optional output schema and a
timeout. Problems are part of the
result. Cancelling the Swift task stops the run.

- `AgentRole` accepts only `name`, `description`, `model`,
  `model_reasoning_effort` and `developer_instructions`. Any other setting
  fails by name, since the run would ignore it.
- `SkillSnapshot` copies up to 64 files and 1 MiB, with a SHA-256 for each file
  and the whole skill. It fails on links and names it can't represent. The main
  `SKILL.md` goes in the prompt. Its other files and every file of a supporting
  skill are copied to `skills/<name>` in the attempt folder, so links between
  skills resolve. The prompt names those folders. Codex loads the installed
  copy of any skill named `$name` in a prompt, so each one is disabled for the
  run. Links to skills are refused.
- Checks before launch cover the Codex version (0.180.0 or later), the bundled
  model list and its efforts, the checkout identity, and overlap between the
  checkout and the `AgentRuns` or Codex folder. `ultra` and `persistent` are
  refused.
- The child gets an allowlisted environment without API keys, and its own
  temporary folder. User configuration, rules, apps, plugins, hooks, goals, subagents,
  memories and web search are turned off by flags.
- Codex runs outside the sandbox and starts some programs there through PATH.
  They must not be reached through the checkout or `AgentRuns`, where an agent
  could change them. The runner follows every link on the way. It drops PATH
  entries that fail this check, and refuses to start if `codex`, `node`, `git`,
  `zsh`, `bash`, `sh`, `awk`, `env`, `sed`, `tr` or `wc` fails it. A missing one
  is fine, except `codex`, which runs by its resolved path.
- A workspace-write run can write to the checkout, its temporary folder and
  `AgentRuns/<attempt>/evidence`. `AgentRunOutput.evidence` gives that path
  before launch. Callers can't add other folders. The session record must list
  exactly these folders, in the same order. Read-only runs get no evidence
  folder and can't write temporary files either.
- An agent run takes the same exclusive checkout reservation as verification,
  branch changes and worktree removal. Read-only runs take it too.

Codex accepts some unsupported settings silently. After the turn starts, the
runner compares the working directory, model, effort, approval policy and
sandbox in Codex's session record with the request. It stops the run on a
mismatch, a rerouted model, or no readable record within two seconds. It
checks every recorded turn again at the end. A session record over 64 MiB, or
one with a line over 8 MiB, can't be checked. An otherwise successful run then
fails as `settingsUnconfirmed`, and its payload stays on disk.

Events are delivered in order on the run's own thread. A caller that blocks
in `onEvent` delays cancellation, timeouts and settings checks.

### Stopping and cleanup

`OwnedProcess` launches the child in its own process group. Codex puts each
tool command in another group, so the runner samples descendants about four
times a second and records their PID and start time. Stopping sends SIGTERM,
waits two seconds, then kills the group and recorded processes. A normal exit
also removes recorded processes that remain. Only the owned group and
processes that still match a recorded PID and start time are signalled.

The runner reads the result only after those processes are gone. If it can't
show that within five seconds, or the agent exceeded 1,024 live processes,
cleanup is `unproven`. The checkout then stays reserved until the app exits,
and the temporary folder is kept. The first cause of a stop is kept over later
symptoms.

### Results and saved files

`finished` means that Codex exited with 0, its last turn completed, the
settings were confirmed, no event was malformed, and the payload was
nonempty and at most 256 KiB. An event over 1 MiB is skipped and listed in
`gaps`, as are events Codex reports dropping. The run can still finish, so
callers should check `gaps`. It says nothing about the content. The runner
returns the exact bytes even if a schema was requested and they aren't JSON.

Each attempt saves `request.json`, the prompt, schema, skill files, normalized
events, the last 256 KiB of stderr, the payload and `result.json` in
`AgentRuns/<attempt>` under the app's support folder. Files are private to the
user. An existing attempt is never reused. Raw stdout, command output and
reasoning are not saved. The contract's runner guide asks for raw stdout. This
app leaves it out because it can contain command output and secrets. Events are
limited to 4 KiB per text field and 1 MiB in total, and dropped events are
counted.

### Phase contract

`PhaseContract` bundles version 1 of the external phase contract from
`perrness/skills`, at the commit in `PhaseContract.revision`. The runner knows
nothing about it. A caller loads the contract before launch, passes `skill` as
a supporting skill and `resultSchema` as the output schema, and then calls
`check` on the payload of a `finished` run. `load` fails if a bundled file
differs from the pinned digest, or the schema uses a rule that
`PhaseResultSchema` doesn't implement.

`check` reports the first problem as `missing`, `malformed`,
`unsupportedVersion` or `schemaViolation`. It reads strict UTF-8 JSON, refuses
duplicate fields, and never removes code fences or prose. It matches the
contract's Python validator with two exceptions. JSON nested more than 128
levels deep and integers too large for a `Double` are malformed here.

A conforming result becomes an `UnacceptedPhaseResult`. That proves its shape
only. Of the contract's 44 golden cases, 7 fail this check, 5 are assignments
to refuse before launch, and 32 conform. 21 of those 32 are still invalid,
because they answer another attempt, misreport the changed files, lack
evidence or break another rule that needs the assignment and checkout. Those
checks, and refusing a bad assignment, belong to the workflow in issue #63.

The tests hold unmodified copies of all fixtures and schemas, and fail if a
copy or the bundled files drift. To move to another commit, run
`Support/refresh-phase-contract.sh`. It refuses a changed version 1 schema
and replaces nothing until the new copies are complete. Nothing follows the
producer's main branch.

### Limits

- The live check in the README has not been performed. Sign-in, model access,
  and whether the provider accepts the contract's schema are unverified. The
  real Codex 0.180.0 binary was checked against a local stand-in for the API.
- The phase skills and `verify` come from the Library, and may not match the
  bundled contract. The workflow must check that. Installed skills also stay
  readable on disk, so an agent can still open one.
- The evidence folder has no size limit. An agent can put anything in it,
  including links to other files, so readers must not follow links.
- Both access levels can read the whole disk, including credentials. Network
  access is off for commands, but what the agent reads can reach the provider.
- Redaction covers events, stderr and messages in the result. It recognizes
  common token formats and the forwarded proxy credentials. The payload,
  prompt, skill files and the role instructions in `request.json` are saved
  exactly as they are.
- Tool commands inherit the environment, including proxy credentials. Codex
  also loads `$CODEX_HOME/.env`, and tool shells read the user's shell startup
  files. Variables from either can reach commands despite the allowlist.
- Only Codex itself is fixed to the file that was checked. The other checked
  tools are found again through PATH when they are used. A version manager's
  shim can choose a tool from settings in the checkout.
- Other programs found through PATH aren't checked, such as those the user's
  shell startup files run. The checked tools match Codex 0.180.0, and a later
  version may start others.
- A tool that lives in, or is linked through, a different checkout isn't
  detected, even if an earlier agent run could write there.
- A process that detaches between samples can escape cleanup. Processes running
  as another user, such as setuid tools, aren't tracked. A tmux server started
  by the agent is stopped with it. One that was already running is left alone.
- If the app crashes, buffered events are lost and Codex can keep running. The
  attempt has `request.json` without `result.json`. Quitting the app doesn't
  stop a run yet.
- `AGENTS.md` files are read live and aren't pinned. Custom providers and
  settings in the user's Codex configuration are ignored.
- The bundled model list can lack models added remotely. Those are refused.
- Saved attempts are not pruned.

## Process and environment

- Use `Foundation.Process` with a real Darwin `openpty` pair for the tmux
  client. This avoids running Swift or Objective-C in a post-fork child. Connect
  all three standard streams to the slave and use nonblocking I/O on the
  master. Keep the parent's slave open until detach or until the client
  exits and the master drains. Darwin can drop queued output when the last
  slave closes while Ghostty is still rendering a prior frame. Foundation
  manages the direct child and tmux owns the independent pane process.
- Set the starting size before spawning. Propagate Ghostty’s positive
  cell dimensions with `TIOCSWINSZ` and notify the client with `SIGWINCH`.
  Use `xterm-256color` outside, `tmux-256color` inside, UTF-8 and tmux
  history and mouse support.
- `TerminalLaunch` searches absolute PATH entries, then `~/.local/bin`,
  `/opt/homebrew/bin` and `/usr/local/bin` for tmux. Discovery and
  preflight never run shell profiles. A new terminal uses the interactive
  login shell (`SHELL`, then the account shell, then zsh). Only restarting
  an older direct agent session launches a CLI directly.
- Pass the chosen working directory through the process API, not shell text or
  a tmux format. Use argument arrays, fixed commands and data values, never
  interpolated titles, prompts, paths or issue text. Do not read CLI credential
  stores or forward terminal output to a service.

## Renderer and trust

SwiftPM pins [libghostty-spm](https://github.com/Lakr233/libghostty-spm),
a third-party wrapper with a checksummed prebuilt GhosttyKit XCFramework.
`make app` copies its runtime bundle and licenses alongside the app’s shell
integration and tmux configuration. Ghostty.app is optional. The embedded
view uses its own theme, configuration and resources. Review both the
Swift package and binary source when upgrading.

`TerminalDisplay` hosts an `AppTerminalView` with `InMemoryTerminalSession`.
Wait for parsing of each PTY chunk before requesting the next one. Return
input, terminal replies and resize requests through the originating
connection ID. Update the theme in place. The app owns menu shortcuts,
uses Ghostty’s paste protection for Command-V and disables terminal escape
sequence clipboard access. tmux clipboard integration is off. Plain left drag
selects text in Ghostty for Command-C. The view suppresses mouse reporting
only while dispatching each event of that gesture. Option-click and
Option-drag deliver unmodified left-button events to the terminal application.
The wheel retains tmux scrolling. Control-V reaches the foreground program
as input, including when Codex or Copilot handles an image from the clipboard.
The workspace cancels any drag locally before changing the active tab. Typed
keys and mouse reports travel through the live tmux client. A tab change from
another client can take effect before the workspace observes its snapshot.

SwiftUI and Ghostty share the background color from `WorkspaceTheme.Palette`.
Ghostty gets the foreground, cursor, selection and 16 ANSI colors for both
appearances. System follows the window. Explicit themes use the same colors
for both appearances, so switching themes keeps the grid and buffer intact.

The split header and sidebar summarize the session. For attached panes,
`TerminalController.paneActivity` reads the visible tab or the session itself
for older direct agent launches. A **Working** reading lights the active tab
and the bar in Ghostty’s 12-point bottom padding. Animation stops when the
window is inactive or Reduce Motion is on. Neither effect resizes the grid
or infers progress from terminal output.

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
depend on Ghostty, tmux and the CLI versions. Test the actual combination.
Renderer failure is separate from session exit. Neither provides a provider
turn outcome. Hook delivery in signed-in interactive sessions remains a
[manual check](../README.md#verification).

- Apple: [openpty](https://developer.apple.com/library/archive/documentation/System/Conceptual/ManPages_iPhoneOS/man3/openpty.3.html), [NSViewRepresentable](https://developer.apple.com/documentation/swiftui/nsviewrepresentable)
- External launch: [NSWorkspace.OpenConfiguration](https://developer.apple.com/documentation/appkit/nsworkspace/openconfiguration), [Ghostty initial command](https://ghostty.org/docs/config/reference#initial-command)
- [Ghostty source](https://github.com/ghostty-org/ghostty) and [Swift package](https://github.com/Lakr233/libghostty-spm)
- tmux: [manual](https://man.openbsd.org/tmux), [TERM guidance](https://github.com/tmux/tmux/wiki/FAQ)
