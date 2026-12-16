# Roadmap

Each milestone adds to a working local application. Future items are not
features of the terminal foundation.

| Milestone | Scope |
| --- | --- |
| **M1 - Terminal foundation** | Native window, placeholder tasks, working directory, one interactive shell or agent, local xterm.js, PTY and tmux client, explicit stop and dependency errors. |
| **M2 - Persistent agent sessions** | Manage multiple independent tmux sessions, switch and associate them with tasks, discover and reconcile after restart, resume or restart, and open the same session in Ghostty. |
| **M3 - Jira** | Optional read-only Jira Cloud with scoped tokens in Keychain, assigned issues, local search/filter, native descriptions, criteria and paginated comments. Treat issue content as untrusted; keep sessions usable offline. |
| **M4 - Git workspaces** | Optional site-scoped project/component mappings, preview and create local worktrees, restore saved associations independently of sessions, and guard explicit removal of clean, integrated trees. Keep branches. No pushes or merge commits. |
| **M5 - Workflows** | Independent, editable example prompts, optional issue links, a formatted Markdown reader and a manual stage pin for each running session. Earlier saved runs remain readable in Review. |
| **M6 - Agent lifecycle** | Opt-in, partial Codex and Copilot hook reports per live session. Show attention, source, age and unknowns independently of attachment and the manual stage pin. |
| **M7 - Review and delivery** | Full-window diffs against each selected repository's local `main`, file and hunk navigation, line references, temporary JUnit XML imports, selected workflow evidence, source-labelled criteria and developer assessments. Save local PR text; preview and copy only. No Git changes or publication from Review. |

The [repository selector](../README.md#choose-a-repository) now connects
these features. Jira assignments remain visible alongside the selected
repo’s GitHub issues. Sessions, worktrees, earlier workflow runs and review drafts
use the local checkout and task together. The [session launcher](../README.md#choose-how-to-start)
now supports explicit origin fetches, fast-forward updates, branch switching
and new branches from a local or freshly fetched base in either checkout.

[Workflow](../README.md#use-a-workflow-optional) offers investigation,
design, planning, implementation, verification and review prompts in any order.
Only an explicit mark changes the stage shown beside a running session.
The developer decides whether results meet the criteria. Neither a turn
stop, model text, terminal exit nor a matching file hash proves acceptance.
Review retires decisions when their evidence changes. A report doesn't
establish which revision, working edits or subset of tests ran. See
[Review usage](../README.md#review-changes-and-prepare-a-pr-optional),
[M7 evidence and remaining manual checks](../.agent/m7-design.md) and
[M6 verification](../.agent/m6-design.md).
