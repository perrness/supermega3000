# Roadmap

Each milestone adds to a working local application. Future items are not
features of the terminal foundation.

| Milestone | Scope |
| --- | --- |
| **M1 - Terminal foundation** | Native window, placeholder tasks, working directory, an embedded Ghostty terminal, PTY and tmux client, explicit stop and dependency errors. |
| **M2 - Persistent agent sessions** | Manage multiple independent tmux sessions, switch and associate them with tasks, discover and reconcile after restart, resume or restart, and open the same session in Ghostty. |
| **M3 - Jira** | Optional read-only Jira Cloud with scoped tokens in Keychain, assigned issues, local search/filter, native descriptions, criteria and paginated comments. Treat issue content as untrusted; keep sessions usable offline. |
| **M4 - Git workspaces** | Optional site-scoped project/component mappings, preview and create local worktrees, restore saved associations independently of sessions, and guard explicit removal of clean, integrated trees. Keep branches. No pushes or merge commits. |
| **M5 - Workflows** | Independent, editable example prompts, optional issue links, a formatted Markdown reader and a manual stage pin for each running session. |
| **M6 - Agent lifecycle** | Optional Codex and Copilot hook reports for commands started in each tab. Show attention, source, age and unknowns independently of attachment and the manual stage pin. |
| **M7 - Code review** | Continuous local diff with changed files on the left and the running session on the right. Refresh as the working tree changes. Add selected file and line references to the agent prompt or copy code. |

The [repository selector](../README.md#choose-a-repository) now connects
these features. Jira assignments remain visible alongside the selected
repo’s GitHub issues. Sessions, worktrees, and earlier workflow runs
use the local checkout and task together. Each session opens a shell and
can hold [multiple tabs](../README.md#start-switch-and-return) alongside
Review. The [optional Git controls](../README.md#choose-how-to-start)
support explicit origin fetches, fast-forward updates, branch switching
and new branches from a local or freshly fetched base in either checkout.

[Workflow](../README.md#use-a-workflow-optional) offers investigation,
design, planning, implementation, verification and review prompts in any order.
Only an explicit mark changes the stage shown beside a running session.
The developer decides whether results meet the criteria. Neither a turn
stop, model text, terminal exit nor a matching file hash proves acceptance.
See [Review usage](../README.md#review-local-changes),
[local comparison and handoff](architecture.md#review-and-local-handoff)
and [M6 verification](../.agent/m6-design.md).
