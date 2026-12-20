# Roadmap

Each milestone adds to a working local application. Future items are not
features of the terminal foundation.

| Milestone | Scope |
| --- | --- |
| **M1 - Terminal foundation** | Native window, placeholder tasks, working directory, an embedded Ghostty terminal, PTY and tmux client, explicit stop and dependency errors. |
| **M2 - Persistent agent sessions** | Manage multiple independent tmux sessions, switch and associate them with tasks, discover and reconcile after restart, resume or restart, and open the same session in Ghostty. |
| **M3 - Jira** | Optional read-only Jira Cloud with scoped tokens in Keychain, assigned issues, local search/filter, native descriptions, criteria and paginated comments. Treat issue content as untrusted; keep sessions usable offline. |
| **M4 - Git workspaces** | Optional site-scoped project/component mappings, preview and create local worktrees, restore saved associations independently of sessions, and guard explicit removal of clean, integrated trees. Keep branches. No pushes or merge commits. |
| **M5 - Library** | Read-only browsing of personal and checkout agent files and project notes, plus a formatted Markdown reader. Earlier workflow records and saved task deletion remain available. |
| **M6 - Agent lifecycle** | Optional Codex and Copilot hook reports for commands started in each tab. Show attention, source, age and unknowns independently of attachment. |
| **M7 - Code review** | Continuous local diff with changed files on the left and the running session on the right. Refresh as the working tree changes. Add selected file and line references to the agent prompt or copy code. |

The [repository selector](../README.md#choose-a-repository) now connects
these features. Jira assignments remain visible alongside the selected
repo’s GitHub issues. Sessions, worktrees, and earlier workflow runs
use the local checkout and task together. Each session opens a shell and
can hold [multiple tabs](../README.md#start-switch-and-return) alongside
Review. The [optional Git controls](../README.md#choose-how-to-start)
support explicit origin fetches, fast-forward updates, branch switching
and new branches from a local or freshly fetched base in either checkout.

The [Library](../README.md#browse-the-library) follows the active checkout
and keeps plans, investigations, skills, subagents and instructions within
reach of the terminal.
See [Review usage](../README.md#review-local-changes),
[local comparison and handoff](architecture.md#review-and-local-handoff)
and [M6 verification](../.agent/m6-design.md).

## M8–M12 local workflow

| Milestone | Workflow |
| --- | --- |
| **M8 · Library** | Select the project's local profile and preferred skills. Preview a skill request for the active Codex or Copilot tab, or copy it for the terminal. Review installation and upstream updates from the trusted skills source. |
| **M9 · Project Health** | Open Analyze Project, prepare a read-only audit for the checkout or a subdirectory, and import the returned Project Audit v1 JSON. Review coverage and cited findings. Dismiss a finding with a local reason when appropriate. |
| **M10 · Improve Project** | Select a finding and review its proposed scope, acceptance check and Git workspace. Prepare investigation, planning or implementation as separate actions. Review the resulting diff before publication. |
| **M11 · Verification and Guided Review** | Select the relevant feature journey, review its exact checks and execute them explicitly. Inspect observed JUnit cases, artifacts and checkout provenance. In Guided Review, link exact execution evidence to the applicable requirement. |
| **M12 · Follow-up** | Recheck a finding, feature journey or the previous audit scope. Compare local evidence over time and review a selected maintenance or prevention prompt when a gap comes back. |

In **Project Health**, open **Audit History and Reminders**. **Recheck
Previous Scope** prepares an audit for the earlier verified checkout and
scope. Expand a saved finding and use **Recheck Finding** to prepare a
focused prompt for that ID. After copying or inserting the prompt,
submit it in the terminal and use **Import Focused JSON** → **Import Saved Report**.
When a complete, verified recheck omits a finding with established, cited
coverage, use **Review Resolution** to inspect the coverage summary and
citations. Confirm that they demonstrate resolution of that specific finding.
Until confirmed, an absent finding is shown as unknown. A change to the finding or its cited inputs makes a
dismissed finding visible again.

**Recheck Feature** opens Verification. Select one journey and use
**Run Relevant** to preview its checks. To compare an observed test result,
return to the saved finding and choose **Link Observed Check**. Select the
exact journey and JUnit case from the retained run. Link the later case after
a repair to see whether the same test passed after failing. This records
the observed test outcome. The journey outcome still needs its own evidence.
An exact **Recheck Journey** action is available from a linked case.
**Review Handoff** previews a read-only `maintain-verification` or `correct`
request. Review and approve any shared files in a separate improvement.

Reminders are disabled until enabled for the local profile. The cadence,
last verified audit and snooze controls are visible in Project Health.
Missed reminders coalesce into one pending reminder on the next active
visit to that project. A reminder asks for a manual recheck. Checks run
only after an explicit command preview and approval.

Comparison history is stored on this Mac, with up to 30 scopes and 1 MiB
per profile. Worktrees share profile settings and maintain separate checkout
comparisons. Separate clones have separate history. Stored audit metadata
includes finding IDs, fingerprints and bounded relative citations. Linked
test metadata includes run references and outcomes. Full reports, source,
commands and logs stay with their existing evidence views.
**Clear History** clears the comparison metadata and last check while
keeping local dismissal reasons and the reminder schedule.
