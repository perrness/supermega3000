# Agent Workspace

Agent Workspace is a local-first macOS workspace for developers who already use
coding agents. It brings task context, a real terminal, plans and code review
together without becoming another agent, LLM client or cloud service.

## What the developer controls

- Open a Ghostty terminal in the workspace for a repository or issue.
  Run `codex` or `copilot` in the shell, add tabs for other commands and
  see agent activity across tabs. Keep the installed tools, sign-in,
  permissions, repository instructions and shell setup.
- Keep Jira assignments alongside the selected repo's open GitHub issues.
  Work with or without an issue. Keep sessions and saved work separate for
  each local checkout, even when the same issue spans several repos.
- Stay on the current branch, switch branches, create a branch in the main
  checkout or open an isolated worktree beside it. Choose a local base or
  explicitly fetch the latest from origin. Preview the path and branch before
  starting. Treat issue text as untrusted and repo mappings as suggestions.
- Work freely in a terminal. Browse, edit and copy example prompts in any
  order. Optionally mark the current stage for each session so you can see
  where you left off without submitting responses or tracking results.
- Review uncommitted work in a continuous diff alongside the same running
  session. Jump to files across repositories without switching sessions.
  Select lines to add their source references to the current agent prompt,
  or copy an excerpt for use elsewhere. Control when the question is sent.
- Never implicitly update an issue, merge, push or delete branches, or discard a
  dirty or unmerged worktree.

## Product shape

Use a native sidebar for the repo selector, issues, tasks and live sessions.
Give the terminal most of the space. Add status, search, model and workflow
controls, artifacts and diff views only as they become functional. Keep native
navigation, typography, keyboard shortcuts and light/dark appearance.

Prefer deterministic local logic and Apple frameworks. Use Keychain for
app-owned credentials and system SQLite only when local records are needed.
Use provider-specific signals only where supported; terminal output is
not a protocol for agent state.

Review tracks the current checkout as you edit, stage and commit. Keep
the source of each change visible so a partially staged file can be read
in context. Preserve the live terminal and open workflow when switching views.
See the [roadmap](roadmap.md).
