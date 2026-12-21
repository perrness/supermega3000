# Project Health

Analyze Project audits the selected repository checkout, including clean Git
checkouts. It uses the installed `project-audit` skill in your CLI and accepts
that skill’s v1 JSON report. The agent saves the report in this Mac’s temporary
directory, and Project Health imports it for the active request. Dismissal
reasons are stored privately on this Mac for the verified main repository and
audit scope. A change to a finding or its cited file contents makes it visible
again.

Use **Health** beside **PRs** to show or hide Project Health. While the app is
running, each session keeps its own active audit, imported report, improvement
checklist and panel visibility, even when sessions share a checkout.

## Keyboard walkthrough

1. With a repository selected, open the Command Menu with ⌘K, type
   **Analyze Project**, then press Return. Project Health opens alongside the
   terminal.
2. Tab to **Repository-relative subdirectory**. Leave it blank for the whole
   checkout or enter a directory such as `services/billing`. Press ⇧⌘Return to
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
5. Tab to an evidence link and activate it to see the cited line in context.
   Escape closes the source preview. A stale or unverified report remains
   visible with the links and finding actions disabled. Prepare a fresh audit
   after changing branches or files.
6. On a verified finding, tab to **Investigate** to preview a read-only prompt.
   To hide the finding, activate **Dismiss…**, enter a reason, and confirm.
   Expand **Dismissed** and activate **Restore** to return the finding.

Coverage describes what the agent inspected. Unknown areas, evidence gaps and
truncation are shown independently of how many findings the agent returned.
The app verifies the working-tree snapshot while the inspector is visible.
Citations beyond that snapshot, including ignored files and symlink aliases,
can be imported with unverified status.

## Improve Project

Expand **Improve Project** on a verified report and select the findings you
want to work on. Use the checklist arrows to reorder them or **Exclude** to
take one out. Each row launches independently and carries the scoped workspace
task, finding ID, effort, evidence and acceptance check. The audit v1 report
supplies the audit scope. Fill in dependencies and unresolved decisions as
you learn them. Use “None” when you have checked that there are none.

**Investigate** ends with read-only observations. **Generate Plan** ends with
a read-only plan or proposal. Package boundary and instruction findings use
`architecture-review` and `simplify-instructions`, respectively. Other
findings and approved implementations use `orchestrate`. Review and edit
additional instructions before inserting a prompt, then submit it yourself
in the selected agent terminal.

- For personal preferences, choose **Open Local-Only Profile** and use the
  **Project Profile** controls in Library. Profile preferences are stored on
  this Mac, outside the checkout. The action writes zero repository files.
- For a shared change, enter the approved proposal and every intended
  repository-relative file, one per line. Review the list and check **Approve
  this proposal and these paths**. Existing paths must be regular files covered
  by the audit snapshot. New paths must be non-ignored and use existing parent
  directories within the selected Git checkout.
  **Implement…** verifies the audit and paths before inserting the request.
  The write scope is part of the agent prompt. Review the resulting diff to
  confirm the agent followed it.
- Use **Current** or an already selected **Use worktree** via the Git controls.
  A newly created worktree starts at its selected Git base and omits local
  changes. Open and audit that checkout before reusing a finding there.
- An inserted implementation reserves the checkout across app windows. Use
  **Review Checkout** for changes in the same checkout. Finish or cancel the
  work in the agent terminal, then **Release Implementation**. The reservation
  tracks the handoff during the app session. It does not monitor writes from
  the terminal or other tools. Staging, committing, publishing, remote issue
  creation and merging require separate actions.
- Use **Re-audit** on the checklist row and choose **Import Focused JSON** →
  **Import Saved Report**. Project Health validates the new snapshot and shows
  the focused result alongside the previous report. Original findings and
  dismissal decisions are kept, including findings outside the selected
  improvement. Prepare a fresh full audit to act on stale baseline findings.

## Offline smoke-check fixture

`make test TEST_OPTIONS="--filter ProjectImprovementTests"` exercises the
complete producer fixture in a disposable Git repository with no Jira or
GitHub credentials. The smoke-check test uses the existing Git controls'
managed worktree path, imports a report for that checkout, selects only
`runtime-verification.cli-smoke-test` and captures the approved request in a
local stand-in for the agent terminal. The stand-in adds this step to
`.github/workflows/checks.yml`:

```yaml
      - run: test "$(python3 greet.py)" = "Hello, world"
```

The test runs the command locally, opens Review on the worktree and checks
that the workflow is the only changed project file. It preserves untracked
notes, the original checkout and the existing worktree list. It also imports
a focused report with the smoke finding absent and checks that the other
findings and the dismissal remain available.
