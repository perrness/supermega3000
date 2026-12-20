# Local verification

Open a repository or select one of its saved worktree sessions. Use
**Workspace → Open Verification** or search for **Open Verification** in the
command menu. The inspector uses the selected checkout and its Library profile.

Install a project recipe using `create-verification` from the skills repository.
Keep its version 1 `features.json` beside `SKILL.md` in the installed
`verify-<project>` skill. If your Library profile has pins, include the recipe
among them. Refresh recipes after changing the installation or profile.

- **Run Selected** reviews the named checks you selected.
- **Run Relevant** reviews the checks referenced by your selected journeys, in
  journey order, running each named check once.
- **Run All** reviews every named check, starting with the checks referenced by
  all journeys in journey order and then any remaining checks alphabetically.

Check the prerequisites and setup notes, then review the individual arguments,
working directories and executable paths. Complete setup separately and choose
**Execute** to observe the commands in the app. Bare executable names use the
app’s PATH. Enter an absolute executable path in a manual check if your tool
is available only in your terminal environment. For a manual check, supply a
JSON argument array and a checkout-relative working directory. **Copy for
Terminal** copies a shell command to paste into an existing terminal. Results
from that terminal are unobserved.

Each observed run records the checkout and Git identities at the two endpoints.
This compares the index, working tree and non-ignored untracked files through
the app’s Review Git reader. Ignored inputs, external configuration, and edits
restored between snapshots can affect execution without appearing in that
comparison. Changed inputs make the evidence stale. Incomplete snapshots and
missing exact journey observations leave conclusions unverified. A zero exit
reports the command status. Journey outcomes require evidence of the expected
observation.

**Cancel Run** stops the check’s process group. You can cancel from another
session in the same checkout. Results stay with the session that started the
run. The app waits for active verifications to stop when quitting. A run reserves
its checkout against concurrent Verification runs and managed worktree removal.

**Review Retry** opens a fresh command preview and produces a new run ID when
executed. **Investigate Run** opens an editable prompt for the selected checkout
and terminal.

Run summaries are session-local. Bounded stdout and stderr logs are stored on
this Mac under `~/Library/Application Support/Agent Workspace/Verification/<run-id>/`.
Logs may contain project output and should be reviewed before sharing.

Run the disposable local fixtures with
`make test TEST_OPTIONS="--filter Verification"`.
