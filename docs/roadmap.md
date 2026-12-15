# Roadmap

Each milestone adds to a working local application. Future items are not
features of the terminal foundation.

| Milestone | Scope |
| --- | --- |
| **M1 - Terminal foundation** | Native window, placeholder tasks, working directory, one interactive shell or agent, local xterm.js, PTY and tmux client, explicit stop and dependency errors. |
| **M2 - Persistent agent sessions** | Manage multiple independent tmux sessions, switch and associate them with tasks, discover and reconcile after restart, resume or restart, and open the same session in Ghostty. |
| **M3 - Jira** | Optional read-only Jira Cloud with scoped tokens in Keychain, assigned issues, local search/filter, native descriptions, criteria and paginated comments. Treat issue content as untrusted; keep sessions usable offline. |
| **M4 - Git workspaces** | Optional site-scoped project/component mappings, preview and create local worktrees, restore saved associations independently of sessions, and guard explicit removal of clean, integrated trees. Keep branches. No fetch, push or merge. |
| M5 - Workflows | Editable YAML workflows and Markdown prompts, investigation and plan artifacts, inspection, revision, retries, approval gates and manual stage transitions. |
| M6 - Agent lifecycle | Investigate structured events, hooks and session capabilities per provider. Add reliable state and independent verification before any safe automated transitions. |
| M7 - Review and delivery | Review changes, tests and acceptance criteria together and prepare pull requests under developer control. |

Future workflow presets: implement/verify, structured investigation through
approved implementation, architecture-first design and review, investigation
only, and unrestricted freeform sessions. Each stage should declare its inputs,
outputs, model/effort where supported, session reuse policy and completion
criteria. Compose editable prompts from instructions, task context and prior
artifacts while respecting native repository instructions. Neither model text
nor a terminal exit alone proves acceptance.
