# From a project audit to a verified change

Open a repository in [supermega3000](../README.md#choose-a-repository).
You can start with a clean checkout and no ticket. If you already have a
change to review, go straight to [running checks](#run-checks).

| I want to… | Start here |
| --- | --- |
| Choose my skills and client | **⇧⌘I** → [Library](#set-up-library) |
| Work on an existing issue | **⌘K** → [Run Skill](#launch-a-skill) |
| Find a useful improvement | **⌘K** → [Analyze Project](#audit-a-project) |
| Act on a finding | **Project Health** → [Improve Project](#implement-one-finding) |
| Run tests and inspect failures | **⌘K** → [Open Verification](#run-checks) |
| Check acceptance criteria | **Review → Guide** → [Map Requirements](#review-each-requirement) |
| Prevent a repeat mistake | Select lines in **Review** → **⇧⌘L** → [Prevent Recurrence](#prevent-a-repeat-mistake) |
| See what changed since the last audit | **Project Health** → [Audit History and Reminders](#recheck-later) |
| Find the right CLI command | [Skill reference](#skill-reference) |
| Compare my skills with upstream | **Library** → [Upstream Updates](#review-upstream-updates) |

**Two actions to keep separate.** **Insert into Chat** pastes an editable
request into the active Codex or Copilot session. Press Enter in the terminal
to submit it. If the app can't verify the session, use **Copy Prompt**.
In Verification, **Execute** runs the commands you just reviewed and lets the
app capture the results.

## Set up Library

1. Press **⇧⌘I** and open **Project Profile**. Choose your preferred client.
   Use a skill's menu to **Pin to Project Profile**. Turn on **Suggested
   skills only** to filter the list.
2. To manage a personal [skills checkout](https://github.com/perrness/skills),
   choose **Choose Trusted Skills Checkout…** and select its Git root, for
   example `~/repos/skills`. Choose a checkout you trust to run installation
   and evaluation code.
3. In **Maintenance**, choose the client and any skills to skip. Use
   **Preview Installation**, inspect paths and conflicts, then **Apply
   Installation**. Start a fresh CLI session. Repeat for your other client
   if needed. Maintenance requires Python 3.11 or newer.
4. Check **Scan details** for missing definitions or broken links. Maintenance
   also shows local role settings and offers **Run Offline Evaluation** to
   test the skills checkout.

Profiles stay on this Mac. Worktrees of one repository share preferences.
Separate clones have separate profiles. Pinning affects app suggestions.
**Select for Sharing** records a local choice without publishing files.

## Launch a skill

Start `codex` or `copilot` in the project terminal. Press **⌘K**, choose
**Run Skill**, and search for a skill. Review the client and checkout.
Include issue fields only if you want them in the request. For example,
select `orchestrate` on a GitHub issue, include its acceptance criteria,
and enter this request.

> Implement the issue using its acceptance criteria as the scope. Reuse
> the selected worktree. Verify each criterion, get independent review,
> and resolve findings. Stop before committing.

Choose **Read-only** or **Stop after plan** for a narrower task. The launcher
passes the current workspace choice to `orchestrate`. To start elsewhere,
use the [Git controls](../README.md#choose-how-to-start) first. A new
worktree starts from a Git revision and leaves uncommitted edits behind.

## Audit a project

1. Press **⌘K** and choose **Analyze Project**. Leave the scope blank for
   the whole checkout or enter a directory such as `services/billing`.
2. Choose **Prepare Audit** (**⇧⌘Return**). Review the scope and revision,
   then submit the read-only `project-audit` request in your CLI.
3. When the agent confirms it saved the report, choose **Import JSON**
   (**⌃⌘I**) → **Import Saved Report**. Use **Choose JSON File…** for another
   local report file, or paste a report returned in the terminal and select
   **Import Pasted JSON**.
4. Check coverage first. An empty report can still have uninspected areas.
   Open a citation to read the relevant source. **Investigate** prepares
   a read-only follow-up. **Dismiss…** saves a local reason. Use
   **Dismissed → Restore** to bring a finding back.

If you switch branches or edit the checkout, prepare a fresh audit before
acting on stale findings.

## Implement one finding

Suppose the audit finds that retrying a publish request can create a
duplicate. Start with one acceptance check, such as “Two concurrent requests
for the same post call the publisher once.”

1. Choose **Select** on the finding. In **Improve Project**, reorder the
   checklist or **Exclude** anything you want to leave for later.
2. Fill in dependencies and unresolved decisions. Use **Generate Plan** to
   review a proposal before editing. Architecture and instruction findings
   can use `architecture-review` and `simplify-instructions`.
3. For a shared change, enter the approved proposal and each exact
   repository-relative file path on its own line. Check **Approve this
   proposal and these paths**, choose **Implement…**, then review and
   submit the prompt. For a personal setting, **Open Local-Only Profile**
   takes you back to Library without changing project files.
4. Use **Review Checkout** to compare the diff with the approved paths.
   Those paths are instructions to the agent. When the agent finishes or
   you cancel its work, choose **Release Implementation** to free the
   checkout for another handoff.

See [Project Health](project-health.md) for a disposable smoke-test example.

## Run checks

Press **⌘K** and choose **Open Verification** in the same task and checkout.
With no recipe, set the working directory to `.` for the repository root.
Enter the executable and arguments as a JSON array, then choose **Review
Manual Check**.

| Example | Arguments |
| --- | --- |
| This repository | `["make", "test"]` |
| Maven project with a wrapper | `["./mvnw", "test"]` |
| One example Maven test class | `["./mvnw", "-Dtest=QueueFlowTest", "test"]` |
| Node.js project with a test script | `["npm", "test"]` |

For individual test results, set **JUnit evidence subfolder** before
previewing the command. Use an existing directory such as
`target/surefire-reports` or `build/test-results`. The app compares reports
before and after execution. Old or byte-identical reports can leave the
result uncertain.

Check the command and working directory, then choose **Execute**. Expand a
report to inspect the exact case and failure. **Review Retry** prepares a
new run. **Investigate Run** prepares an agent prompt. **Copy for Terminal**
leaves execution and result collection to you.

Use **Choose Before** and **Choose After** for screenshots or **Import File**
for a log or recording. Imported files have unverified revision provenance.
**CI checks** can show a cached PR result for the same commit. A green CI
job alone cannot establish that a particular test ran.

### Make a check reusable

Use **Run Skill** to select `create-verification`. For the publishing
example, try this request.

> Preview a personal verification recipe for publishing a post, retrying
> a failed request and preventing duplicate publication. Find the existing
> commands. Include prerequisites, expected observations and cleanup.
> Show me the feature map before writing files.

After approving and installing the `verify-<project>` skill, keep its
`features.json` beside `SKILL.md`. Include the recipe in your profile if
you use pins, then **Refresh recipes** in Verification.

- **Run Selected** previews the named checks you ticked.
- **Run Relevant** previews the checks for the user journeys you selected.
- **Run All** previews every named check in the recipe.

Use `verify` for a one-off behavior check and `maintain-verification` when
project commands or journeys change. See [Verification](verification.md)
for evidence limits, log storage and other test frameworks.

## Review each requirement

1. Open **Review → Guide → Map Requirements**. Use the issue's criteria
   or enter your own. Submit the prompt and paste the returned JSON into
   **Import Guide**.
2. Under **Requirements evidence**, choose **Link Test or Journey**.
   For the duplicate-publishing example, select the exact concurrency
   test. If names repeat, choose the run, command, report and case.
3. Inspect **Open Report** or **Open Failure**. For a UI observation, use
   **Record Playtest** to capture what you saw, a blocker or an artifact.
4. Choose **Confirm evidence** or **Flag for follow-up**. Your decision
   stays separate from the observed result. **Rerun Relevant Checks**
   previews the original plan again.

**Unknown** means the available evidence doesn't establish the result.
**Stale** means the evidence no longer matches the current inputs. Run the
check again after edits and regenerate the guide if the criteria or reviewed
changes have changed. Keep the same session and Review visit while linking
evidence. See [Guided Review](../README.md#read-a-guided-review).

## Prevent a repeat mistake

Select the relevant diff lines and press **⇧⌘L** → **Prevent Recurrence**.
Describe both the failure and a case that should still work.

> Publish the same request only once. Two different posts must still be
> publishable at the same time. Propose a regression test for both cases.

The `correct` skill starts with a read-only proposal. To adopt it, open
**Prevention Evidence → Implement Selected Prevention**, specify the
safeguard and allowed files, then submit the separate request. Run the
check in Verification and compare its result with the original selection.

## Recheck later

Use **Re-audit** on an improvement and load the saved report with **Import
Focused JSON** → **Import Saved Report**. For older work, open **Project
Health → Audit History and Reminders**. Recheck a finding, a feature or the
previous scope. Use **Link Observed Check** to compare a failing case with a
later run.

An absent finding stays unknown until a complete recheck provides relevant
coverage and you confirm the evidence in **Review Resolution**. Set a
reminder for every 7 or 30 days, snooze for a day, or leave reminders off.
Reminders prompt you to start a check. They never run commands automatically.
See [audit history and reminders](roadmap.md#m8m12-local-workflow).

## Skill reference

These examples use Codex. In Copilot CLI, replace the leading `$` with
`/`. For example, type `/project-audit` to request an audit. Use the
app's **Prepare Audit** action when you want to import the result into
Project Health. It includes the request ID and checkout revision.

| Command | When to use it |
| --- | --- |
| `$project-audit` | Find gaps in how a project builds, runs and verifies changes. |
| `$architecture-review` | Decide which component should own a behavior. |
| `$simplify-instructions` | Review conflicting or repetitive project instructions. |
| `$orchestrate` | Coordinate implementation, verification and independent review. |
| `$create-verification` | Turn a user journey into a reusable project recipe. |
| `$verify` | Check a specific behavior and report what actually happened. |
| `$maintain-verification` | Check whether existing recipes still work. |
| `$correct` | Propose a safeguard against a recurring mistake. |
| `$finish-it commit only` | Commit the reviewed work locally. |
| `$finish-it` | Publish the completed work as a pull request. |
| `$finish-it merge` | Merge the existing task pull request when ready. |

## Review upstream updates

Open **Library → Upstream Updates → Open Report** with the weekly
`upstream-report` ZIP or a local `report.json`. You can inspect discoveries
and partial results even when the trusted checkout is unavailable.

For file comparisons, generate a matching preview in a clean personal
skills checkout separate from installed links. Choose **Import Review
Preview**, then **View Upstream Diff** or **Compare with Mine**. **Adapt
with Agent** prepares a prompt to copy into a separate skills session.

With a current report and matching preview, use **Mark Reviewed** to take
an eligible change, adapt specific files or skip this revision. **Defer**
keeps the item pending. **Export Handoff** saves your decision outside Git
checkouts. Follow the [upstream review steps](../README.md#review-upstream-skill-updates)
to inspect the candidate, verify it and apply it in the skills checkout.
Opening a report or exporting a decision leaves installed skills unchanged.
