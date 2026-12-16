# Agent Workspace

A native macOS workspace for an interactive shell, OpenAI Codex CLI or
GitHub Copilot CLI. Pick a repository once, then start a session on its
current branch, switch branches, create a branch, or use a sibling worktree. Active Jira assignments
and the repository’s open GitHub issues share the sidebar. Run independent
sessions in tmux and [view up to four terminals together](#split-the-terminal).

[Agent activity](#observe-an-agent-optional),
[workflows](#use-a-workflow-optional) and
[local code review](#review-local-changes)
are optional. You can work without an issue tracker or remote.

## Build and run

Use macOS 14 or later, Swift 6 with Apple's Command Line Tools or Xcode, and a
recent tmux (3.3 or later recommended). If needed, install the developer tools
with `xcode-select --install` and tmux with `brew install tmux`. **Shell**
sessions use an interactive login shell (`-il`), such as zsh, bash or fish.

From the directory containing `Package.swift`:

```sh
command -v tmux
make test
make run
```

`make run` builds and opens `.build/Agent Workspace.app`. `make app` only
builds it. Both use a local ad hoc signature and require no signing
certificate. Quit the previous instance before rebuilding.
`swift run AgentWorkspace` is also available for development without an app bundle.
SwiftPM fetches the pinned [Yams](https://github.com/jpsim/Yams) YAML parser
on the first build. The app includes its terminal assets and workflow examples;
no npm setup, Node runtime, server, API key or full Xcode installation is
needed for the app itself.

Use your existing [Codex](https://developers.openai.com/codex/cli/) and
[Copilot](https://github.com/github/copilot-cli) installations. Each CLI has
its own prerequisites and sign-in. Check `codex --version` or `copilot --version`
in your normal shell. Neither CLI is required for **Shell**. The app looks
for tmux and the agents on its inherited PATH, then in `~/.local/bin`,
`/opt/homebrew/bin` and `/usr/local/bin`. It doesn't run your shell startup
files to find tools or launch agents. If a CLI needs your shell setup,
run it from a **Shell** session instead.

## Choose a theme

Use **Themes** in the menu bar or the palette button in the toolbar to pick
**Light**, **Dark**, **Christmas** or **GTA 6 Vibes**. **System** (the default)
follows macOS. The workspace and terminal update without restarting the
session, and the app remembers your choice across launches.

**Christmas** brings a winter cabin to the launch screen, a small Santa
by the launch controls or session status and light snowfall across the
workspace. **GTA 6 Vibes** pairs a sunset skyline with neon edges, moving
reflections and a glowing terminal cursor. With **Reduce Motion** enabled
in macOS, snow and moving highlights disappear. The artwork and activity
indicators stay visible.

## Choose a repository

Press **Command-O** or use the folder button at the top of the sidebar.
Choose the root of a trusted main Git checkout with its own `.git` directory.
Use the **Repository** menu to switch between checkouts. The app remembers
your last explicit selection across launches. Selecting a repo or issue
never starts an agent or changes a branch.

- **New Session** (Command-N) opens launch controls for the main checkout
  without an issue. You can also select a Jira assignment, GitHub issue or
  local task. Choose a program and press **Command-Return** to start.
- Each session and worktree belongs to a specific local
  checkout and task. Two clones have separate histories even for the same
  issue. Changing repos keeps the selected Jira issue and loads its work
  for the new checkout. GitHub issues follow the selected repo.
- **Running sessions** appears just below the repository picker whenever
  a session is open. It lists attached and detached sessions across all
  repositories. Each row shows the repository, the branch when Git can read
  it, and the GitHub number or Jira key when the issue is loaded. Hover over
  the repository for the full session path. **Refresh Sessions** (Command-R)
  updates branch names after external changes.
  A pin shows the [workflow stage](#use-a-workflow-optional) you marked for that session.
  Switching repos opens launch controls in an empty pane or replaces the
  selected display. The previous process keeps running.
- **No Repository** lets you browse Jira and resume previous sessions. New launches require a repo.
  A legacy pane can restart only if its original folder identifies a main
  checkout or a saved worktree. Otherwise start a new session separately.

## Hide issues and tasks

Right-click an issue or task and choose **Hide from Sidebar**. You can
also hover over the row and use the crossed-out eye or the **…** menu.
To bring it back, click **Hidden items** at the bottom of the sidebar
and choose **Restore**. This list includes hidden items from the current
checkout and loaded issues, even during a search. For older GitHub issues
you may need to **Load More Issues** first.

The app remembers hidden items on this Mac across refreshes and restarts.
An issue stays hidden across checkouts. A local task stays hidden only
in the current checkout. Running sessions stay accessible.

To delete a saved task, right-click it, choose **Delete Saved Task...**
and confirm **Move to Trash**. This moves only that task's local workflow
folder, including its runs, drafts and results. The same action is available
on an issue or worktree row when it has a saved workflow. Your issues stay
open and visible, and your worktrees and sessions stay intact.

## GitHub issues (optional)

For a standard GitHub.com HTTPS or SSH `origin`, the app calls
[GitHub CLI](https://cli.github.com/) with the explicit owner and repository.
Install `gh` and sign in using `gh auth login` in your regular terminal.
Use `gh auth status` to check access. The app has no separate GitHub token
form. Repositories without a supported origin, offline use and CLI errors
do not block local sessions or Jira.

**GitHub issues** lists open issues, initially fetching up to 50. Expand
the list, **Load More Issues** or refresh next to the repository name.
Search matches loaded titles and numbers. Select an issue to read its
Markdown description, or open **Issue Details** in a running session.
The reader shows headings, emphasis, lists, checklists, quotes, code and
tables. Web links open on click. Images appear as text and the app never
loads embedded content. **View on GitHub** opens the original in your
browser. The app keeps issue text in memory and never submits it to an
agent. Check the suggested Git names before starting because they can
include words from the title.

## Connect Jira Cloud (optional)

This private, local build supports one standard `*.atlassian.net` Jira Cloud
site and account. It doesn't use a CLI's MCP sign-in, a backend, or Jira Data
Center. Only use your own token if your organization allows it. This is
not an authentication scheme for distribution to customers.

1. Use an expiring [Jira API token with scopes](https://support.atlassian.com/atlassian-account/docs/manage-api-tokens-for-your-atlassian-account/):
   `read:jira-user` and `read:jira-work`. No write or admin scopes are
   needed. You need Jira access and **Browse Projects**; issue security,
   field visibility and comment restrictions still apply.
2. Click **Connect Jira Cloud...**. Enter the site (e.g. `team.atlassian.net`),
   Atlassian email and scoped API token in the native form. Don't use a
   password, chat, terminal, environment variable or configuration file.
   The app verifies your account and saves the connection in macOS Keychain.
   If you copied the token, clear it from your clipboard before working in a terminal.
3. Leave **Criteria field** blank for a unique custom field named
   **Acceptance Criteria**, or supply your site's exact name or field ID.
   The app checks visible field metadata and shows the mapped ID. It never
   guesses between duplicates. If the field is missing, empty or unsupported,
   check the full description for inline criteria.
4. **Assigned to me** includes assignments in Jira's To Do and In Progress
   categories. Jira excludes the Done category, including custom statuses
   in that category, before returning the list.
   Search by key or summary and filter by status locally. Use **Refresh Issues**
   beside the site to reload from Jira. This is separate from **Refresh Sessions**.
   Select an issue to read the formatted description, acceptance criteria
   and newest visible comments. **Load Older Comments** pages back.
   Use **Issue Details** while working in a session or **View in Jira** to
   open the original. The app never sends issue text to a shell or agent.

From **Jira Account**, choose **Disconnect and Forget** to clear the local
connection and issue data without stopping sessions. This does not revoke the token at
Atlassian. Disconnect and reconnect to change the account, token or criteria
field. Local mappings, worktrees and workflow runs are managed separately.
On expiry, use a new approved token. For access errors, check scopes and site
permissions; for rate limits, wait the indicated interval before refreshing.
If Keychain access fails, unlock the login keychain and retry. If needed,
quit and remove only `local.agentworkspace.app.jira-cloud.v1` for this
connection in Keychain Access. A failed disconnect isn't a confirmed deletion.

There is no offline issue cache. Searching the issue lists keeps loaded
issue keys in **Running sessions**. When an issue is no longer available,
use the session name and short ID to return to the process. Refresh issues
when access returns.

## Choose how to start

For a fresh branch, choose **New from latest main** (Command-Shift-N),
edit the suggested name, pick your agent and press **Command-Return**.
Start fetches `origin/main`, creates and switches to the new branch at
that commit, then launches the agent. It doesn't move local `main` or
set the new branch to track `main`. A failed fetch stops the launch.

Use a recent `/usr/bin/git` from Apple's developer tools. Check the path
and branch preview before starting. Choosing a mode doesn't change Git.

| Selection | What Start does |
| --- | --- |
| **Current** | Run in the selected checkout as it is. No fetch or switch. |
| **Switch branch** | Search for a branch or choose **Use main**. **Latest from origin** fetches and fast-forwards the selected branch. A branch found only on origin gets a local tracking branch. Use **Switch now** to apply the switch without launching. |
| **New branch** | Create and switch to a new local branch. **From** defaults to the current branch. Pick **Latest from origin** to use the freshly fetched commit instead of the local tip. |
| **Use worktree** | Reopen the task's saved worktree or create a sibling on a new branch. Choose the base just like **New branch**, including **Use latest main**. Only committed files are copied. The original checkout stays unchanged. |

**Fetch origin** refreshes the branch list now without changing local
branches or files. Use it first if `main` isn't listed yet.
Under **Current**, **Get latest** fetches the same-named
branch from origin and fast-forwards the current branch now. To update local
`main` from another branch, choose **Use main**, **Latest from origin** and
**Switch now**.

**All sessions in the same checkout see switches and updates.** Branching
from the current local branch keeps staged and unstaged edits. Other
switches and updates require a clean checkout. The app won't stash, reset
or create a merge commit. Use a worktree to leave edits in place.
Fetch uses noninteractive Git access (SSH agent, HTTPS with macOS Keychain,
or local paths). Local options work without an origin or network connection.

For example, GitHub issue #42, “Fix login”, in `~/repos/billing` suggests
branch `aw/42-fix-login` and sibling folder `~/repos/billing-42-fix-login`.
A Jira issue such as WEB-17 suggests `billing-web-17-fix-login`. Edit
**Name** to change the suggestion. Names are shortened and normalized.
The preview shows numbered alternatives for retained branches. An occupied
folder is never reused without its saved association. The branch name can
become public if you push it yourself.

Worktrees share Git history and refs. Each repo and task pair can have
one managed worktree. Tasks with a saved worktree default to **Use worktree**.
Choose **Current** to run in the main checkout. The catalog lives in
`~/Library/Application Support/Agent Workspace/workspaces-v1.json`.
For sibling worktrees, the repo's parent folder must belong to you and
disallow group and public writes. Existing worktrees under the old
`Worktrees/` directory stay there.
**Other worktrees** keeps unlisted tasks accessible in the current repo.

For a Jira project or component, open **Manage...**, select the mapping
scope and use **Save Mapping**, **Replace Mapping** or **Forget Mapping**.
One distinct component match wins over the project default. The
**Repository** menu offers the suggestion when there's an unambiguous
match. It never changes your selected repository automatically.

### Inspect, recover or remove

**Refresh Status** in **Manage...** checks the actual branch, changes
and whether its tip is reachable from the **current base ref**. For a tree
created from origin this is the local `origin/<branch>` tracking ref.
Use **Fetch origin** to refresh it. Clean does not mean merged. A squash
or cherry-pick need not preserve ancestry. The app never pushes or deletes branches.

Close external editors and processes first. Stop any sessions using the tree;
detaching is not enough. **Remove Worktree...** asks separately about the
exact path and branch, then checks again. It refuses changes, ignored files,
unexpected directories, hidden index flags, submodules, locks, unmerged
commits, live panes and uncertain ownership or state. It uses Git without
force and **keeps the branch**. Keep the same `TMUX_TMPDIR` across launches;
the app can't detect every external user of a directory.

If something moved or creation failed, inspect the paths, local branches and
`git worktree list --porcelain` in the main checkout. A partial add can leave
a branch, directory or registration. Preserve the files and resolve the state
in Git before retrying. **Forget Association...** on a stale record only
forgets the link; it never removes files or sessions. Don't delete the app's
support directory as a way to reset settings. If Git can't verify a checkout,
choose another repository or resume an existing session.

## Start, switch and return

1. Choose a repo, select **New Session** or a task, then select **Shell**,
   **Codex** or **GitHub Copilot**. Click **Start** or press Command-Return.
   The CLI controls its own prompts and permissions.
2. Select the same or another task to open launch controls again. Each
   session has a row with a short ID and connection state. A task can have
   several live sessions.
3. Select a **session row** to switch to that running process. The toolbar
   shows the session folder. Open **Issue Details** there to read the issue
   or use **Manage Worktree** to inspect a linked checkout. Switching,
   closing the window, quitting and losing the display leave the pane running.
4. Reopen the app and select a discovered session to return to it. Use
   **Refresh Sessions** (Command-R) to reconcile external changes. The app
   also checks when it becomes active and when a client exits. It never
   relaunches an exited shell or agent.

To tell sessions on the same task apart, hover over a row in **Running
sessions** and click the pencil, or right-click and choose **Rename Session...**.
Type a name and press Return. Escape cancels; **Use Default** restores the
program name. You can rename a detached session without switching to it.
The name stays with that pane when you quit and reopen the app.

Right-click the selected row in **Running sessions** to **Detach** or
**Restart**. Detach disconnects just the app. **Resume** reconnects.
Restart checks the original folder, shell and tools first, then ends the
session and starts a fresh process with a new ID. Agent conversations do
not resume on restart.

**Stop** in the toolbar ends only the selected session, for *all* connected
terminals. Stop and Restart require confirmation. If a folder or CLI has gone
away you can still attach to a running session with tmux. Detached processes
use resources until they exit or are stopped. Sessions do not survive reboot.

Local tmux sessions don't need **Local Network** access. macOS can show
the prompt under Agent Workspace's name if a shell script, CLI or one of
its tools contacts a device on your network. You can deny it for local work.

Scroll with the wheel or trackpad; press `q` to leave tmux copy mode.
Option-drag selects text for Command-C. Command-V uses xterm's paste handling.
Control-C goes to the process. Shift-Return sends Control-J in agent launch
modes. Control-B is the tmux prefix; press it twice to send it through.

## Split the terminal

Click **Split** in the toolbar or press **Command-D**. The first split keeps
the current session and fills up to four panes from **Running sessions**.
Choose **2**, **3** or **4** beside the toggle. Two panes stack when the
terminal is narrow. Drag a divider to resize panes or double-click to reset it.

- Click a terminal to type there. The outline marks the selected pane.
  The sidebar shows the matching pane number. The toolbar, Workflow
  and Review follow that selection.
- Use the **⇄** menu in a pane header to pick another session, swap with
  an open pane or choose **New Session**. Selecting a sidebar row focuses
  its open pane, fills an empty pane or replaces the selected session.
- **Single** (Command-D) expands the selected terminal. **Split** restores
  the layout. The other terminals stay connected in the meantime.
- Click **×** to remove a pane. Removing a pane, reducing the pane count
  or replacing a session disconnects that display and leaves the process
  running. **Stop** still requires confirmation.

## Observe an agent (optional)

Choose **Codex** or **GitHub Copilot**, check **Observe activity**, then
**Start**. This applies to one launch. Shell and earlier sessions are
unchanged. The sidebar shows connection and activity separately. A detached
agent can still be working. Click or hover over its activity badge in
**Running sessions** for the source, time and limitations of the report.

**Running sessions** shows the status of the current turn.

- **Working** means the agent has reported model or tool activity. A light
  moves around its session card and along the bottom of its attached
  terminal, even between reports. Each pane shows its own activity. The
  bar doesn't estimate time remaining. With **Reduce Motion** it stays still.
- **Needs attention** means there's a question, permission check, error,
  cancellation or interruption to check in the terminal. The orange count
  in the section header includes these sessions.
- **Done** means the CLI reported the end of the turn. Check the result
  before relying on it. Other hooks can continue the turn.

A gray icon means the app can't confirm a turn status. Hover over it for
details. A queued prompt or a live terminal alone won't trigger **Working**.

| CLI | What to expect |
| --- | --- |
| Codex | Adds background command hooks for this invocation and runs without the shared daemon. Review the commands in `/hooks` under your normal trust policy. An access check may resolve automatically. |
| GitHub Copilot | Loads a local hook plugin for this invocation only. Reports cover the whole session. A permission or input notification may already have been answered. |

Status follows the reports the app receives. A missed report can leave
the status out of date. After reopening the app or losing observation,
the app waits for a new report before showing a live status. If the start
hook was missed, a new prompt or Codex model request can start observation.
Resume reconnects tmux without replaying events or resuming a provider
conversation. The app never answers a prompt.

The app checks version and help for Codex 0.177.4 or later in 0.x and
Copilot 1.0.126 or later in 1.x. These are candidate versions, not a
guarantee of delivery. If setup fails, Start runs the CLI without app hooks.
If reports are missing, check **Refresh Sessions**, the CLI's hook settings,
trust and policy, and whether the app moved or storage is unavailable.
Don't relax permissions to make observation work. If sessions conflict or
tracking stops, use the CLI directly or start a new observed session.

Leave the box unchecked to opt out. **Restart Without Hooks** also opts out
but ends the existing process. **Restart with Activity Hooks** won't stop
the original if hook setup fails its preflight. Detaching or quitting
doesn't change an already running CLI's setup.

Hooks can receive sensitive prompts, replies, tool inputs and tool outputs.
The local helper discards the content; it keeps only status, times, app identity and
hashed provider identifiers with limited ordering data under
`~/Library/Application Support/Agent Workspace/Activity-v1/`. Copilot's
generated plugin also lives there. The app doesn't edit your CLI or project
configuration, grant trust, inspect the terminal or send workflow prompts.

## Use a workflow (optional)

Open **Workflow** beside the terminal. Expand **Investigate**, **Design**,
**Plan**, **Implement**, **Verify** or **Review** in any order. Each has an
editable example prompt. You don't have to start a run, submit a response
or approve anything to use another prompt.

- **Copy Prompt** copies the text you see. Paste it into the intended agent,
  not a shell. Nothing is sent automatically. Edits stay in the open panel
  until you hide it or switch tasks or sessions.
- **Add Link to Issue** adds the visible Jira or GitHub issue's URL to
  this prompt only. It leaves out the title, description and comments.
  Use the × to remove the link. Filtering the issue out also clears it.
- **Mark Current** pins the stage to that row in **Running sessions**. You
  can mark a different stage or clear the pin with ×. Browsing and copying
  never move it. Two sessions on the same task can have different marks.
  A mark survives detaching and reopening the app until the session ends.
  Before starting, **Mark for Next Session** applies to that launch only.

**Open Markdown...** shows a local `.md` file in the same panel. For
example, open a plan your agent wrote and read its headings, lists, tables
and code blocks beside the terminal. **Back to Prompts** returns to your
edits. Click the filename to read it again. Use the refresh button to
reread changes from disk, or the × to close the file. Each session
remembers its selection until you quit. The app never edits the file
or adds it to prompts. Choose a regular UTF-8 file you own, up to 64 KiB,
not a link.

For a plan that spans repositories, switch to another repository or
session and use **Workflow → Recent** to reopen it there. The menu shows
filenames and folders, newest first. It remembers the last 10 paths across
app launches, not the file contents. **Clear Recent Markdown** forgets
the list without closing or deleting any files.

To customize examples, put plain UTF-8 files you own (up to 32 KiB each,
not links) in `~/Library/Application Support/Agent Workspace/Workflows/`:
`investigate.md`, `architecture.md`, `plan.md`, `implement.md`, `verify.md`
or `code-review.md`. Reopen **Workflow** to reload. No YAML is needed.

Earlier runs are stored in `Workflow Runs/<task-id>/` under the same support
directory. Open saved Markdown files with **Open Markdown...**.

## Review local changes

Open **Review** to see files on the left, one continuous diff in the middle
and your running session on the right. Drag the divider to resize the
session, double-click it to reset, or hide the pane for more reading space.
**Back to Terminal** restores the terminal layout and any open Workflow panel.
Without a session, Review uses the task’s selected checkout or saved worktree.

Review shows **uncommitted work** in each checkout. It refreshes while
active and when you return. Press **Command-R** to refresh immediately.
After a commit, the committed edits disappear. Any remaining edits stay
visible, and new edits use the updated index and HEAD. You can work on
any branch, before the first commit, or with a detached HEAD.

| File group | What you see |
| --- | --- |
| Unstaged | Edits on disk since the last stage, like `git diff` |
| Staged | Edits in the index since HEAD, like `git diff --cached` |
| Untracked | New, non-ignored files outside the index |

A partially staged file appears in both relevant groups. Filter by path
or repository name, or use the filter menu to show just **Unstaged**.
Click a file to jump to it, or press **Option-Command-Up/Down**. Click its
header to collapse it. Use the arrows in a file header for full context,
**Option-Z** to toggle line wrapping, and **Command-F** to search the displayed code.

### Work through a large review

- Check **Viewed** in a file header to collapse that change. Uncheck it
  to reopen it, or click the filename to take another look while keeping
  the checkmark. You can also right-click a file in the sidebar.
- Press **Shift-Command-Return** to mark the current change viewed and
  jump to the next unviewed one. It wraps around to earlier changes you
  skipped. On a checked file, the shortcut just moves on.
- Turn on **Hide viewed** to keep only the remaining changes in the sidebar
  and diff. The progress bar follows your path and status filters. Staged
  and unstaged changes to the same file count separately.

Review remembers checkmarks for the same session and checkout until you
quit. If either side of a diff changes, it reappears unchecked on refresh.
These marks stay local to Agent Workspace.

### Ask about a selection

1. Click a line, drag over several lines or Shift-click to extend the range.
2. In an attached Codex or GitHub Copilot session, choose **Add to Chat**
   or press **Command-L**. The app pastes the selected paths and line
   ranges at the agent’s cursor and focuses the same terminal. For example,
   you can follow `[Sources/Editor.swift:42-46 (working tree)]` with
   “What happens here if the file disappears?” Check that your agent is
   at its prompt before inserting. The app never presses Return for you.
3. To copy the code too, use **Command-C** or the copy button. Removed
   lines reference the original path and line numbers. Mixed selections
   include both ranges and the diff signs. Shell sessions and reviews
   without an attached agent offer copy only.

Use the folder-plus button beside **Files changed** to include more
repositories or saved worktrees. The session stays in its own checkout.
References include the repository and branch, with full paths for
duplicate names. The × next to an added repository removes it from Review.
These choices stay with the session until you quit.

Review reads local files without fetching or changing Git. It compares
raw bytes and executable bits, honors repository ignores, and excludes
global filters and ignores. Conflicts, hidden index flags, submodules,
links, binary data and size limits can prevent previews. See
[technical limits](docs/architecture.md#review-and-local-handoff).
Earlier review notes and drafts stay untouched under
`~/Library/Application Support/Agent Workspace/Reviews-v1/`.

## Use the same pane in another terminal

When the terminal is narrow, open the **…** menu in its status bar to find
both actions.

**Open in Ghostty** opens a new instance of the optional macOS app. Or use
**Copy Attach Command** and paste it in a shell with tmux on PATH. Both
clients can type into the same pane; neither evicts the other. Control-B
then `d` detaches that client. Clients can affect the shared pane size.

Discovery uses the current user's tmux directory under `/tmp` or
`TMUX_TMPDIR`. If you customize `TMUX_TMPDIR`, use the same short absolute
path on relaunch and in the shell running a copied command. A socket file
alone does not establish ownership or liveness.

**M1 sessions are unmarked** and are deliberately not imported. Use your
saved command, or look for the original `aw-` label in the `tmux-<numeric
user ID>` directory under that root. After identifying your own label,
substitute it for `aw-UUID` below:

```sh
tmux -N -L aw-UUID list-sessions
tmux -N -L aw-UUID attach-session -t '=workspace'
```

## Verification

`make test` runs Swift Testing with disposable Git repositories, synthetic
Jira responses, a GitHub CLI stand-in, an isolated credential store and
real PTY I/O. With tmux on PATH it also runs removal, session, switching,
exit and restart tests on private sockets. Workflow tests use temporary
libraries, Markdown files, run records and a private pasteboard.
Activity tests use synthetic hook inputs. Review tests exercise local
Git changes, live refresh, file navigation, selection and prompt
insertion with local stand-ins for both agents. The tests run without
live accounts, network access to issue trackers or UI automation permissions.
See [Review and local handoff](docs/architecture.md#review-and-local-handoff),
[M6 provider research, visible app checks and limits](.agent/m6-design.md),
[M5 design and verification](.agent/m5-design.md),
[M4 design and verification](.agent/m4-design.md),
[M3 verification](.agent/m3-design.md), [M2 verification](.agent/m2-design.md)
and [M1 investigation](.agent/investigation.md) for the checks performed.

Remaining manual checks on your Mac:

- With an authorized GitHub CLI login, select a checkout with a known
  GitHub.com origin. Compare issue numbers, titles, descriptions and
  additional pages with the web UI, then switch repositories.
- With authorization, connect in the app and compare assignments, a known
  issue's field ID, inline criteria and multiple comment pages with Jira.
  Quit, reopen, refresh and verify that **Disconnect and Forget** leaves no
  connection after relaunch. Never paste credentials into diagnostic output.
- Pick a disposable checkout with the native panel, check macOS permission
  handling and try your own login shell setup. With authorization, compare
  the project and component choices against a known issue.
- Try Review’s file list, keyboard navigation and VoiceOver on your display.
  In a signed-in agent, select harmless lines and check the inserted
  reference at the prompt before submitting a question.
- Try different workflow marks on two running sessions for the same task.
  Check your keyboard layout, dead keys/IME, trackpad,
  Option-drag and real Command-C/V between native fields and apps, including
  a harmless multiline paste.
- With authorization, compare plain and observed launches in each signed-in
  CLI in a disposable directory. Check existing hooks, editing, Shift-Return,
  a harmless request, cancellation and an approval **decline**. Compare
  actual reports with the CLI while attached and detached. Real CLI setup
  was probed, but signed-in hook delivery and approvals weren't exercised.

[Product vision](docs/product-vision.md) · [Architecture and limitations](docs/architecture.md) · [Roadmap](docs/roadmap.md)
