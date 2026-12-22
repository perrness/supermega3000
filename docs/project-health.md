# Project Health

Analyze Project audits the selected repository checkout, including clean Git
checkouts. It uses the installed `project-audit` skill in your CLI and accepts
that skill’s v1 JSON report. The agent saves the report in this Mac’s temporary
directory, and Project Health imports it for the active request. Dismissal
reasons are stored privately on this Mac for the verified main repository and
audit scope. A change to a finding or its cited file contents makes it visible
again.

Use **Health** beside **PRs** to show or hide Project Health. While the app is
running, sessions in the same checkout share its active audit, imported
report, checklist, finding notes and panel position. This also applies when
you launch or exit a session. Other worktrees and clones have their own
state. Prompt and import sheets are tied to the active session.

## Keyboard walkthrough

1. With a repository selected, open the Command Menu with ⌘K, type
   **Analyze Project**, then press Return. Project Health opens alongside the
   terminal.
2. Open **Audit Setup** if an audit is already active. Tab to
   **Repository-relative subdirectory**. Leave it blank for the whole checkout
   or enter a directory such as `services/billing`. Press ⇧⌘Return to
   prepare the request. The preview shows the checkout, scope, request ID and
   expected HEAD. You can add context before sending it.
3. With macOS Keyboard navigation enabled, tab to **Insert into Chat** and
   activate it with Space. Submit the inserted prompt in the CLI yourself. If
   no CLI is attached, tab to **Copy Prompt**, activate it, and paste the prompt
   into your CLI for the selected checkout.
4. After the agent confirms it saved the report, press ⌃⌘I and activate
   **Import Saved Report**. The sheet shows the report’s temporary path outside
   the checkout. Use **Choose JSON File…** to open a local JSON file. If the
   CLI returns the JSON object in the terminal, paste it into **Project Audit
   JSON** and activate **Import Pasted JSON**.
5. Expand a finding’s **Details**, then activate an evidence link to see the
   cited line in context. Escape closes the source preview. A stale or unverified report remains
   visible with the links and finding actions disabled. Prepare a fresh audit
   after changing branches or files.
6. On a verified finding, open **More → Investigate** to preview a read-only prompt.
   To hide the finding, choose **More → Dismiss…**, enter a reason, and confirm.
   Expand **Dismissed** and activate **Restore** to return the finding.

Coverage describes what the agent inspected. Unknown areas, evidence gaps and
truncation are shown independently of how many findings the agent returned.
The app verifies the working-tree snapshot while the inspector is visible.
Citations beyond that snapshot, including ignored files and symlink aliases,
can be imported with unverified status.

## Fix a finding with an agent

1. On a verified finding, choose **Fix with Agent**. If you have context to
   share, enter notes under **Details** first. Use **More → Add to Checklist**
   to track and order findings for later.
2. Preview the request and insert it into the selected Codex or Copilot chat.
   Submit it manually. The agent is asked to investigate read-only and explain
   the simplest fix, affected files, risks and verification. It uses `correct`,
   `architecture-review` for package boundaries, or `simplify-instructions` for
   instructions, with `orchestrate` as the fallback.
3. Review the proposed fix and approve it explicitly in that chat before the
   agent edits files or runs checks. After approval, the prompt asks the agent
   to use `orchestrate` and verify the approved change. Choose **Review Checkout**
   to inspect the diff. Finish or cancel the work in the agent terminal, then
   choose **Release…** to allow another fix in this checkout.
4. To recheck one finding, choose **More → Recheck Finding** and submit the
   new audit. Import the result with **Import Focused JSON → Import Saved Report**.

The **Checklist** includes **Open Local Profile** for personal preferences.
Use the Git controls to open and audit a different worktree before fixing a
finding there.

## Confirm a resolution

A complete, verified recheck can show **Pending confirmation** when a prior
finding is absent and the matching area cites current evidence and includes
`<id> is resolved.` as a standalone sentence. The area can be established or
partial. Incomplete reports and unsupported omissions leave findings unknown.
Choose **Review Pending…** to select findings, read the summaries and citations,
and confirm the selected resolutions together. To review a single finding,
expand its row under **Audit History and Reminders**.

## Offline smoke-check fixture

`make test TEST_OPTIONS="--filter ProjectImprovementTests"` exercises the
complete producer fixture in a disposable Git repository with no Jira or
GitHub credentials. The smoke-check test uses the existing Git controls'
managed worktree path, imports a report for that checkout, and captures the
**Fix with Agent** preview for `runtime-verification.cli-smoke-test` in a local
stand-in for the agent terminal. The fixture then simulates the explicitly
approved change by adding this step to
`.github/workflows/checks.yml`:

```yaml
      - run: test "$(python3 greet.py)" = "Hello, world"
```

The test runs the command locally, opens Review on the worktree and checks
that the workflow is the only changed project file. It preserves untracked
notes, the original checkout and the existing worktree list. It also imports
a focused report with the smoke finding absent and checks that the other
findings and the dismissal remain available.
