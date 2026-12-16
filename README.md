# Agent Workspace

A native macOS workspace for an interactive shell, OpenAI Codex CLI or
GitHub Copilot CLI. Pick a repository once, then start a session on its
current branch, switch branches, create a branch, or use a sibling worktree. Active Jira assignments
and the repository’s open GitHub issues share the sidebar. Multiple
independent sessions run in tmux with one terminal visible at a time.

[Agent activity](#observe-an-agent-optional),
[workflows](#use-a-workflow-optional) and
[local review and PR preparation](#review-changes-and-prepare-a-pr-optional)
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
builds it. Quit the previous instance before rebuilding. `swift run AgentWorkspace`
is also available for development without wrapping the executable in an app.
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

## Choose a repository

Press **Command-O** or use the folder button at the top of the sidebar.
Choose the root of a trusted main Git checkout with its own `.git` directory.
Use the **Repository** menu to switch between checkouts. The app remembers
your last explicit selection across launches. Selecting a repo or issue
never starts an agent or changes a branch.

- **New Session** (Command-N) opens launch controls for the main checkout
  without an issue. You can also select a Jira assignment, GitHub issue or
  local task. Choose a program and press **Command-Return** to start.
- Each session, workflow, review draft and worktree belongs to a specific local
  checkout and task. Two clones have separate histories even for the same
  issue. Changing repos keeps the selected Jira issue and loads its work
  for the new checkout. GitHub issues follow the selected repo.
- **Running sessions** appears just below the repository picker whenever
  a session is open. It lists attached and detached sessions across all
  repositories. Select a row to resume the process in its original repository.
  Switching repos detaches the display and leaves the previous pane running.
- **No Repository** lets you browse Jira, open older unscoped workflows
  and reviews, and resume previous sessions. New launches require a repo.
  A legacy pane can restart only if its original folder identifies a main
  checkout or a saved worktree. Otherwise start a new session separately.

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
field. Local mappings, worktrees, workflow runs and review drafts are managed separately.
On expiry, use a new approved token. For access errors, check scopes and site
permissions; for rate limits, wait the indicated interval before refreshing.
If Keychain access fails, unlock the login keychain and retry. If needed,
quit and remove only `local.agentworkspace.app.jira-cloud.v1` for this
connection in Keychain Access. A failed disconnect isn't a confirmed deletion.

There is no offline issue cache. **Running sessions** lists live sessions
by program and short ID when issues are filtered out, reassigned, inaccessible
or offline, including after relaunch or disconnect. Select the session, not
**Start**, to return to the existing process. Refresh issues when access returns.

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
**Switch now**. Review still compares against local `main`.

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
3. Select a **session row** to switch to that running process. **Detach**
   disconnects just the app; **Resume** reconnects. Switching, closing the
   window, quitting and losing the display leave the pane running.
4. Reopen the app and select a discovered session to return to it. Use
   **Refresh Sessions** (Command-R) to reconcile external changes. The app
   also checks when it becomes active and when a client exits. It never
   relaunches an exited shell or agent.

**Stop** ends only the selected session, for *all* connected terminals.
**Restart** checks the original folder, shell and tools first, then ends that
session and starts a fresh process with a new ID. It does not resume a CLI
conversation. Both actions require confirmation. If a folder or CLI has gone
away you can still attach to a running session with tmux. Detached processes
use resources until they exit or are stopped. Sessions do not survive reboot.

Local tmux sessions don't need **Local Network** access. macOS can show
the prompt under Agent Workspace's name if a shell script, CLI or one of
its tools contacts a device on your network. You can deny it for local work.

Scroll with the wheel or trackpad; press `q` to leave tmux copy mode.
Option-drag selects text for Command-C. Command-V uses xterm's paste handling.
Control-C goes to the process. Shift-Return sends Control-J in agent launch
modes. Control-B is the tmux prefix; press it twice to send it through.

## Observe an agent (optional)

Choose **Codex** or **GitHub Copilot**, check **Observe activity**, then
**Start**. This applies to one launch. Shell and earlier sessions are
unchanged. The sidebar shows connection and activity separately. A detached
agent can still be working. Hover over a report or open **Activity Details**
in the selected workspace for the source, time and limitations.

| CLI | What to expect |
| --- | --- |
| Codex | Adds background command hooks for this invocation and runs without the shared daemon. Review the commands in `/hooks` under your normal trust policy. If the initial session start was skipped, a new observed launch may be necessary. **Working** means a main-turn model request started. A request ending, failing or being cancelled isn't a turn result. **Permission check** may not require an answer. |
| GitHub Copilot | Loads a local hook plugin for this invocation only. **Prompt submitted** can mean queued. **Permission requested** and **Input requested** are notifications, not proof a prompt is still open. Reports are session-wide; these hooks don't identify a turn. |

**Turn stop reported** means inspect the CLI and the work. Other hooks can
continue a turn. No report proves success. The app never answers a prompt.
Reports expire to **Unknown** after 90 seconds. After reopening the app or
losing observation, wait for fresh evidence. Resume only reconnects tmux;
it doesn't replay events or resume a provider conversation.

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

Hooks can receive sensitive prompts, tool inputs and replies. The local
helper discards the content; it keeps only status, times, app identity and
hashed provider identifiers with limited ordering data under
`~/Library/Application Support/Agent Workspace/Activity-v1/`. Copilot's
generated plugin also lives there. The app doesn't edit your CLI or project
configuration, grant trust, inspect the terminal or send workflow prompts.

## Use a workflow (optional)

Freeform is the default. **Workflow** opens a panel beside the terminal.
Drag the divider to adjust its width, or click **Workflow** again to hide it.
**Review** uses the whole window without disconnecting the terminal.

**Start Run** creates a workflow for the selected task. **Start** launches
a program. A single workflow run can span several agent sessions.

### Same chat or a fresh agent?

For **Investigate, plan, implement and verify**, try keeping one conversation
through implementation and starting a fresh agent in the same checkout for
verification. Pick the same task and run when switching sessions.

- **Already investigated in this conversation?** Choose **Chat only** on the
  investigation stage, then **Continue in Same Chat**. You can skip copying
  the investigation prompt entirely. The plan prompt asks the agent to use
  the investigation above. The app records that choice without saving the
  answer or requiring `investigation.md`. Stay in that conversation for
  stages that need the investigation.
- **Want to keep a file?** Leave **Save Markdown** selected. After review,
  the next prompt includes the accepted text. If the same agent already has
  it, turn off **Include investigation.md in prompt**. Turn it back on for
  a fresh conversation. This leaves the saved investigation intact.
- **Switching agents?** The new chat gets only the prompt you paste. Include
  any task details missing from the saved results. If an earlier result was
  chat only, you can add that context yourself or use **History → Reopen…**
  to save it and redo the later stages.

Chat only is available for intermediate stages without an approval requirement
while their results are empty. The plan still needs explicit approval. The
app keeps approved inputs in the next prompt and leaves your edits to quoted
excerpts alone.

### Run a stage

1. Select a task, open **Workflow** and expand a filename to inspect its
   stages. Choose **Start Run** for investigation only, implement/verify,
   architecture and design review, or **Investigate, plan, implement and verify**.
2. In **Prompt**, review the goal, required results, criteria and draft.
   Add the goal and constraints specific to your task. Expand **File
   instructions included on copy** to see exactly where the agent is asked
   to save each result. For a visible GitHub or Jira issue, **Add Link to Issue**
   previews the URL below the draft. **Copy Prompt** appends that line once.
   The title, description, criteria and comments stay out of the prompt.
   Use the × beside the link to remove it. Filtering the issue out also
   clears the link.
3. Choose a session. The app displays session, model and effort suggestions
   and leaves your CLI settings alone. **Copy Prompt** copies the preview,
   including the result instructions. Paste and submit it yourself **in the
   intended CLI**. Pasting into a shell could run commands.
4. For **Chat only**, read the response and choose **Continue in Same Chat**.
   For **Save Markdown**, open **Results**. When the agent writes a file
   such as `investigation.md`, its text appears here as a draft. Wait for the
   agent to finish, review the text, then choose **Submit for Review**. If the
   CLI needs permission to write outside the checkout, review the exact path
   in its request. You can also paste Markdown or use **Import .md...**.
   Import appends to an existing draft.
5. To reject a plan, enter feedback and choose **Request Changes**. The new
   prompt includes the rejected text and feedback. Bring back the revised
   plan and use **History** to compare versions. **Approve** applies only to
   this version and its inputs. Separately choose **Advance** to accept it
   for implementation, or **Finish** on the last stage. You judge the criteria.
6. **Revise** starts an unapproved copy; **Retry Stage** starts with empty
   results. **History → Reopen...** returns to an earlier stage and retires
   all later decisions. Previous attempts remain readable. No copy, file,
   CLI response or process exit advances a run.

### Find your Markdown

**Results → Show Folder** opens the current attempt's working folder in
Finder. Each stage, retry and revision gets its own folder under
`~/Library/Application Support/Agent Workspace/Workflow Runs/<task-id>/<run-id>/`.
The files stay outside your repository. You can leave the workflow and
return to it after the CLI finishes.

While editing a Markdown stage, the app checks the expected filenames every
two seconds. **Check Results** reads them immediately. The app keeps drafts
you edit or reopen. If the working file and draft differ, **Use File…**
lets you replace your draft. **Submit for Review** always saves the text in
the editor. For a manual result it creates the named file if absent. It
preserves any existing working file and makes a separate checked copy for
the workflow. Later edits to working files leave reviewed versions intact.

### Check workflow results

In **Workflow → Results**, choose **Check Results**, with or without an
agent. Confirm the task, run and stage attempt in the report. It saves any
pending drafts, rechecks the saved revision, accepted inputs and approval
fingerprints, and compares each submitted file with its saved SHA-256.
You'll see missing, changed and unreadable files separately from drafts
and matching files. A draft isn't a submission.

The report is temporary. Edits, decisions, revisits and detected file
changes invalidate it. Restore exact bytes and check again, or explicitly
retry or reopen the affected stage. **Check Results** never links a turn to
a run, runs tests, evaluates criteria, approves or advances. Even matching
bytes don't prove correctness. You still review the work, **Approve** when
required and separately **Advance** or **Finish**.

### Customize and recover

Use **Show Files** to open `~/Library/Application Support/Agent Workspace/Workflows/`.
Edit the YAML and Markdown in your preferred editor, then **Reload**. The app
installs examples on first use. **More → Install Missing Examples** restores
absent files without replacing edits. It never discovers workflows in a checkout.
Existing runs keep their original instructions. Use **New Run...** for changed
files; **Switch Run** returns to other runs for this task.

Start with [structured.yaml](Sources/AgentWorkspace/Resources/Workflows/structured.yaml)
and the [format example](.agent/m5-design.md#proposed-experience-and-format).
Use lowercase names such as `my-workflow.yaml` and `plan.md` in one folder.
Inputs name unique outputs of earlier stages. Write `approval: true` or
`false` and `session: choice`, `reuse` or `new`. Keep `!`, `&` and `*` in
Markdown, not YAML. Use plain UTF-8 files you own, not links. Definitions
and templates are limited to 32 KiB each; each result to 64 KiB.

Return to the repository and task and open **Workflow** to resume, even
without a process. If an issue is unavailable, use **Running sessions**,
**Other worktrees** or **Saved tasks**. Use **No Repository** for runs
saved before repository-specific identities.

**More → Show Saved Runs** opens `Workflow Runs/<task-id>/` under the same
app support directory. Drafts, feedback and results are saved locally in
plain text. Don't enter secrets. The temporary issue link isn't saved.
Anything you type, paste or import into a saved editor **is**. A copied
link can remain on the system clipboard.

Don't edit the saved JSON or reviewed Markdown in place. For a missing or
changed result, restore its exact bytes and **Reload**, or explicitly retry
or reopen that stage. For a save conflict, copy your unsaved work somewhere
safe before discarding or reloading. Preserve a damaged folder for recovery.

## Review changes and prepare a PR (optional)

Open **Review** in a session. The window switches to the file list and diff,
reading the session's actual branch or detached HEAD against **local `main`**
each time. No checkout or base selection is needed. Without a session, Review
uses the task's selected checkout or saved worktree. It never changes Git,
fetches or publishes anything. A hosted PR can differ.

If the work spans repositories, use **Add Repository** in the file sidebar.
Pick a known checkout or saved worktree, or use **Choose Folders...** to
add several trusted repositories at once. Each shows its own current branch
against its own local `main`, plus local edits, regardless of branch name
or who made the changes. The **×** beside a repository removes it from
Review only. The session checkout stays first. Your selections survive
trips back to the terminal for that session until you quit the app.
Tests, criteria and PR text stay with the original checkout.

1. **Changes** opens the first file automatically. **Committed** compares
   the merge base with `main` to HEAD, like `git diff main...HEAD`.
   Local work is separate: **Staged** compares HEAD to the index,
   **Unstaged** the index to disk, and **Untracked** shows other non-ignored
   files. A path can appear more than once. Use the info buttons to check
   the checkout, revisions, file paths and modes.
2. **Filter files** by repository name or path, or use Option-Command-Up/Down
   to step through matches. The number columns show old and new lines. Jump between
   hunks with the up/down buttons or turn on **Full context**. Use
   **Command-F** to find code in the displayed lines. Select a
   line, Shift-click to extend the range, then press **Command-C** or
   **Copy for Agent**. The clipboard includes the relative path, line
   range and code. With multiple repositories it also includes the checkout
   name (full path for duplicate names) and branch. Mixed changes include
   both ranges and the `+`/`-` signs.
   Choose **Back to Terminal** and paste into the intended agent yourself,
   not a shell. Nothing is submitted automatically.
3. **Tests → Import XML...** reads one local, owned, non-linked JUnit XML
   file. For example, in a trusted Swift Testing package where `swift test
   --help` lists `--xunit-output`, add `--xunit-output` and a fresh `.xml`
   path outside the checkout to your usual test command. Run it yourself.
   Inspect the suites, reported timings, case names, counts, failures,
   errors and skips. Import time isn't run time. Even a file with **no
   failures reported** may be filtered, forged or from a different tree.
   Record commands, tested revisions, local edits and manual checks in
   **Manual verification notes**, not as parsed results.
4. **Criteria** shows mapped Jira lines separately from the description.
   **Add Local Criterion** works offline. Use **Choose Saved Version** to
   inspect a run's active attempts, approval, inputs, plan, verification
   and stage criteria. Retired attempts remain in **Workflow → History**.
   Each criterion starts **Unverified**. Enter evidence or a remaining
   check, then use **Assess**. Only you decide. This never approves or
   advances a workflow.
5. **PR Draft** starts with a blank title and a neutral Markdown outline.
   Check the local-only work and evidence gaps beside it. Edit the text,
   choose **Preview PR Text**, then explicitly **Copy Title** or **Copy
   Description**. Only the chosen text is copied, not the warnings, issue
   details, notes or diff. Check for secrets and paste it yourself in the
   intended PR form, **not a shell**. This is not a draft PR on a host.

### Freshness, limits and recovery

- Review checks the comparison and selected sources periodically while
  active, and again before assessment, PR preview and PR copy. A change can
  happen between reads. **Refresh** (Command-R) rereads the current branch,
  local `main` and working files in each included checkout. It doesn't run
  tests. A missing or stale repository doesn't block the others. For a stale
  report, reimport or **Clear Report**. For a changed saved run, refresh
  and reselect it or choose **Continue Without Workflow**. These actions
  don't delete source files. Incomplete reads or stale selected evidence
  block assessment and PR copy, not editing.
- Returning to Review restores your text for the same checkout and branch.
  It does **not** restore an active decision, report, workflow
  selection or preview. Earlier notes remain visible. Changing a criterion
  or its note resets that assessment; changing manual verification notes
  retires current assessments.
- Use a recent `/usr/bin/git` supporting `--no-lazy-fetch`. Review needs a
  committed HEAD and a unique best common ancestor with a local `main`.
  It refuses redirected storage, config includes and external filters.
  Disk comparisons use raw bytes and executable bits, not clean filters.
  Repository ignores apply, not global excludes. Conflicts, hidden index
  entries, submodule contents and unsafe or oversized reads are called out.
  Symlinks aren't followed. Binary and oversized text previews are omitted.
- XML support is a **subset**: plain UTF-8, up to 1 MiB, a `testsuite`
  or flat `testsuites`, named `testcase` entries and at most one `failure`,
  `error` or `skipped` per case. No DTDs, external entities or retry
  extensions. Counts come from observed cases, not log text. Missing suite
  test counts or inconsistent totals are partial evidence. See
  [technical limits](docs/architecture.md#review-and-local-handoff).
- Edits, comparison details and assessment fingerprints are saved in
  plaintext under `~/Library/Application Support/Agent Workspace/Reviews-v1/`.
  Don't enter secrets. **Recover Saved Text** works without reading a
  missing checkout. **Saved tasks** keeps review-only tasks reachable
  offline. **Reset Draft...** clears the title and restores the outline,
  keeping criteria and notes. If a save fails, preserve unsaved text before
  retrying, discarding unsaved edits or quitting without saving. Don't edit
  the JSON in place.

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
Jira responses, a GitHub CLI stand-in, an isolated credential store and real PTY I/O. With tmux on
PATH it also runs removal, session, switching, exit and restart tests on
private sockets. Workflow tests use temporary libraries, Markdown files,
run records and a private pasteboard. Activity tests use synthetic hook
inputs, not authenticated conversations. Review tests use real local Git
comparisons, Swift Testing XML samples, malformed reports and competing saves.
No live accounts, network access to issue trackers or UI automation permissions are required.
See [M7 research and isolated app verification](.agent/m7-design.md),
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
- Try Review's file list and XML panel, keyboard navigation and VoiceOver
  on your display. Compare a report with the actual command and its filters.
  Use harmless draft text to check a cross-app clipboard handoff.
- Try **Show Files**, your preferred editor, the Markdown file picker and
  macOS privacy prompts. Check your keyboard layout, dead keys/IME, trackpad,
  Option-drag and real Command-C/V between native fields and apps, including
  a harmless multiline paste.
- With authorization, compare plain and observed launches in each signed-in
  CLI in a disposable directory. Check existing hooks, editing, Shift-Return,
  a harmless request, cancellation and an approval **decline**. Compare
  actual reports with the CLI while attached and detached. Real CLI setup
  was probed, but signed-in hook delivery and approvals weren't exercised.

[Product vision](docs/product-vision.md) · [Architecture and limitations](docs/architecture.md) · [Roadmap](docs/roadmap.md)
