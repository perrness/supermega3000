# Roadmap

Each milestone adds to a working local application. Future items are not
features of the terminal foundation.

| Milestone | Scope |
| --- | --- |
| **M1 - Terminal foundation** | Native window, placeholder tasks, working directory, one interactive shell or agent, local xterm.js, PTY and tmux client, explicit stop and dependency errors. |
| **M2 - Persistent agent sessions** | Manage multiple independent tmux sessions, switch and associate them with tasks, discover and reconcile after restart, resume or restart, and open the same session in Ghostty. |
| **M3 - Jira** | Optional read-only Jira Cloud with scoped tokens in Keychain, assigned issues, local search/filter, native descriptions, criteria and paginated comments. Treat issue content as untrusted; keep sessions usable offline. |
| **M4 - Git workspaces** | Optional site-scoped project/component mappings, preview and create local worktrees, restore saved associations independently of sessions, and guard explicit removal of clean, integrated trees. Keep branches. No fetch, push or merge. |
| **M5 - Workflows** | Optional task-scoped runs with editable YAML and Markdown, manual prompt handoff, versioned results, comparison, feedback, retries, approval gates and explicit advancement. Restore independently of Jira, Git and tmux. |
| **M6 - Agent lifecycle** | Opt-in, partial Codex and Copilot hook reports per live session. Show attention, source, age and unknowns independently of attachment. Check the exact workflow attempt's files, inputs and approvals without automating decisions. |
| M7 - Review and delivery | Review changes, tests and acceptance criteria together and prepare pull requests under developer control. |

[M5 examples](../README.md#use-a-workflow-optional) cover implement/verify,
investigation through approved implementation and verification, architecture
and design review, and investigation only. Freeform sessions remain the default.
Session reuse, model and effort are recommendations for manual handoff.
The developer decides whether results meet the criteria. Neither a turn
stop, model text, terminal exit nor a matching file hash proves acceptance.
See [M6 evidence and remaining manual checks](../.agent/m6-design.md).
