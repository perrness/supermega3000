# Agent Workspace

A native macOS workspace for an interactive shell, OpenAI Codex CLI or GitHub
Copilot CLI. Multiple independent sessions run in tmux, with one terminal
visible at a time. **M6** adds [optional activity reports](#observe-an-agent-optional)
and [independent file checks](#check-workflow-results). You can still use
any folder without observation, a workflow, Git or Jira.

## Build and run

Use macOS 14 or later, Swift 6 with Apple's Command Line Tools or Xcode, and a
recent tmux (3.3 or later recommended). If needed, install the developer tools
with `xcode-select --install` and tmux with `brew install tmux`. Use a login
shell that accepts `-il` and `-ilc`, such as zsh, bash or fish.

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
in your normal shell. Neither CLI is required for **Shell**. If a tool is
missing, put its executable on the login shell's PATH, not just behind an
alias. Finder's PATH can differ from your terminal's.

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
4. **Assigned to me** includes all visible assignments, including done issues.
   Search by key or summary and filter by status locally. Use **Refresh Issues**
   beside the site to reload from Jira. This is separate from **Refresh Sessions**.
   Select an issue to read the description, criteria and newest visible
   comments; **Load Older Comments** pages back. Use **Issue Details** while
   working in a session. The app never sends issue text to a shell or agent.
   You can explicitly preview and copy an excerpt in a workflow.

From **Jira Account**, choose **Disconnect and Forget** to clear the local
connection and issue data without stopping sessions. This does not revoke the token at
Atlassian. Disconnect and reconnect to change the account, token or criteria
field. Local repository mappings, worktrees and workflow runs are managed separately.
On expiry, use a new approved token. For access errors, check scopes and site
permissions; for rate limits, wait the indicated interval before refreshing.
If Keychain access fails, unlock the login keychain and retry. If needed,
quit and remove only `local.agentworkspace.app.jira-cloud.v1` for this
connection in Keychain Access. A failed disconnect isn't a confirmed deletion.

There is no offline issue cache. **Other Jira sessions** lists live sessions
by program and short ID when issues are filtered out, reassigned, inaccessible
or offline, including after relaunch or disconnect. Select the session, not
**Start**, to return to the existing process. Refresh issues when access returns.

## Use a Git workspace (optional)

Use a recent `/usr/bin/git` from Apple's developer tools and a **trusted,
non-bare main checkout** with its own `.git` directory. A linked worktree
has separate files, index and branch, but shares repository history and
refs. It is not a sandbox.

1. Select a task and open **Git Workspace...**. Use **Choose Repository...**
   to inspect a checkout, or **Inspect Suggestion** for a mapped Jira issue.
   A suggestion alone doesn't run Git. You can always override it.
2. For Jira, pick a project or component under **Scope** and use **Save
   Mapping**, **Replace Mapping** or **Forget Mapping**. A single distinct
   component match wins over the project default. If components disagree,
   there is no match, or inspection finds a stale path, choose explicitly.
   **All Saved Mappings** also lets you forget mappings without Jira.
3. Select a **Local base** and check the commit, new branch and destination.
   **Create Worktree** uses that committed snapshot, not the staged or
   unstaged files in your original checkout. It doesn't switch your branch,
   fetch, pull or start a program. Names such as `aw/local-01` and
   `aw/jira-<digest suffix>` don't contain issue text. When a retained name
   is taken, review the numbered alternative before creating it.
4. Click **Start** to launch in the worktree. Select the task again to
   start another session, or a session row to resume that exact process.
   Command-O overrides the launch folder for just this task in this app
   run; **Use Workspace** switches back. Neither choice moves a live shell.

The local catalog (`workspaces-v1.json`) and `Worktrees/` live under
`~/Library/Application Support/Agent Workspace/`. Each task can have one
managed worktree. It survives shell exit, Stop, quit, changes to mappings
and Jira disconnect. **Other Jira workspaces** keeps saved checkouts
accessible when their issues aren't visible, even with no running session.

### Inspect, recover or remove

**Refresh Status** in **Git Workspace...** checks the actual branch, changes
and whether its tip is reachable from the **current local base branch**.
Clean does not mean merged. A squash or cherry-pick need not preserve
ancestry. The app never merges, pushes or deletes branches.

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
use a manual folder or resume an existing session.

## Start, switch and return

1. Select a task such as **LOCAL-01** or an assigned issue. Click the folder path (Command-O),
   choose a trusted folder and select **Shell**, **Codex** or **GitHub
   Copilot**. Click **Start** or press Command-Return. The CLI controls its
   own prompts and permissions.
2. Select **LOCAL-02** to start another session. Selecting a task opens the
   launch controls; it never launches or kills a process. Each session gets
   its own row under its task, with a short ID and connection state.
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

Freeform is the default. **Workflow** opens an inspector beside the terminal.
Hide it at any time. **Start Run** creates a workflow for the selected task;
**Start** launches a program. Neither does the other's job.

1. Select a task, open **Workflow** and expand a filename to inspect its
   stages. Choose **Start Run** for investigation only, implement/verify,
   architecture and design review, or **Investigate, plan, implement and verify**.
2. In **Prompt**, review the goal, required results, criteria and exact
   draft. Edit it or add task context. Accepted inputs are quoted as
   untrusted data. **Add Jira Excerpt** shows a separate, temporary suffix
   for a visible issue. Check both parts before copying.
3. Select an existing session or explicitly start one. Session, model and
   effort preferences are advice, not CLI settings. **Copy Prompt** copies
   the preview only. Paste and submit it yourself **in the intended CLI**,
   not at a shell prompt where a paste could run commands. The CLI still
   controls its own repository instructions and permissions.
4. In **Results**, paste each actual Markdown result or use **Import .md...**.
   Import reads a copy; it appends if you already wrote something. Edit the
   drafts, then **Submit for Review** to preserve that version. The app
   doesn't extract results from terminal output or discover files to submit.
5. To reject a plan, enter feedback and choose **Request Changes**. The new
   prompt includes the rejected text and feedback. Bring back the revised
   plan and use **History** to compare versions. **Approve** applies only to
   this version and its inputs. Separately choose **Advance** to accept it
   for implementation, or **Finish** on the last stage. You judge the criteria.
6. **Revise** starts an unapproved copy; **Retry Stage** starts with empty
   results. **History → Reopen...** returns to an earlier stage and retires
   all later decisions. Previous attempts remain readable. No copy, file,
   CLI response or process exit advances a run.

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

Return to the task and open **Workflow** to resume, even without a process
or checkout. If Jira is unavailable, use **Other Jira sessions**, **Other
Jira workspaces** or, for runs without a saved worktree, **Other Jira workflows**.
Choose a folder explicitly before starting offline without a worktree.

**More → Show Saved Runs** opens `Workflow Runs/<task-id>/` under the same
app support directory. Drafts, feedback and results are saved locally in
plain text. Don't enter secrets. The temporary Jira selection isn't saved;
anything you type, paste or import into a saved editor **is**. A copied
excerpt can remain on the system clipboard.

Don't edit the saved JSON or reviewed Markdown in place. For a missing or
changed result, restore its exact bytes and **Reload**, or explicitly retry
or reopen that stage. For a save conflict, copy your unsaved work somewhere
safe before discarding or reloading. Preserve a damaged folder for recovery.

## Use the same pane in another terminal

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
Jira responses, an isolated credential store and real PTY I/O. With tmux on
PATH it also runs removal, session, switching, exit and restart tests on
private sockets. Workflow tests use temporary libraries, Markdown files,
run records and a private pasteboard. Activity tests use synthetic hook
inputs, not authenticated conversations. No account, network access to Jira or
UI automation permissions are required. See [M6 provider research, visible app checks and limits](.agent/m6-design.md),
[M5 design and verification](.agent/m5-design.md),
[M4 design and verification](.agent/m4-design.md),
[M3 verification](.agent/m3-design.md), [M2 verification](.agent/m2-design.md)
and [M1 investigation](.agent/investigation.md) for the checks performed.

Remaining manual checks on your Mac:

- With authorization, connect in the app and compare assignments, a known
  issue's field ID, inline criteria and multiple comment pages with Jira.
  Quit, reopen, refresh and verify that **Disconnect and Forget** leaves no
  connection after relaunch. Never paste credentials into diagnostic output.
- Pick a disposable checkout with the native panel, check macOS permission
  handling and try your own login shell setup. With authorization, compare
  the project and component choices against a known issue.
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
