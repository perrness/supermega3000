# Project Health

Analyze Project audits the selected repository checkout, including clean Git
checkouts. It uses the installed `project-audit` skill in your CLI and accepts
that skill’s v1 JSON report. The report stays in the window. Dismissal reasons
are stored privately on this Mac for the verified main repository and audit
scope. A change to a finding or its cited file contents makes it visible again.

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
4. Copy the report JSON object from the CLI, press ⌃⌘I in the workspace, and paste
   the object into **Project Audit JSON**. Tab to **Import** and activate it.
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
