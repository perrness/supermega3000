# supermega3000

<img src="docs/app-icon.png" alt="supermega3000 app icon" width="96">

supermega3000 is a native macOS workspace for opening terminals by repository
or issue. Run Codex, Copilot, tests, or any shell command in Ghostty-powered
tabs. tmux keeps your shells alive when you close the app.

- Split the workspace into [up to four sessions](#split-the-terminal).
- Bring GitHub issues, Jira assignments, and [pull requests](#track-your-pull-requests)
  into the workspace when you need them.
- [Review local changes](#review-local-changes), browse your [skill library](#browse-the-library),
  and follow the [workflow guide](docs/README.md) to run checks and review evidence.

## Install

Use macOS 14 or later on Apple silicon or Intel. Install tmux with
`brew install tmux`. Choose a version on the
[GitHub Releases page](https://github.com/perrness/supermega3000/releases)
and set `version` below to its numeric version. The commands download the ZIP
and matching signature into a new folder and verify them before opening the
folder in Finder. Run `xcode-select --install` first if `swift` is unavailable.

```sh
(
  set -eu
  version=0.10.0
  download=$(mktemp -d "${TMPDIR:-/tmp}/agent-workspace-install.XXXXXX")
  asset="supermega3000-$version-macOS.zip"
  base="https://github.com/perrness/supermega3000/releases/download/v$version"
  for name in "$asset" "$asset.sig"; do
    curl -q --fail --silent --show-error --location --proto '=https' --proto-redir '=https' \
      --output "$download/$name" "$base/$name"
  done
  swift - "$download/$asset" <<'SWIFT'
import CryptoKit
import Foundation

do {
    let archive = URL(fileURLWithPath: CommandLine.arguments[1])
    let zip = try Data(contentsOf: archive)
    let detached = try String(contentsOf: archive.appendingPathExtension("sig"), encoding: .ascii)
        .trimmingCharacters(in: .newlines)
    let key = try Curve25519.Signing.PublicKey(
        rawRepresentation: Data(base64Encoded: "OWjdpQp2CAO6MmFtzM4H05nBLjdoUL7g2t28I2IsYqI=")!)
    guard let signature = Data(base64Encoded: detached), key.isValidSignature(signature, for: zip) else {
        print("Signature verification failed. Discard this download.")
        exit(1)
    }
    print("Update archive signature is valid.")
} catch {
    print("Could not verify the downloaded archive.")
    exit(1)
}
SWIFT
  open "$download"
)
```

After verification succeeds, unpack the ZIP and move **supermega3000.app**
to `~/Applications`. Keep the bundle name so the updater can find it.
The releases use ad hoc macOS signatures. If macOS blocks the first launch,
open **System Settings → Privacy & Security** and use **Open Anyway** for the
verified app.

Release builds with the HTTPS updater check for updates anonymously on launch
and every six hours. The updater in v0.10.0 and earlier uses the GitHub CLI and
its stored login. Use the install steps above to replace an older copy directly.
The session sidebar shows the running app's version at the bottom.
**Update Available** appears above it and opens the release notes.
You can also use **supermega3000 → Check for Updates…**. Choose **Later** to
keep working or **Install and Restart** to download and verify the latest
stable release. Install checks GitHub again, so a newer release can replace
the version shown when you opened the sheet. The sheet tracks the download
and verification. After the app quits normally, an installer window shows
progress until the new version opens.
If workflow edits cannot be saved, you can choose **Keep Editing**.
Terminal shells continue running in tmux.
If a restart fails, the updater attempts to restore the previous app. Follow
its recovery message if it shows a previous copy in Finder. You can also repeat
the first-install steps with the previous release and replace the app while
it is closed.

## Build and run

Use macOS 14 or later, Swift 6.2 or later with Apple’s Command Line Tools or
Xcode, and recent tmux (3.3 or later recommended). If needed, install the
developer tools with `xcode-select --install` and tmux with `brew install tmux`.
Each tab runs an interactive login shell (`-il`).

From the directory containing `Package.swift`:

```sh
command -v tmux
make test
make run
```

`make run` builds and opens `.build/supermega3000.app`. `make app` only
builds it. Both use a local ad hoc signature and require no signing
certificate. Quit the previous instance before rebuilding.
`swift run AgentWorkspace` is also available for development without an app bundle.
The first build fetches the pinned [Yams](https://github.com/jpsim/Yams)
parser and [libghostty-spm](https://github.com/Lakr233/libghostty-spm),
a third-party Swift package that supplies a prebuilt Ghostty engine and its
Swift bindings. The app bundles the runtime resources. Ghostty.app is
optional and has separate preferences.

Use your existing [Codex](https://developers.openai.com/codex/cli/) and
[Copilot](https://github.com/github/copilot-cli) installations and sign-in.
Both are optional. Check `codex --version` or `copilot --version` in a
workspace tab. Your login shell sets up the path for agent commands.
For tmux, the app searches its inherited PATH, `~/.local/bin`,
`/opt/homebrew/bin` and `/usr/local/bin`.

### Verify the Swift toolchain

CI runs `make verify` in separate macOS jobs with standalone Command Line
Tools and Xcode 26.6. Use a fresh shell and a separate clean checkout for
each toolchain. Choose one `DEVELOPER_DIR` line and keep the same shell for
diagnostics and retries.

```sh
export DEVELOPER_DIR=/Library/Developer/CommandLineTools
# export DEVELOPER_DIR=/Applications/Xcode_26.6.app/Contents/Developer
unset SDKROOT
compiler=$(xcrun --find swift) &&
  SDKROOT=$(xcrun --sdk macosx --show-sdk-path) &&
  export SDKROOT PATH="$(dirname "$compiler"):$PATH" &&
  make verify
```

If a previously working checkout reports an SDK import error such as
`failed to build module 'AVFoundation'`, check `xcode-select -p`,
`swift --version` and `xcrun --show-sdk-path` in the same environment.
A stale debug module cache can produce this error even with a compatible SDK.
Stop any builds in this checkout, then move just that cache aside and retry
with the same toolchain.

```sh
debug=$(swift build --show-bin-path) &&
  backup=$(mktemp -d .build/sdk-backup.XXXXXXXX) &&
  mv "$debug/ModuleCache" "$backup/" &&
  make verify
```

If the error persists with a fresh cache, check that the compiler and SDK
belong to the selected developer tools. Avoid reusing a release build's cache.

### Publish a release

From the repository’s **Actions** tab, run **Release supermega3000** on
`main` and pick patch, minor or major. The first release is `v0.1.0`.
The workflow tests and packages the dispatch commit, writes notes from
changes since the previous release, and publishes the ZIP and detached
signature after both are complete.

To run the release checks and build the universal package locally, use:

```sh
make verify && make release VERSION=0.1.0
```

The ZIP is in `.build/macos-release/dist`. The workflow signs the published
ZIP in the protected `release` environment.

## Privacy

Sessions, checkout state, and optional agent activity records stay on your Mac.
Commands and agents you run use their own accounts, network access, and privacy
settings. The optional GitHub and Jira integrations contact their respective
services. Jira credentials are stored in macOS Keychain. Releases contact GitHub
for anonymous update checks and asset downloads.

## Contributing and license

See [Contributing](CONTRIBUTING.md) for local verification, pull requests, and
guidance on sharing logs. Report security issues privately through
[the security policy](SECURITY.md).

The project is [MIT licensed](LICENSE). See the [third-party notices](THIRD_PARTY_NOTICES.md)
for bundled dependencies.

## Choose a theme

Use **Themes** in the menu bar to pick
**Light**, **Dark**, **Christmas** or **GTA 6 Vibes**. **System** (the default)
follows macOS. The workspace and terminal update without restarting the
session, and the app remembers your choice across launches.

The startup intro and empty terminal panes display the supermega3000 wordmark
in your chosen theme. Click the intro or press Escape to skip it. With
**Reduce Motion** enabled, the app shows a brief still intro.

**Christmas** brings a winter cabin to the launch screen, a small Santa
by the launch controls or session status and light snowfall across the
workspace. **GTA 6 Vibes** pairs a sunset skyline with neon edges, moving
reflections and a bright cyan cursor. With **Reduce Motion** enabled
in macOS, snow and moving highlights disappear. The artwork and activity
indicators stay visible.

## Keep your Mac awake

Open **Keep Awake** (the cup in the toolbar) and choose **15 min**,
**30 min**, **1 hr**, **2 hr**, **4 hr** or **Until Quit**. The filled cup
shows the remaining time or **Until Quit**. Choose a duration again to
restart its countdown, or choose **Off** to stop early. Keep Awake applies
across the app and starts off each time you launch it.

Keep Awake prevents idle system sleep while active. Your display can
still sleep, the Mac can lock, and closing the lid or choosing Sleep
still works as usual.

## Choose a repository

Press **Command-O** or use the folder button at the top of the sidebar.
Type a repository name, path, or a few letters in order such as `sm3`
for `supermega3000`. Use the arrow keys to choose a result and press
Return. The app resumes the most recent main-checkout terminal for that
exact checkout or starts a shell there on the current branch.
It remembers your last explicit repository selection across launches.

The picker starts with recent repositories and searches one level inside
`~/repos` by default. Use **Search Folders** to add or remove parent
folders. Removing a search folder keeps your recent repositories.
Use **Browse…** to select a trusted main Git checkout with its own
`.git` directory without opening a terminal. Switching checkouts from the
**Repository** menu preserves the selected Jira issue and loads its work
for the new checkout. GitHub issues follow the selected repository.

- **New Session** (Command-N) opens a terminal in the main checkout.
- For an issue or task, select the row, then choose **Open Terminal**
  (Command-Return). Check the folder shown beside the button. A saved
  worktree for that task and checkout is reused by default.
- Type `codex` or `copilot` in the terminal. Use **+** or **Command-T** to
  open another tab in this session. See [agent activity](#observe-an-agent-optional)
  for hook trust and tracking settings.
- Each session and worktree belongs to a specific local
  checkout and task. Two clones have separate histories even for the same
  issue.
- **Running sessions** appears just below the repository picker whenever
  a session is open. It lists attached and detached sessions across all
  repositories. Each row shows the repository, the branch when Git can read
  it, and the GitHub number or Jira key when the issue is loaded. Hover over
  the repository for the full session path. **Refresh Sessions** (Command-R)
  updates branch names after external changes.
  Switching repos opens launch controls in an empty pane or replaces the
  selected display. The previous process keeps running.
- **No Repository** lets you browse Jira and resume previous sessions. New launches require a repo.
  A legacy pane can restart only if its original folder identifies a main
  checkout or a saved worktree. Otherwise start a new session separately.

## Hide issues

Right-click an issue and choose **Hide from Sidebar**. You can also hover
over the row and use the crossed-out eye or the **…** menu. To bring it
back, click **Hidden items** at the bottom of the sidebar and choose
**Restore**. This menu lists hidden issues from the loaded Jira and GitHub
results, even during a search, and hidden issues with a saved workflow or
worktree for the current checkout. Restoring one of those issues makes
its local work searchable with **⌘K**. To find older GitHub issues without
local work, you may need to **Load More Issues** first.

The app remembers hidden issues on this Mac across checkouts, refreshes
and restarts. Running sessions stay accessible.

To delete an issue's saved workflow, right-click the issue, choose
**Delete Saved Task...** and confirm **Move to Trash**. This moves the
task's local workflow folder, including its runs, drafts and results.
Your issues stay open and visible, and your worktrees and sessions stay
intact.

## GitHub issues (optional)

For a standard GitHub.com HTTPS or SSH `origin`, the app calls
[GitHub CLI](https://cli.github.com/) with the explicit owner and repository.
Install `gh` and sign in using `gh auth login` in your regular terminal.
Use `gh auth status` to check access. The app has no separate GitHub token
form. Repositories without a supported origin, offline use and CLI errors
do not block local sessions or Jira.

**GitHub issues** fetches up to 50 open issues the first time you choose a
checkout after launching the app. Returning to that checkout reuses the
results after checking its origin. A different GitHub project or physical
checkout loads its own list. Use **Load More Issues** to fetch up to 50
additional issues or **Refresh GitHub Issues** to start again at 50.
Search matches loaded titles and numbers. Select an issue to read its
Markdown description, or open **Issue Details** in a running session.
The reader shows headings, emphasis, lists, checklists, quotes, code and
tables. Web links open on click. Images appear as text and the app never
loads embedded content. **View on GitHub** opens the original in your
browser. Review Actions can include an excerpt from a linked issue in an
editable prompt you can insert and submit manually. Check the suggested Git
names before starting because they can include words from the title.

## Connect Jira Cloud (optional)

Connect one standard `*.atlassian.net` Jira Cloud site and account. Use a
personal scoped token if your organization allows it.

1. Use an expiring [Jira API token with scopes](https://support.atlassian.com/atlassian-account/docs/manage-api-tokens-for-your-atlassian-account/):
   `read:jira-user` and `read:jira-work`. No write or admin scopes are
   needed. You need Jira access and **Browse Projects**; issue security,
   field visibility and comment restrictions still apply.
2. Choose **supermega3000 → Connect Jira Cloud…** in the macOS menu bar.
   You can connect without selecting a repository. Enter the site (for
   example, `team.atlassian.net`), Atlassian email and scoped API token in
   the native form. Don't use a
   password, chat, terminal, environment variable or configuration file.
   The app verifies your account and saves the connection in macOS Keychain.
   If you copied the token, clear it from your clipboard before working in a terminal.
3. Leave **Criteria field** blank for a unique custom field named
   **Acceptance Criteria**, or supply your site's exact name or field ID.
   The app checks visible field metadata and shows the mapped ID. It never
   guesses between duplicates. If the field is missing, empty or unsupported,
   check the full description for inline criteria.
4. After you connect, **Jira · Assigned to me** appears in the sidebar.
   It includes assignments in Jira's To Do and In Progress categories.
   Jira excludes the Done category, including custom statuses
   in that category, before returning the list.
   Search by key or summary and filter by status locally. Use **Refresh Issues**
   beside the site to reload from Jira. This is separate from **Refresh Sessions**.
   Select an issue to read the formatted description, acceptance criteria
   and newest visible comments. **Load Older Comments** pages back.
   Use **Issue Details** while working in a session or **View in Jira** to
   open the original. Review Actions can include an excerpt from the linked
   issue in an editable prompt you can insert and submit manually.

From **Jira Account**, choose **Disconnect and Forget** to clear the local
connection and issue data without stopping sessions. This does not revoke the token at
Atlassian. Disconnect and reconnect to change the account, token or criteria
field. Local mappings, worktrees and workflow runs are managed separately.
On expiry, use a new approved token. For access errors, check scopes and site
permissions; for rate limits, wait the indicated interval before refreshing.
If Keychain access fails, unlock the login keychain and use **Retry** in
the alert or choose **Retry Jira Restore…** or **Retry Jira Disconnect…**
from the app menu. If needed, quit and remove only
`local.agentworkspace.app.jira-cloud.v1` for this connection in Keychain Access. A failed disconnect isn't a confirmed deletion.

Issue data stays in memory for the current app launch. Searching the issue
lists keeps loaded issue keys in **Running sessions**. When an issue is no longer available,
use the session name and short ID to return to the process. Refresh issues
when access returns.

## Choose how to start

The default opens a shell in the displayed folder. No branch selection,
fetch or worktree creation is required. To change the Git setup, click
the branch icon next to **Open Terminal**. Hiding Git options clears
pending branch changes.

For a fresh branch, open Git options and choose **New from latest main**
(Command-Shift-N), edit the suggested name and press **Command-Return**.
This fetches `origin/main`, creates and switches to the new branch at
that commit, then opens the shell. It leaves local `main` and its
tracking settings alone. A failed fetch stops the launch.

Use a recent `/usr/bin/git` from Apple's developer tools. Check the path
and branch preview before starting. Choosing a mode doesn't change Git.

| Selection | What Open Terminal does |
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
Find existing worktrees and saved workflows for the current checkout with **⌘K**.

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

1. Choose a repo and click **New Session** (Command-N), or select a task
   and press **Command-Return**. Start an agent whenever you’re ready.
   The CLI controls its own prompts and permissions.
2. Use **+** or **Command-T** to add a terminal tab. Each has a separate
   shell and history in tmux. All tabs share the checkout, task, Library
   and Review. Changing directory in one tab leaves the others alone.
   File and branch changes in the shared checkout affect all tabs.
3. Click a tab, press **⌘1–9** to jump by position, or cycle with **⌥⌘← / ⌥⌘→**.
   **⇧⌘[ / ⇧⌘]** also cycle tabs on a US keyboard.
   Exiting the agent returns to its shell. With multiple tabs, **×** closes
   just that tab after confirmation, including its commands. Exiting the
   last shell ends the session.
4. Press **⌥⌘1–9** to jump by sidebar order or **⌃⌘↑ / ⌃⌘↓** to cycle all running sessions.
   **Issue Details** shows the linked issue. **Manage Worktree** inspects a linked checkout.
   A task can have several separate sessions.
5. Closing the app window or quitting detaches the display. Reopen and
   select a session to return to its tabs. **Refresh Sessions** (Command-R)
   reconciles external changes. The app also checks on activation and
   client exit. It never relaunches an exited shell or agent.

Press **⌘K** to search commands, running sessions, tabs in the active shell,
existing worktrees, saved workflows and loaded Jira or GitHub issues.
Use **↑ / ↓** to select, **Return** to run and **Escape** to cancel. **Close Tab**, **Stop Session** and
**Restart Session** ask for confirmation. Search for **Keep Awake** to choose
a duration, **Until Quit**, or **Off**. To see all bindings, open
**Help → Keyboard Shortcuts** (**⌃⌘K**).

Use **⌘0** to send keyboard input to the active terminal, including from
Review. In split view, **⌃⌘1–4** focuses the matching numbered pane and
**⌃⌘← / ⌃⌘→** cycles the visible panes, including empty ones. A jump to a
session already on screen focuses its pane. **⇧⌘R** toggles Review and
**⇧⌘I** opens Library and moves keyboard focus into it, or hides Library
and returns input to the active terminal. In Review it opens Library alongside
the terminal. Searching for “workflow” in the command menu also finds Library.

To tell sessions on the same task apart, hover over a row in **Running
sessions** and click the pencil, or right-click and choose **Rename Session...**.
Type a name and press Return. Escape cancels; **Use Default** restores the
program name. You can rename a detached session without switching to it.
The name stays with that session when you quit and reopen the app.

Right-click the selected row in **Running sessions** to **Detach** or
**Restart**. Detach disconnects just the app. **Resume** reconnects.
Restart checks the original folder and tools, ends all tabs and starts
a fresh session with a new ID. It does not resume agent conversations.

**Stop Session** in the command palette (Command-K) ends all tabs in just
the selected session for every connected client. Stop and Restart require
confirmation. If a folder or CLI has gone
away you can still attach to a running session with tmux. Detached processes
use resources until they exit or are stopped. Sessions do not survive reboot.

Local tmux sessions don't need **Local Network** access. macOS can show
the prompt under the supermega3000 name if a shell script, CLI or one of
its tools contacts a device on your network. You can deny it for local work.

Scroll with the wheel or trackpad. Press `q` to leave tmux copy mode.
Drag to select terminal text, then press Command-C to copy it. Hold Option
while clicking or dragging to interact with terminal apps that use the mouse.
Command-V pastes text with Ghostty’s paste protection. With an image on the
clipboard, use Control-V in Codex or Copilot. Control-C goes to the process.
Shift-Return sends Control-J for a recognized foreground agent.
Control-B is the tmux prefix. Press
it twice to send it through.

## Split the terminal

Click **Split** in the toolbar or press **Command-D**. The first split keeps
the current session and fills up to four panes from **Running sessions**.
Use the **Single | 2 | 3 | 4** control to change the layout. Two panes
stack when the terminal is narrow. Drag a divider to resize panes or
double-click to reset it.

- Click a terminal to type there. The outline marks the selected pane.
  The sidebar shows the matching pane number. The toolbar, Library
  and Review follow that selection.
- Use the **⇄** menu in a pane header to pick another session, swap with
  an open pane or choose **New Session**. Selecting a sidebar row focuses
  its open pane, fills an empty pane or replaces the selected session.
- **Single** (Command-D) expands the selected terminal. **Split** restores
  the layout. The other terminals stay connected in the meantime.
- Click **×** in a split pane header to remove that pane. Removing a pane, reducing the pane count
  or replacing a session disconnects that display and leaves the process
  running. **Stop** still requires confirmation.

## Observe an agent (optional)

Type `codex` or `copilot` in a new terminal. **Terminal → Track Codex and
Copilot in New Sessions** is on by default. For Codex, open
[`/hooks`](https://learn.chatgpt.com/docs/hooks) to review the local commands
and decide whether to trust them. supermega3000 never grants trust.

The integration loads temporary functions in zsh, bash, macOS sh and fish.
It leaves startup files and existing functions alone. If a profile replaces
the startup hook, a CLI is absent during shell startup, or you use a
different shell or a custom launcher, the command may run without tracking.
Use `command codex` or `command copilot` to bypass tracking for one command.
Turning the setting off applies to future sessions. Existing sessions and
new tabs in them retain the session’s setting.

Each recognized foreground command has its own status. A tab’s icon shows
its activity. The sidebar reports **Needs attention** first, then **Working**,
then **Done**, even for background tabs. Click or hover over the badge for
the reporting tab, source and time. Detaching a session leaves its agents
running. Exiting the command clears that tab’s status.

- **Working** means the agent has reported model or tool activity. A light
  moves around the session card. Each terminal shows a bar along the bottom
  while its visible tab is working. Switching to an idle tab hides the bar
  and leaves the other tab’s activity icon in place. The bar doesn’t estimate
  time remaining. With **Reduce Motion** the indicators stay still.
- **Needs attention** means there's a question, permission check, error,
  cancellation or interruption to check in the terminal. The orange count
  in the section header includes these sessions.
- **Done** means the CLI reported the end of the turn. Check the result
  before relying on it. Other hooks can continue the turn.

The top-right of the terminal shows a card for each working or waiting
specialist in that tab. Full-size cards show the specialist's pixel-art
desk, current action and last completed action when available. The cards
become compact in smaller panes and scroll when they still exceed the
available space. When work is quiet, the latest specialist appears in a
single compact card. Click a specialist to view their messages and recent
actions with timestamps, or use the chevron to browse the tab's history.

The control keeps up to 24 recent specialists and five action summaries
per specialist until you close the tab or quit the app. It stays visible
after a CLI exits and keeps each tab’s history when you switch tabs.

- **Working** shows fresh start or in-progress evidence. **Waiting** shows a
  reported wait, input request or permission check.
- **Done** means the CLI sent a stop event. Check the terminal for the
  outcome. A tool return alone does not establish success.
- **Quiet** means the app has limited evidence or a minute has passed
  since the last report. An observation gap or CLI exit also leaves
  unfinished workers **Quiet**. **Recent** acknowledges a tool result when
  the app missed the worker’s start.
- **Launch pending** shows a Codex launch request for up to 30 seconds
  while its tool call is outstanding. Launch requests are counted
  separately from workers. A Copilot start without a worker ID briefly
  appears as a notice outside the worker count.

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
Copilot 1.0.126 or later in 1.x. If setup fails, the CLI can still run
without app hooks. If reports are missing, check **Refresh Sessions**, CLI
settings, trust and policy, and whether the app moved or storage is
unavailable. Keep your normal permissions. Earlier direct-launch sessions
can still be attached or restarted. Start a new terminal session to use tabs
and shell commands.

Hooks can receive sensitive prompts, replies, tool inputs and tool outputs.
The helper keeps statuses, timestamps, app identity, hashed provider IDs,
roles, tool names, bounded action summaries, recognized file basenames,
hashes for matching some Bash permissions, and directory-prefix hashes
under `~/Library/Application Support/Agent Workspace/Activity-v1/`. It
discards raw prompts, commands, paths, arguments and results from hooks.
Copilot’s generated plugin also lives there. The app leaves CLI and project
settings and hook trust under your control.

Opening a specialist loads matched assistant messages, including the final
reply when available, from local Codex or Copilot transcripts. The app
refreshes the messages while the output popover is open. It displays them
in memory and keeps them out of its activity records. Specialist status
comes from hooks.

## See what a session is doing

The running-session card shows reported specialists, detected apps and
worktrees in use. Open **Session activity** on the card or use the waveform
button in the terminal status bar for a per-tab view, including background
tabs. Specialist rows show the reported role and **Working** or **Waiting**.
Some CLI runs omit specialist events, and silent specialists age out of
the live summary.

App rows show executable names and local listening TCP ports from the
session's own process tree. This works in shell tabs independently of
provider hooks. A Maven server may appear as `java`, and a
.NET child can be grouped under `dotnet`. Foreground project runtimes
like Bun can appear before they open a port. Process access and jobs that
exit between samples limit what the app can detect.

**Launch folder** is the original path, with its currently verified branch.
**In use** identifies checkouts seen in live processes. **Last used** can
include a short hook-reported operation that finished between samples.
Paths come from the original repository's verified Git registrations.
The hook helper hashes directory prefixes from confirmed tool returns
and discards raw paths and command inputs.

## Track your pull requests

Open **PRs** in the toolbar to see pull requests you authored as the account
signed in to [GitHub CLI](https://cli.github.com/). The inspector works without
a selected repository or session. **Open** shows open PRs and drafts. **History**
shows merged and closed PRs. Rows show comment counts and available review and
check status. Click a title to open the conversation on GitHub.

**My repositories** is the default. It shows PRs whose base repository you
personally own. Choose **All accessible repositories** on a Mac where you
want to include your PRs in organization and other repositories. The choice
is saved locally. The inspector checks the signed-in account when it opens
and when you return to the app. Refresh checks it again. **Load More** fetches
50 results at a time, newest updates first, up to GitHub’s search limit of
1,000 per filter. If the panel cannot connect, check `gh auth status` and
retry.

Select a session and click **Link** on any visible PR. The panel suggests
PRs whose head repository and branch match the focused checkout. Refresh
the panel to recheck a branch you changed in the shell. Linked PRs appear
above the list even when they are outside the current filter. A session can
have several links, and **Unlink** removes one association. Links are saved
on this Mac per account, repository scope and session, including across
app restarts and branch changes. The inspector uses read-only GitHub
requests. Link and Unlink change local associations.

## Browse the Library

Open **Library** beside the terminal to read project notes, skills, subagents
and instructions. The panel labels personal and checkout files and follows
the selected session or launch checkout. With no checkout, it shows your
personal files.

Open **Cheat Sheet** in the Library toolbar for searchable workflow steps,
keyboard shortcuts and examples you can copy while you work.

- **Project notes** discovers Markdown under `.agent`, `.agents`, `docs/plans`,
  `docs/superpowers`, `plans` and provider planning folders in the checkout.
- **Skills** includes `SKILL.md` and related Markdown from shared `.agents/skills`,
  Codex `.codex/skills` and Copilot `.copilot/skills` or `.github/skills` locations.
- **Subagents** includes Codex TOML, Copilot agent Markdown and shared agent
  definitions. **Instructions** includes `AGENTS.md`, `AGENTS.override.md` and
  Copilot instruction Markdown. For personal files, the app uses `~/.agents`,
  `~/.codex` and `~/.copilot` by default and honors absolute `CODEX_HOME` and
  `COPILOT_HOME` values in its environment.

Search by name, provider, source or path, or use the filter next to Search
Library. Press Return in the search field to open the selected or first
visible match. Expand a skill’s related documents using its disclosure button.
**Back to Library** returns to your results. The refresh button checks for
new or changed files, and the Library also checks periodically when visible
in the active window.

Skills are grouped under **Personal** and **Project**. Library shows the
declared name and description where available, labels the client provider, and
shows the source path in the reader. Linked personal installations also show
their install path. Duplicate skill names are marked for each affected client.
Open **Scan details** to see missing definitions or broken installation links.

Open **Project Profile** to choose a preferred client and, optionally, identify
a trusted local Git checkout as your skills source. Use a skill’s menu to pin
it. **Suggested skills only** filters skills by client and pins. The preference
applies to Library suggestions. The CLI controls its own discovery, permissions
and cloud execution.

The profile belongs to the main checkout, so related worktrees share it and
separate clones have separate profiles. Use **Select for Sharing** on a project
skill to record a local selection for sharing. Preferences are saved in
`~/Library/Application Support/Agent Workspace/Library Profiles-v1/`. Choosing
a trusted source, pinning or selecting for sharing writes only to this local
profile. The app keeps project and personal skills files in their original locations.

Open **Maintenance** in Library to inspect available and installed skill files
and the local Codex and Copilot role model and effort settings. **Preview
Installation** runs the trusted checkout’s `scripts/link.py` with the selected
client and any skipped skills. Review the paths and resolve conflicts before
choosing **Apply Installation**. Apply repeats the preview and uses the installer
for all changes. Start a fresh CLI session after installation.

Maintenance requires Python 3.11 or newer. **Run Offline Evaluation** runs
`python3 -B -m unittest discover -s evals -v` from the trusted checkout. You
can copy the preview or evaluation command to a terminal. Library reports
results from commands it observes. Optional
model-backed trials require separate setup described in the skills checkout’s
`evals/README.md`.

### Review upstream skill updates

In Library, open **Upstream Updates** beside **Maintenance**. Use **Open
Report** with a local v1 JSON report, the weekly `upstream-report` ZIP from the
skills repository’s GitHub Actions run, or its extracted `report.json`.
Library shows the report file’s modification time and each source’s commit
time. The report format carries these commit times and has no generation
timestamp. Stale reports, partial results and unavailable checkouts can be
inspected in Library. New, moved and deleted discoveries are informational.

Use the trusted skills repository’s local mirrors and an approved, unlinked
skills checkout on a clean proposal branch. Generate both files from that
checkout so their pins agree. Keep outputs and any overlay outside it. For
example, with local bare mirrors of the `matt` and `pstack` sources:

```sh
git switch -c upstream-review/grill
review_dir=$(mktemp -d /private/tmp/skills-review.XXXXXXXX)
matt_mirror=/path/to/matt.git
pstack_mirror=/path/to/pstack.git
python3 -B scripts/check_upstream.py --json --repo "matt=$matt_mirror" \
  --repo "pstack=$pstack_mirror" > "$review_dir/report.json"
python3 -B scripts/review_upstream.py --repo "matt=$matt_mirror" \
  --repo "pstack=$pstack_mirror" preview --mapping grill-me > "$review_dir/preview.json"
```

Supply `--repo ID=/path/to/mirror.git` for every source in the skills manifest
when generating a complete report, and use the same mirrors throughout the
review. A missing mirror produces a partial report. See the trusted skills
checkout’s `upstream/review.md` for the producer’s workflow.
Use a private, user-owned directory with no symlinked path components when
opening the report and preview in Library.

Open that report and use **Import Review Preview**. **View Upstream Diff**
shows the old-to-new comparison. **Compare with Mine** adds the old-to-local
comparison. Both include supporting files, conflict indicators and producer
warnings. Review large or binary content at its pinned blob as directed by
the producer preview. **Adapt with Agent** opens an editable prompt to copy
into a separate personal skills session, including when the configured skills
checkout is unavailable. The prompt uses the report’s mapping and revision
identifiers and excludes work repository context.

A complete report that matches the trusted manifest and HEAD, and a fresh
producer preview pinned to the same proposal branch, enable **Mark Reviewed**
and **Skip This Revision**. Pick an eligible decision, explain it, and list
skill-relative write or delete paths for Adapt. **Defer** leaves the mapping
pending when you close the dialog. **Export Handoff** is available for Take,
Adapt or Skip and saves a new JSON file outside Git checkouts. The handoff
carries the selected decision and the other mappings’ existing deferrals. For
adaptation writes, put the prepared files at `OVERLAY/MAPPING_ID/relative/path`.

Continue in the skills checkout using the exported file as `--handoff`. Use
`scripts/review_upstream.py candidate` to build and inspect the patch, then
`verify` with the inspected candidate digest and `apply` with its verification
receipt. Use `--overlay` consistently when applicable. Follow the test
authorization and proposal branch steps in `upstream/review.md`. Opening a
report, editing a decision and exporting only prepare review material. The
producer’s apply stages the reviewed changes and manifest. After committing an
approved proposal, generate and reopen a report for the new skills revision
to see the updated review state.

To prepare a skill prompt, use **Run Skill** on a Library skill row, or press
**⌘K**, search for **Run Skill** and press Return. Search the skill list and
press Return again. Project profile suggestions appear first. Review the
selected definition, CLI and checkout, then edit the request. Issue reference,
title and description are opt-in and appear as quoted text in the preview.

Choose **Read-only** or **Stop after plan** when either constraint applies.
An `orchestrate` prompt records **Current** or **Use worktree** from the selected
checkout and asks the agent to reuse it. The launcher creates no worktree.
When a skill command is ambiguous or unavailable, the preview uses a
plain-language invocation with the selected definition's path. Copilot's
built-in `/plan` also uses that fallback.

**Insert into Chat** checks the selected definition and foreground Codex or
Copilot session again before pasting. Press Enter in the terminal when you
are ready to submit. Use **Copy Prompt** if the target is unavailable or a
change prevents insertion. The editor keeps your request if insertion fails.

**Open Markdown…** opens a local UTF-8 Markdown file you own, up to 64 KiB.
The reader shows formatted Markdown and its source, or selectable TOML text.
Use the document’s reload button to reread it from disk. Each task or session
remembers its open documents until you quit. To carry a Markdown file across
repositories, open it from **Recent**. This menu remembers up to 10 manually
opened files across app launches. **Clear Recent Markdown** forgets the list
without closing or deleting files.

Earlier runs are stored in `Workflow Runs/<task-id>/` under the app’s
Application Support directory. Open saved Markdown files with **Open Markdown…**.

## Review local changes

Open **Review** to see files on the left, one continuous diff in the middle
and your running session on the right. Drag the divider to resize the
session, double-click it to reset, or hide the pane for more reading space.
**Back to Terminal** restores the terminal layout and the previously open inspector.
Without a session, Review uses the task’s selected checkout or saved worktree.

For a session that uses a worktree, including one created by
`codex --worktree` or `copilot --worktree`, Review opens the verified
worktree if it is the only other checkout in use. With no other checkout
in use, Review opens the last verified checkout the session used, if
available. If several other checkouts are in use, Review opens the
launched checkout.

The top-left sidebar button toggles the changed-files list in Review and the
sessions and issues sidebar elsewhere. Your visibility choice follows you
between views. Use **Review checkout** to choose any verified checkout of the session’s
repository, including detached worktrees. The menu shows the branch, full
path and any verified session activity. Your choice stays in place for
the visit. **Back to Launch** restores the original comparison. The picker
changes only the diff and its file references. If the selected worktree is
removed or replaced, Review shows it as unavailable.

**Local Changes** is the default for each checkout and shows uncommitted
work. Review refreshes while active and when you return. Press **Command-R** to refresh immediately.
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

### Review committed branch changes

Open the comparison menu labeled **Local Changes** and choose a base ref
under **Branch Review base**. The menu lists local branches, locally
available remote-tracking refs and tags that point to commits. With
multiple checkouts in Review, use the comparison checkout picker to
configure each one independently.

Branch Review compares the merge base of your selected ref and HEAD
with HEAD. The comparison shows the full base ref, merge-base commit
and HEAD commit. A detached HEAD works the same way. The comparison
needs a commit at HEAD and a common ancestor in the local repository.
If a ref disappears or the checkout becomes unavailable, Review hides
that comparison and reports the problem. Choose **Local Changes** to
return to staged, unstaged and untracked groups.

Turn on **Include working tree** to compare the same merge base with
the current files on disk. This shows the net effect of branch commits
and local edits, including non-ignored untracked files. A partially
staged path appears once. Edits that restore the merge-base version
cancel out. This mode pairs unambiguous exact renames. Edited moves can
appear as a deletion and an addition. Entries that could not be read
are shown under **Not compared**.

Copied or agent-bound references identify the appropriate commit or
working-tree side. Refresh checks the selected ref, HEAD and relevant
working files again. Review uses only local data and never fetches,
switches branches or changes the index.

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

Review restores checkmarks for the same task or session, physical
checkout, branch and comparison after you reopen the app. For Branch
Review, select the same base and mode. If either side changes, the file
appears as **Changed since viewed** and counts toward the remaining work.
Select it and choose **Compare changes since viewed** to see how both
sides changed above the full diff. If an earlier version is unavailable,
use the full diff to re-review the change.

Checkpoints stay on this Mac. They can retain up to 64 KiB of earlier
working-file text per change, alongside references to existing local Git
blobs. Review keeps up to 512 checkpoints and 4 MiB in total, expires marks
after 30 days, and removes expired entries on the next write. Use **Review
options → Clear all local review checkpoints** to delete saved versions
and reset progress.

**Diff** shows unified changes by default. **Side by Side** aligns deleted and
added lines in each edit block and displays nearby context and original line
numbers on both sides. Both columns wrap to stay visible. Selecting a paired
row includes both changed lines in patch order. Find targets the individual
matching line.

Use the source menu to read verified **Before** or **After** code for the
selected change. **Affected Methods** shows changed Java, Kotlin and C#
methods and constructors by side, with source previews. Choose a labeled
line range to jump to the change or **Focus** to read the complete method.
**Diff** and **Side by Side** return to the comparison with its full-context
setting and viewed marks intact. If source cannot be verified or a side is
absent, Review shows the diff.

Open **Structural Changes** for a syntax-aware summary of the selected Java,
Kotlin, or C# file. The summary labels formatting-only candidates and lists
unambiguous reordered declaration candidates when it can trace them to changed
lines on both sides. Changed source snippets also show edits outside methods.
Select a labeled line range to jump to the corresponding diff. Parse failures,
unsupported syntax, and analysis limits leave the raw diff available. The
raw diff remains the reference for assessing behavior. Review totals, copied
source, and viewed marks come from the existing comparison.

### Ask about a selection

1. Click a line, drag over several lines or Shift-click to extend the range.
2. Open **Review Actions** from the selection’s context menu or the toolbar.
   With the code table focused, **Shift-Command-L** opens the selection menu.
   Choose **Explain**, **Why changed**, **Check for bugs/regressions**,
   **Show affected callers**, **Show relevant tests**, **Suggest simplification**,
   **Request change**, or **Prevent Recurrence**.
3. Review and edit the prompt. It includes checked review locations, selected
   text within a size limit, and linked issue context when available. The
   analysis actions keep the checkout read-only. Use **Request change** for an
   immediate edit or **Prevent Recurrence** to propose a safeguard for the
   selected mistake.
4. Choose **Insert into Chat** to paste into the verified Codex or Copilot
   terminal, then submit manually. Use **Copy Prompt** when no eligible agent
   is available or to copy your draft.

With **Prevent Recurrence**, enter the expected behavior and optionally an
example that must stay valid and a verification criterion. Include any relevant
issue details yourself. Review shows the original selection and line anchors,
including the old path and blob for removed lines. You can add instructions in
the preview. The request asks
the selected CLI’s `correct` skill for a read-only proposal. Insert requires
a single matching checkout and a current comparison. If the skill is missing
or has competing definitions, check **Library** for one compatible `correct`
installation or choose **Copy Prompt** for the plain-language request.

After reviewing the proposal, open **Prevention Evidence** in the Review
toolbar and choose **Implement Selected Prevention**. Specify the selected
safeguard and the checkout-relative files it may edit. Review previews a
separate request through the existing orchestration route, scoped to those
files and local verification. Both requests require manual terminal
submission and keep viewed marks, team instructions and finding resolution
under your control. **Prevention Evidence** keeps the original example
alongside the latest subsequent local run for the same task and checkout, when
available. **Verification** also offers **Prevention Evidence**. Inspect the
command and JUnit cases there, or run the proposed command to inspect its
output. If you’ve switched views, reselect the original lines in Review to
prepare a follow-up against the same comparison.

Use **Add to Chat** or **Command-L** to insert only the selected paths and line
ranges. Use **Copy with Line Numbers** or **Command-C** to copy the selection
with code. Removed lines keep their original paths and line numbers.

### Read a guided review

1. Choose **Guide**, then **Request Guide**. Edit the prompt, insert it into
   your agent’s terminal and submit it manually, or use **Copy Prompt** for
   another agent. This works with local tasks as well as linked issues.
2. Choose **Import Guide** and paste the JSON response. Read groups in the
   agent’s suggested order. Reported evidence, hypotheses, tests and
   questions can be inspected independently.
3. Open a group or change to jump into the diff. An available code anchor
   opens the verified original **Before** or **After** source at its first
   line. **All Files** returns to the regular review and shares its viewed
   marks. Importing and navigating a guide leave those marks intact.

A request belongs to the current Review visit, task and ordered checkout
comparisons. Snapshot changes make links stale. Use **Regenerate Guide** for
the current changes. Missing or unavailable anchors are labeled in the
guide. Changes the response didn’t assign, including ones left out of a
size-limited prompt, appear under **Ungrouped**.

Choose **Map Requirements** to prepare a guide using the loaded Jira criteria
field, an explicit requirements section or checklist in the issue description,
or criteria you enter yourself. Review the quoted text in the prompt before
copying it or inserting it into chat. You can edit the instructions while
keeping the quoted criteria intact. If the issue is unavailable, you can
enter criteria or request a regular guide.

**Requirements evidence** shows implementation and test source links,
execution results, evidence origin, and your decision for each criterion.
Use **Link Test or Journey** to pick a full JUnit suite, class, and case,
including parameterized names and tests whose source did not change. If
several results share an identity, choose the specific run, invocation,
report, and case. An unambiguous link can follow an exact identity into
the next retained run when the verification source, check, arguments, and
working directory also match. An explicit duplicate expires with its selected run.

Review checks the task, checkout, tested revision, Git inputs, and criteria
before showing a current result. A HEAD-only Branch Review requires a clean
run and checkout. Missing or uncertain reports show **Unknown**. A journey
linked to recipe commands shows **Unknown** until you record your own
observation, or **Blocked** when its checks could not complete. Use
**Record Playtest** for a named manual observation or blocker with notes
and an optional local artifact. A manual playtest stays separate from JUnit
results. The criteria, selected evidence and attached artifacts are local
to this Review visit.

Use **Open Report**, **Open Failure**, or **Open Playtest Artifact** to
inspect the retained evidence. **Rerun Relevant Checks** previews commands
from the link’s original verification plan, even after a different check
has replaced the retained results. **Investigate** opens an editable request you
can copy or insert into the verified foreground agent in the matching
checkout. **Confirm evidence** and **Flag for follow-up** record your
decision without changing execution results, viewed files, or the issue.

To check the UI with a disposable checkout:

1. Run a check in **Verification** that writes a fresh JUnit report to the
   selected ignored evidence folder. Include a passing and a failing
   parameterized case and skip a third. Keep the test source tracked and
   unchanged, and make a local implementation edit before running.
2. Open **Review**, map at least two criteria, and import the guide. Link
   the failing case to one criterion. Open its exact report and failure
   and confirm the other criterion still shows **Unknown**. Set a human
   decision, preview a rerun, cancel it, and confirm the decision and
   viewed marks stay as they were.
3. Record a named playtest and open its attached artifact. Edit a tracked
   file or change the loaded issue criteria and check that the former
   execution mapping is stale. Switch to a different worktree at the same
   commit and check that the first worktree’s run cannot be linked there.

Open **Complexity** in an imported guide and choose **Measure Changes** for
local line totals and declaration counts by checkout and comparison group.
Declaration counts cover verified Java, Kotlin and C# changes and include
types, interfaces, and methods or functions. Constructors are excluded.
Unique byte-identical relocations in the same group cancel out. Edits to
other declarations are matched by name, enclosing declarations and
multiplicity within a file. Unsupported, unreadable
and over-limit files leave partial or unavailable counts. Common dependency
manifests link to their changes, including adds, removals and renames.

The optional v1 `complexity` array holds up to eight advisory observations.
Each has an `observation`, an `impact` explaining why it matters, and one
or more changed-source `anchors` in the format below, with up to 24 anchors
total. The guide verifies source locations and labels stale or unavailable
links. Use the observations to inspect possible unnecessary abstraction,
duplication, complex control flow or unrelated refactoring.

The optional `requirements` array in the guide JSON supports up to 24 entries
and 48 requirement anchors total. Each entry references a supplied `criterion`
ID and may include `implementation` and `tests` arrays using the source anchor
formats below, plus a `gaps` array of strings. The app supplies the criterion
text and derives its evidence status from source verification.

The v1 response is a single JSON object of up to 64 KiB. Copy the exact
`request` UUID from the prompt. Each change ID refers to one path and Git
status within one checkout comparison. Reference each change at most once
across groups, with at most 32 groups and 48 total anchors. Anchor ranges
are inclusive, 1-based original source line numbers. An anchor must refer
to a change in its own group. Only `version` and `request` are required at
the top level. Within a group, `title` is required. Unknown fields are ignored.

Optional **Execution flows** show statically inferred paths from entry points
to effects. Nodes appear in reading order and can link to changed, new or
unchanged source. Labeled edges identify branches, asynchronous work, errors,
external boundaries, dynamic dispatch and unknown destinations. These are
reading aids based on source evidence and do not trace execution.

Include up to eight flows with 48 nodes and 96 edges total. Each flow has a
`title`, a `nodes` array and an `edges` array. A node has a `label`, a `kind`
(`changed`, `new` or `unchanged`) and an optional `anchor`. Nodes in listed
files use the same change-and-side anchors as groups. New nodes use the
After side. A node in an unchanged file uses `checkout`, `revision`, `path`, `start` and
`end` inside its anchor. Use the exact listed checkout, its full flow baseline
commit (HEAD for local changes or the merge base for branch review), and a
tracked relative path. Review opens text from that pinned commit. An edge has
`from` and optional `to` positions (1-based), a `label`, and a `kind` of
`step`, `branch`, `async`, `error`, `external`, `dynamic` or `unknown`.
Omit `to` when the destination is unresolved or external.

```json
{
  "version": 1,
  "request": "00000000-0000-0000-0000-000000000000",
  "overview": "Implementation summary",
  "before": "Previous behavior",
  "after": "New behavior",
  "groups": [{
    "title": "Behavior to review first",
    "reason": "Why read it",
    "risk": "What could break",
    "changes": ["C1"],
    "anchors": [{"change": "C1", "side": "after", "start": 4, "end": 7, "label": "Validation"}]
  }],
  "evidence": ["Observable facts and their references"],
  "hypotheses": ["Inferences to verify"],
  "tests": ["Relevant coverage and any observed results"],
  "questions": ["Decisions for the reviewer"]
}
```

Use the folder-plus button beside **Files changed** to include more
repositories or saved worktrees. The session stays in its own checkout.
References include the repository and branch, with full paths for
duplicate names. The × next to an added repository removes it from Review.
These choices stay with the session until you quit.

Review reads local files without fetching or changing Git. It compares
file contents and executable bits, honors repository ignores, and uses
repository text attributes to compare CRLF working files with LF index
contents. Automatic text rules apply to ordinary text. Files with a
working-tree encoding or `ident` rule use raw comparison. Review excludes
global filters and ignores. Conflicts, hidden index flags, submodules,
links, binary data and size limits can prevent previews. See
[technical limits](docs/architecture.md#review-and-local-handoff).
Earlier review notes and drafts stay untouched under
`~/Library/Application Support/Agent Workspace/Reviews-v1/`.

## Use the same pane in another terminal

Open **Session activity** using the waveform button at the bottom right of
the terminal.

**Open in Ghostty.app** opens a separate window in the optional macOS app. Use
**Copy Attach Command** and paste it in a shell with tmux on PATH. Both
clients share the active tab, input and pane size. Control-B then `d`
detaches that client.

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

Swift formatting uses four spaces for indentation and a 120-column line length.
Run `make lint` to check formatting or `make format` to apply it.

Before opening a pull request, run `make verify` from the repository root.
CI runs the same command. It checks Swift formatting, runs the Swift tests
serially with the versions pinned in `Package.resolved`, then runs the Python
release-planning tests.

`make test` runs Swift Testing with disposable Git repositories, synthetic
Jira responses, a GitHub CLI stand-in, an isolated credential store and
real PTY I/O. With tmux on PATH it also runs removal, session, switching,
exit and restart tests on private sockets. Workflow tests use temporary
libraries, Markdown files, run records and a private pasteboard.
Activity tests run plain commands in real login shells with local CLI
stand-ins, exercise concurrent tabs and send synthetic hook inputs. Review tests exercise local
Git changes, live refresh, file navigation, selection and prompt
insertion with local stand-ins for both agents. The tests run without
live accounts, network access to issue trackers or UI automation permissions.
See [Review and local handoff](docs/architecture.md#review-and-local-handoff),
[M6 provider research, visible app checks and limits](.agent/m6-design.md),
[M5 design and verification](.agent/m5-design.md),
[M4 design and verification](.agent/m4-design.md),
[M3 verification](.agent/m3-design.md), [M2 verification](.agent/m2-design.md)
and [M1 investigation](.agent/investigation.md) for the checks performed.

### Choosing verification by change

Use these focused checks while developing, then run `make verify`. Pull request
CI also builds and validates the universal release ZIP. Make sure `tmux` is on
PATH for the agent and terminal suites.

| Changed area | Focused check | What to confirm |
| --- | --- | --- |
| Agent activity | `make test TEST_OPTIONS="--filter ObservedSessionTests"` | Activity files survive timeouts and recovery. A confirmed exit removes only matching files. |
| Terminal tabs | `make test TEST_OPTIONS="--filter TerminalTabTests"` | Opening a tab preserves the checkout and the original shell across rediscovery. |
| Agents launched from a shell | `make test TEST_OPTIONS="--filter ShellCommandTests"` | Reports from an earlier agent disappear after exit or relaunch. |
| Project improvements | `make test TEST_OPTIONS="--filter ProjectImprovementTests"` | Planning prompts stay read-only and include the finding and its acceptance check. |
| Verification | `make test TEST_OPTIONS="--filter Verification"` | Checks run in the selected order, cancellation stops child processes and retries get fresh run IDs. |
| Managed agent runs | `make test TEST_OPTIONS="--filter 'Agent(Role\|RunCapture)Tests\|CodexRunnerTests\|OwnedProcessTests\|Phase(Contract\|ResultSchema)Tests'"` | A scripted CLI gets the exact prompt and settings. Cancellation removes its commands and leaves unrelated processes running. Every golden result of the bundled phase contract gets the expected answer. |
| Release packaging | `make release VERSION=0.1.0` | The ZIP extracts to one signed app. Both the app and installer contain arm64 and x86_64 binaries. |
| Workspace startup and session recovery | `make run` | Follow the [workspace smoke test](#workspace-smoke-test) to confirm the original shell survives a relaunch. |
| Native UI or live integrations | `make run` | Exercise the changed interaction using the [manual checks](#manual-checks) below. |

Confirm the intended tests ran. Report skipped tests, filters that matched
nothing and any manual outcomes you could not observe.

### Workspace smoke test

Use a Mac with tmux on PATH and a Bash or zsh login shell. No agent or issue
tracker sign-in is needed. Save open work and quit any previous instance.
From the project root in a separate terminal, record the revision and local
changes, create a disposable repository, and launch the debug app.

```sh
git rev-parse HEAD
git status --short
smoke=$(mktemp -d /private/tmp/workspace-smoke.XXXXXX) &&
  git init -q -b main "$smoke" &&
  git -C "$smoke" -c user.name=Smoke -c user.email=smoke@example.invalid \
    commit --no-gpg-sign --allow-empty -qm "Smoke fixture" &&
  echo "$smoke" &&
  make run
```

1. Wait for the intro to clear. Press **⌘O** and confirm the picker responds.
   Choose **Browse…**, press **⇧⌘G**, and enter the printed path. Select that
   folder and confirm its name appears under **Repository**.
2. Press **⌘N**. In the new terminal, run `pwd -P` and compare it with the
   printed path. Run `smoke_marker=first`, then `echo "$$ $smoke_marker"`.
   Record the shell PID and confirm the output ends in `first`.
3. Press **⌘T**. The new tab should start in the same checkout with a different
   PID and no marker. Run `pwd -P` and `echo "$$ $smoke_marker"` to check.
   Return to the first tab and repeat the echo command. Expect the original
   PID and marker.
4. Right-click the selected test row in **Running sessions** and choose
   **Detach**. The row should remain. Choose **Resume** and repeat the echo
   command in the first tab. Expect the same PID and marker.
5. Quit with **⌘Q**. From the original terminal, run
   `open .build/supermega3000.app`. Select the rediscovered test session,
   resume it if needed, and verify both tabs are present. Run the echo
   command again in the first tab to confirm the original shell still answers.
6. With the test session selected, press **⌘K**, choose **Stop Session** and
   confirm. Verify that only the test row disappears.

If interrupted, resume cleanup from step 6 once you can identify the test
session. Restore the previous repository selection and move only the printed
temporary folder to the Trash after the session stops. Record the revision,
local changes, observed results and any failed or blocked steps. A successful
`make run` alone does not establish that the workspace accepted input.

### Manual checks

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
- Open Library documents in two running sessions for the same task and
  switch between them. Check your keyboard layout, dead keys/IME, trackpad,
  drag selection and Command-C/V for text between native fields and terminals,
  including a harmless multiline paste. Verify Option-click and Option-drag
  in a mouse-aware terminal app, and Control-V with a harmless image in Codex
  or Copilot.
- With authorization, compare plain and observed launches in each signed-in
  CLI in a disposable directory. Check existing hooks, editing, Shift-Return,
  a harmless request, cancellation and an approval **decline**. Compare
  actual reports with the CLI while attached and detached. Real CLI setup
  was probed, but signed-in hook delivery and approvals weren't exercised.

- With authorization to use your Codex account, run
  `AGENT_RUN_SMOKE=1 make test TEST_OPTIONS="--filter CodexSmokeTests"`. It makes
  three real requests in disposable checkouts, one of them with the bundled
  phase contract. Confirm that all of them ran, and that the output says each
  forbidden write was attempted. If a model declined to try, the test doesn't
  show that the sandbox works. This run hasn't been performed, so live sign-in,
  model access and acceptance of the contract's schema are unverified.

[Product vision](docs/product-vision.md) · [Architecture and limitations](docs/architecture.md) · [Roadmap](docs/roadmap.md)
