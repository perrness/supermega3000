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
- Choose exactly which checkout and local base to review. See committed
  work apart from edits still on disk. Weigh test reports, plans and manual
  checks against individual criteria. Keep notes when the work changes,
  without carrying yesterday's decisions into a new review.
- Write and preview pull request text locally. Choose what to copy, where
  to paste it and whether to publish it outside the app.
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

**M7** puts Review in the same optional inspector as Workflow, beside the
live terminal. Connection, agent activity, saved file integrity, reported
test outcomes and developer acceptance answer different questions. Make
the source and limits of each visible. A matching file isn't a test pass;
a passing test isn't acceptance or permission to deliver.
See the [roadmap](roadmap.md).
