---
name: orchestrate
description: Coordinate a software change from a grilling session through specialist subagents and independent review. Use for nontrivial implementation requests or an explicit end-to-end workflow.
---

# Orchestrate

If the launching prompt directly supplies an `external_phase_assignment`
object, this session is one assigned phase of an external runner. Follow that
phase's skill and the [phase contract](references/external-phase-v1.md), and
stop reading here.

The main chat uses the selected session model and reasoning effort to lead
the workflow. It owns the interview, brief, specialist dispatch, decisions,
verification and final answer. A delegated specialist follows only its
assigned phase and returns to the main chat. Keep coordination in the main
chat even if the retired `orchestrator` role is still installed.

## Intake in the main chat

1. Determine the endpoint before choosing a route. For a standalone interview,
   investigation, design, plan or review, use only that skill and stop. For a
   workflow ending at investigation, design or planning, grill first and run
   the full sequence only through that phase, even for a small change. No
   implementation is authorized by a plan or approval recorded on disk alone.
2. Prefer the user's explicit mode, then the mode already settled for this
   task. Otherwise, in the task repository, read the personal default with
   `git config --local --get skills.orchestrationMode`. Accept only
   `supervised`, `balanced` or `autonomous`. If unset or outside Git, use the
   applicable project `AGENTS.md` default, then **autonomous**. If the value
   is invalid or the lookup unexpectedly fails, clarify before editing.
   A personal default never overrides mandatory project approvals.
   While choosing a workspace, treat
   the current checkout's default or fallback as provisional. Use it for the
   autonomous mechanical shortcut only if the edit will stay in that
   checkout. The endpoint limits every mode.

   | Mode | Route and gates |
   |---|---|
   | **Supervised** | Run all five phases. Present each phase's result and wait for the user's approval before the next phase, including before independent review, repairs and rechecks. |
   | **Balanced** | Always plan, including mechanical changes. For simple changes use planning, implementation and independent review. Use all five phases for larger or risky changes. Present the plan and wait for the user's approval before implementation, then verify, review and repair within the approved scope. |
   | **Autonomous** | For an unambiguous mechanical edit, use `implement` directly with a focused check and no workspace question, interview, delegation or artifacts unless explicitly requested. For a small local behavior change with a clear solution, use implementation and independent review. For larger or risky changes, run all five phases. Continue within the authorized scope. |

   Honor an explicit full workflow request within the endpoint. Supervised
   and balanced delivery stop for human review after independent review and
   any authorized repairs and checks. Skipping intake questions leaves phase
   approvals in effect. No mode authorizes committing, pushing, publishing
   or merging. Leave those actions to a separate explicit request.
3. For a new coordinated change, honor the workspace already selected by the user or
   session harness. Reuse a session worktree (for example from
   `codex --worktree` or `copilot --worktree`) even if the harness reused an
   existing path. Avoid creating another worktree inside that workflow.
   A current directory alone gives no evidence of a prior workspace choice.
   If no workspace was selected, ask this first, using the current branch
   name or indicating a detached HEAD.

   > Should I work here on `<current-branch>` or create a separate worktree
   > on a new branch from `main`?

   Wait for the answer before the interview, Git changes, edits or specialist
   dispatch. Reuse the chosen workspace for follow-ups and repairs. Skip the
   question for read-only requests. If the user explicitly skips all questions
   without choosing a workspace, stay in the current checkout.

   - **Current checkout** — work in place on the existing branch or HEAD.
   - **New worktree** — create it from local `main` with
     `git worktree add -b <new-branch> <new-path> refs/heads/main`.
     Leave the original checkout untouched and resolve setup failures
     before editing.
4. For each task repository, record workspace identity, applicable instructions
   and existing edits using the [workspace record](references/coordination.md#workspace-record).
   Before recording the task mode or dispatching, resolve any provisional
   mode using the selected checkout's local Git setting, project default
   and fallback in step 2. Preserve an explicit user choice or an already
   settled task mode. Keep the resolved mode in the brief for follow-ups.
   Classify by consequences, even for a one-line diff. Use the larger or risky
   route for new features, uncertain causes, interacting components,
   consequential design choices and high-risk changes such as access rules,
   persisted data or public contracts. Escalate when inspection reveals a
   wider impact.
5. For nontrivial changes and workflows ending at a read-only phase, run
   `grill-me` after workspace selection.
   Use `grill-with-docs` only if the user requested it or asked to document
   interview decisions.
   Ask one question with a recommendation and wait for the answer. Resolve
   consequential choices before dispatch. Reuse a completed interview for
   the same task or honor an explicit request to skip questions. Do not
   reapprove an unchanged decision or write workflow notes by default.

## Coordinate and finish

Use [coordination](references/coordination.md) to dispatch fresh specialists
directly and manage each phase. Keep the selected mode and route, workspace records,
interview doc edits, verification expectations and exact authorizations in
the brief. Resolve factual questions directly and bring any remaining
decisions to the user with evidence and a recommendation. Resume from the
affected phase with the updated brief.

Inspect the final changes including new files, check them against the brief
and check verification freshness with `verify`. Compare the checkout, revision
and local changes against the intended final inputs and confirm the exact
acceptance cases in the evidence. Run missing or stale checks within the
current phase and authorization, or report the gap. Preserve independent review.
For changes, report the worktree path and branch. Summarize what changed,
important decisions, checks and outcomes, review findings and fixes, and
remaining limitations.
Identify any unavailable role or independent review. Never describe inline
work as delegated.
