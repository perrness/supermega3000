# Agent Workspace

Agent Workspace is a local-first macOS workspace for developers who already use
coding agents. It brings task context, a real terminal, plans and review evidence
together without becoming another agent, LLM client or cloud service.

## What the developer controls

- Choose a local directory and work directly in a shell, OpenAI Codex CLI or
  GitHub Copilot CLI. Keep the installed tools, subscriptions, sign-in, permission
  prompts, repository instructions and shell setup.
- Select an assigned Jira issue, inspect its context and choose a local
  directory or an isolated Git worktree. Repository mappings are suggestions.
  Issue text is data, not trusted instructions.
- Work freely in a terminal or choose an editable workflow. Inspect and edit
  prompts, approve or revise plans, and examine the diff and verification
  evidence. An agent's statement that it is finished is not an approval gate.
- Never implicitly update Jira, merge, push or delete branches, or discard a
  dirty or unmerged worktree.

## Product shape

Use a native sidebar for tasks and a focused workspace for the selected task.
Give the terminal most of the space. Add status, search, model and workflow
controls, artifacts and diff views only as they become functional. Keep native
navigation, typography, keyboard shortcuts and light/dark appearance.

Prefer deterministic local logic and Apple frameworks. Use Keychain for
app-owned credentials and system SQLite only when local records are needed.
Use provider-specific signals only where supported; terminal output is
not a protocol for agent state.

**M6** adds optional activity reports beside persistent sessions and independent
checks of saved workflow results. One terminal is visible at a time. Connection,
agent activity and workflow progress are separate. No provider orchestration,
automatic workflow decisions or automatic delivery of issue text.
See the [roadmap](roadmap.md).
