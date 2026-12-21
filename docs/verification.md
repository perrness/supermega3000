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
run. The app waits for active verifications to stop when quitting. Verification
runs, branch switches and updates, new branches created in place at launch, and
managed worktree removal share a reservation for the checkout they use. If that
checkout is already reserved, wait for the active operation to finish and retry.

**Review Retry** opens a fresh command preview and produces a new run ID when
executed. **Investigate Run** opens an editable prompt for the selected checkout
and terminal.

Run summaries are session-local. Bounded stdout and stderr logs are stored on
this Mac under `~/Library/Application Support/Agent Workspace/Verification/<run-id>/`.
Logs may contain project output and should be reviewed before sharing.

Run the disposable local fixtures with
`make test TEST_OPTIONS="--filter Verification"`.

## JUnit reports and other evidence

Before reviewing a run, enter an existing checkout-relative **JUnit evidence
subfolder**, such as `target/surefire-reports` for Maven Surefire or
`build/test-results` for Gradle. Create the folder if the project has not run a
test yet. Use the smallest folder that contains the reports. Review the selected
folder alongside the commands before choosing **Execute**.

Another test framework can contribute by adding a JUnit XML reporter and
writing its UTF-8 reports to that folder. Use a `testsuite` or `testsuites` root,
give suites stable names, and supply the full case name and class name. Include
parameter labels in the case name. Supply durations in seconds with `time` and
record explicit `failure`, `error`, and `skipped` children. Finish writing the
reports before the command exits. Clean out previous reports before opening the
run preview if the reporter emits byte-identical reports on repeat runs.

Verification inventories the selected folder before and after each command
under the checkout reservation. It captures new or changed reports written
within that command's time window, including commands that exit with failures.
The report snapshots can still be inspected if files are subsequently removed.
Timestamp-only changes, missing files, incomplete inventories, malformed
reports, inconsistent report counts, duplicate identities and empty reports
appear as uncertain. A skipped-only run shows skipped cases. Concurrent writers
outside the app's reservation can affect attribution, so use a dedicated report
folder. Inventory limits are eight nested levels, 512 entries and 32 candidate
reports. Each report is limited to 1 MiB and 1,000 cases. The run capture limit
is 8 MiB and 2,000 cases. Failure detail excerpts are bounded. The XML reader
uses local bytes and disables external resolution and DTDs.

**Refresh Local Revision** compares the exact start and end Git revisions and
snapshot digests to the selected checkout, with the time of the comparison shown
in the inspector. Verification also rechecks them while the inspector is active.
Opening CI checks refreshes the local commit before displaying a match. A run against local changes can only describe those same
changes. The most recent completed run in the session remains available offline.

Use **Import File**, **Choose Before**, or **Choose After** to attach local
artifacts for inspection. Imported evidence has unverified revision provenance.
Each choice authorizes reading that file and retains its bytes in the session,
so moving the original afterward leaves the imported snapshot intact. A missing
file or link at import time is rejected. Imports are limited to 32 MiB per file.
The inspector displays bounded PNG and JPEG thumbnails and UTF-8 text excerpts
as plain text. Supported self-contained MP4 and MOV files up to 16 MiB have a
first-frame preview. Video previews use a temporary private copy, reject external
media references, and discard the temporary copy afterward. To inspect the full
video or other formats, use **Save a Local Copy** to write the captured bytes to
a location you choose and reveal that copy in Finder. **Clear Imported
Evidence** removes the session's imports. Run evidence and imports are in memory.

**CI checks** can display a previously observed PR rollup from the Pull Requests
inspector for the same GitHub account, session, head repository and commit. The
rollup includes its observation time. Verification can use the cache offline
and does not fetch PRs by itself. GitHub rollups do not show which tests ran or
cover uncommitted changes. **Agent activity summary** shows the local hook
status separately from all test outcomes.

**Copy Run Summary** includes the run ID, revision and result counts. It excludes
checkout and report paths, test names, artifacts, logs and failure details.

For a local inspector check, run a check that writes JUnit, expand its invocation
and report, and inspect the full parameterized test names and statuses. Edit a
tracked file, refresh the revision, and check that the run is marked stale.
Import two local screenshots using **Choose Before** and **Choose After**. Close
and reopen Verification in the same session to confirm the evidence is retained.
