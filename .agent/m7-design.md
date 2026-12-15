# M7: review and local delivery

## Investigation before implementation (2026-12-15)

Clean `main` at `2e915bd`, the handover commit after M6 `b01fcc1`. No
additional tracked agent instructions. macOS 26.7.3 arm64, Command Line
Tools Swift 6.4, Swift Testing 2084, `/usr/bin/git` 2.54.0 (Apple Git-157),
tmux 3.8a, gh 2.106.1. **Baseline:** `make test` passed 57 tests in 11
suites. Existing linker warnings for missing Xcode search paths. Read the
[brief](m7-handover.md), [README](../README.md), [vision](../docs/product-vision.md),
[architecture](../docs/architecture.md) and [roadmap](../docs/roadmap.md).

### Where this fits

- [M1 investigation](investigation.md) / [plan](plan.md), [M2](m2-design.md):
  one `TerminalView` keyed by connection, not task. `WorkspaceDelegate.edit`
  checks actual focus. Rebuilding the detail view, pushing a new destination
  in place of the terminal, or selecting a task to inspect it could detach
  the client or redirect keystrokes. Reuse the optional native inspector
  column, not a dashboard or another WebKit view. No changes to PTY,
  tmux, launch, activity or edit routing.
- [M3](m3-design.md): join only by `WorkspaceTask.id`, never key or title.
  `JiraController` drops details on filter, refresh, access loss and
  disconnect. Show mapped criteria from the current visible task; the
  description is separate context, not an inferred checklist. No new
  requests or issue cache. The normal delegate restores Keychain at launch;
  don't run the normal GUI against real accounts to test this.
- [M4](m4-design.md): a saved checkout, manual launch folder, suggestion,
  home default and a live pane's original folder can all differ. Validate
  `WorkspaceStore` membership and `DirectoryID`s, main/common/admin
  directory, registration, **actual** branch and tip. The creation tip
  isn't today's base. `GitClient.changes` produces categories, not deltas.
  `SessionManager.status` also checks ancestry and runs working-tree status
  for M4. Don't repurpose it or weaken its removal gates. Reuse the
  argument, environment, timeout, stderr and pipe boundary in `GitClient`
  and `CommandOutput` outside the session actor.
- [M5](m5-design.md), [M6](m6-design.md): a task has many runs and panes.
  `WorkflowStore.open` validates the record but hydrates the **selected**
  run; don't switch that selection on disk to view a different run.
  `WorkflowRun.validate` checks input references and approvals;
  `readArtifacts` verifies exact bytes. A version is the saved run,
  accepted prefix and current attempt, not just a stage name. Retired
  approvals stay in History. Neither `WorkflowCheck`, an agent stop, a
  matching `verification.md`, nor a shell exit is a test or an acceptance
  decision. Reuse the owned file primitives, literal `WorkflowTextView`,
  scoped callbacks, revision checks and save-on-quit pattern.

## Research and probes

**D** = first-party documentation or installed manual/help; **O** =
observed with real tools here; **F** = synthetic input; **?** = not proven.
All repository experiments were in private disposable directories, no
remotes, disabled global/system config, hooks and protocols. No change to
the product repository's Git state. The commits and names below are fixtures.

### Git

- **D** [diff endpoints and raw grammar](https://git-scm.com/docs/git-diff),
  [merge-base](https://git-scm.com/docs/git-merge-base),
  [diff-tree](https://git-scm.com/docs/git-diff-tree),
  [diff-index](https://git-scm.com/docs/git-diff-index),
  [diff-files](https://git-scm.com/docs/git-diff-files). `A..B` compares
  tips; `A...B` compares a best common ancestor to B. Without `--all` a
  choice between multiple best ancestors is unspecified. Raw `-z` records
  separate modes, IDs, status/score and one or two unquoted names. A
  worktree destination ID can be all zeros. Don't parse patch headings.
- **O** Seed `c6601a8e5`, linked feature HEAD `40d26ed37`, independently
  advanced main `dd7c2eb53`. `merge-base --all` gave the seed. Two dots
  showed a *deletion* of the base-only file. Three dots and raw `diff-tree`
  did not. Both reported a rename and modification. `R100 NUL old name
  NUL :(exclude)*<LF><TAB>-x NUL` survived intact. Limiting the comparison
  to the literal new name alone turned the rename into an addition.
- **O** In the same worktree `MM both` hid three distinct patches:
  `before -> commit`, `commit -> staged`, `staged -> ondisk`. `diff-index
  --cached` also returned a binary addition, mode `120000` link and a
  deletion. `ls-files --others --exclude-standard -z` preserved a newline
  and tab. With `--ita-invisible-in-index`, the intent-to-add path was
  absent from the staged list and present as `A` in `diff-files`, even
  though `ls-files --stage` showed the empty blob. This flag is experimental.
  In another repo a real merge conflict produced `U`, three `M` entries
  at stages 1/2/3 and both `U` and `M` in `diff-files`. A fixture gitlink
  was `160000`, not a regular file.
- **D/O** [ls-files](https://git-scm.com/docs/git-ls-files) `-v` exposed
  an assume-unchanged file as `h`; `diff-files` then omitted it entirely.
  Before that, rewriting `ondisk` to `newest` and restoring the original
  nanosecond mtime produced **identical raw diff bytes** but a different
  SHA-256. The read commands left refs, index file hash, staged entries
  and working bytes unchanged. A Swift probe reproduced staged Git blob
  `809bde1a…` by hashing `blob <byte-count> NUL` and the exact bytes.
  Canonically equivalent accents compared equal as Swift strings but
  different as byte lines.
- **D** [Git environment](https://git-scm.com/docs/git),
  [config](https://git-scm.com/docs/git-config),
  [attributes](https://git-scm.com/docs/gitattributes),
  [cat-file](https://git-scm.com/docs/git-cat-file). Even porcelain
  `diff` can refresh the index. Avoid optional locks, auto refresh,
  replacement refs, inherited overrides, includes, external helpers,
  textconv, filters, filesystem monitors, lazy fetch and protocol access.
  Plain `cat-file blob <full-id>` doesn't request a conversion.
  **O** With both an external diff and a textconv driver set to `false`,
  `--no-ext-diff --no-textconv` produced the real hunk. `config --file
  --no-includes --name-only -z --list` exposed a configured clean filter
  without reading its value. `openat(..., O_NOFOLLOW_ANY)` refused a
  link; `fstatat(..., AT_SYMLINK_NOFOLLOW)` and `readlinkat` inspected
  the link itself. **?** Arbitrary concurrent writers, corrupted Git
  internals and other Git/filesystem versions are not a sandbox guarantee.

### Reports, origin and handoff

- **D** JUnit [6.1.3 reporting](https://docs.junit.org/6.1.3/advanced-topics/junit-platform-reporting.html)
  distinguishes event-based Open Test Reporting from per-root legacy
  XML. The latter is a convention, not a universal schema. Compare the
  [JUnit project's compatibility XSD](https://github.com/junit-team/junit-framework/blob/main/platform-tests/src/test/resources/jenkins-junit.xsd)
  and [Gradle XML options](https://docs.gradle.org/current/userguide/java_testing.html):
  one file may describe a single class; merged retries can contain
  `flakyFailure`, not `failure`. Logs/properties are not evidence of success.
- **O** `swift test --help` advertises `--xunit-output`. Ran an isolated
  SwiftPM library with three **F** tests (one passing, one deliberately
  failing with `<` and `&` in the message, one disabled). The real report
  had `<testsuites><testsuite name="TestResults" errors="0" tests="2"
  failures="1" skipped="1" ...>` and **three** testcases, `failure
  message=...`, `skipped` with body, fractional seconds including exponent
  notation. Filtering to the good case produced a plausible green file
  with no indication of the excluded cases. Skipped-only reported tests
  zero with **one** case; an unmatched filter reported zero and no cases.
  No Git identity, run start time or proof of coverage. Don't assume
  producer counters agree or that the filename represents a full suite.
- **D/O** Foundation [external entity policy](https://developer.apple.com/documentation/foundation/xmlparser/externalentityresolvingpolicy-swift.enum/never)
  and `shouldResolveExternalEntities = false`. With both, `XMLParser`
  accepted the real sample and rejected a truncated suffix, second root
  and duplicate attribute. The first two errors arrived **after** case
  callbacks. Never publish a prefix. Reject declarations of DTD/entities
  before parsing, require UTF-8, bound structure and never fetch content.
- **D** [in-toto Statement](https://github.com/in-toto/attestation/blob/main/spec/v1/statement.md)
  separates an immutable subject digest from what is asserted;
  [SLSA provenance](https://slsa.dev/spec/v1.2/provenance) describes
  where, when and how something was produced. Useful distinction, not
  a claim of implementing either. A digest of XML identifies XML, **not**
  the tested tree, author, command, environment or honesty of a report.
- **D** [GitHub comparisons](https://docs.github.com/en/pull-requests/reference/branches)
  use three dots and may hide files. A local base need not equal the
  hosted base. [Review guidance](https://docs.github.com/en/pull-requests/concepts/helping-others-review-your-changes)
  favors focus, context, review risks and evidence. [gh pr create](https://cli.github.com/manual/gh_pr_create)
  `--draft` creates a real PR and even `--dry-run` **may push**; confirmed
  in installed help. Don't invoke either. **O** Markdown with angle
  brackets, ampersand, blank lines and trailing newline round-tripped
  byte-exactly via [a unique AppKit pasteboard](https://developer.apple.com/documentation/appkit/nspasteboard/withuniquename()).
  **?** No host comparison, CI, real clipboard or remote action tested.

## Proposed design and alternatives

1. **One optional inspector.** Workflow and Review share the right column;
   never stack both beside xterm. Use native sections for Changes, Tests,
   Criteria and PR Draft. Keep a compact task/target and freshness header,
   expand for full paths, starting/current tips, branch or detached HEAD
   and merge base. Give hunks a larger selectable plain-text view. No
   polling when closed, focus requests or terminal calls. No repository
   prerequisite for the rest of the workspace.
2. **Explicit comparison.** Inspect this task's managed checkout or choose
   a trusted main checkout (no arbitrary `.git` pointer); confirm a named
   local branch from actual heads, not a typed revision. Only suggest the
   managed starting branch by name. Reconcile identity before reading;
   don't follow saved paths on relaunch. Resolve full IDs and require
   exactly one merge base. Refuse missing/unborn/ambiguous endpoints and
   changed target confirmation. No host or upstream guesses.
3. **Read-only deltas.** Bounded Git plumbing: raw NUL branch and cached
   records with rename detection, stage entries/flags, intent-to-add,
   non-ignored others. Use validated IDs, never shell interpolation or
   filename-based patch splitting. Refuse redirected storage/config and
   external execution. Compare index to actual no-follow disk bytes and
   executable bits, including untracked bytes in the snapshot. This costs
   more than trusting status but handles stat reuse. Raw EOL differences
   may be visible even if a clean filter would normalize them. Exclude
   ignored files explicitly. Flag conflicts, hidden flags, nested trees,
   submodule interiors, unreadable/large files and budget exhaustion as
   incomplete, not clean. Never open symlink targets. Show mode/rename
   changes without inventing a text patch.
4. **On-demand preview.** Compare bounded raw blob/disk byte lines using
   [Swift collection differences](https://developer.apple.com/documentation/swift/bidirectionalcollection/difference(from:))
   with context, ranges and `+`/`-`. Check disk bytes against the snapshot.
   This avoids temporary private files, per-path rename ambiguity, diff
   drivers and a patch parser. Not a patch to apply or a promise of Git's
   hunk alignment. Cap bytes and lines for worst-case edit distance. Show
   omissions for binary/unsafe text, special files and limits. Keep only
   visible content in memory; no persistent diff cache.
5. **Explicit one-file evidence.** Use Foundation streaming XML, not a
   general runner, terminal parser, CI connection or schema download.
   Support a bounded legacy suite or flat suites with named cases. Count
   cases and failures/errors/skips, cross-check aggregates, distinguish
   unsupported/partial, none, all skipped and unknown. Show suite, reported
   timing if present, failure details, local source, import time and digest.
   Don't retain logs or persist report text. Recheck the source and work
   snapshot, not just mtime. Reimport explicitly after loss; even unchanged
   results have **unknown tested checkout**. Developer notes about command,
   scope and manual checks are not parsed outcomes.
6. **Human assessment only.** Show mapped Jira lines and separate inline
   description, editable local criteria, and the chosen saved workflow
   version's stage criteria with their sources. Explicitly select an
   active chain by run/current attempt; show exact producers, approval vs
   acceptance, submitted plan, verification and any other named results,
   drafts, missing inputs and changed bytes. Retired attempts stay in M5
   History. Do not mutate the workflow record. Assess each criterion
   individually with notes. New or changed versions start unverified;
   stale decisions and orphan notes remain readable, not applicable.
7. **Scope and freshness.** SHA-256 over unambiguous bytes for task,
   physical checkout identity, branch, chosen base name and tip, HEAD,
   merge base, index, group records and working/untracked modes/content.
   Bind decisions additionally to the visible Jira sources, selected
   workflow revision and attempt/file state, imported report version,
   note and review visit. Re-read off main while visible and before
   handoff. Invalidate on drift or uncertainty, never silently relabel an
   old report. Check generation/visit after suspensions, including file
   panels, saves and copy. A refresh isn't a new test run or an approval.
8. **Local drafts.** Start with neutral Markdown sections (scope, changes,
   verification, risks, open questions) and an explicit title editor,
   not generated summaries or interpolated issue/agent text. Flag
   local-only work, coverage gaps and stale evidence beside the preview.
   Copy title or body exactly, only on a deliberate action after recheck.
   No links launched, commands, writes to checkout, PR publication or
   workflow transitions. Use small versioned, locked, atomically replaced
   task JSON under private app support, keyed further by confirmed checkout,
   branch/detached and base name. Keep deliberate selection metadata,
   developer edits and fingerprints, never automatic excerpts. Recover
   without running Git against a saved path. Preserve drafts on refresh,
   task switch, loss and relaunch. Compare revisions, debounce and flush,
   retain failed saves in memory with retry/confirmed discard. Defer quit
   for both stores. No database, new package or cross-store transaction.

**Worked example.** A developer tests dirty H/I/W and imports R while
reviewing against B. Record R's bytes and observation of B/H/I/W, **not**
that R proves W was tested, and especially not that only H passed. Base
moves to B2 with the same merge base. An agent edits W to W2 at the same
path and size; status is still MM. Both the tip and byte fingerprint
differ. Stop counting the old decisions; keep notes and PR prose, require
refresh and flag R stale. Switching to a different task during refresh
invalidates that request and any pending preview. Returning or relaunching
does not resurrect a decision. A retry with identical artifact bytes still
has a different attempt. Re-select and re-assess explicitly.

## Critical evaluation before implementation

- Don't build a Git client, provider harness, file watcher graph or trust
  protocol. One bounded local comparison, optional report, optional saved
  version and deterministic editor suffice. Whole-tree reads are the main
  cost: bound path/file/total bytes, throttle visible checks and refuse a
  current verdict on incomplete reads. Don't make a slow read delay Resume.
- The wrong checkout is worse than an unavailable one. No substitution
  on failure. Force new confirmation for a changed branch/identity. A
  merge base alone misses moving tips. Timestamps, short IDs, Swift string
  equality and status letters are insufficient. No filesystem transaction
  spans Git, XML, workflow and outside writers; show as-of times, recheck
  and fail closed, never promise continuous or authenticated evidence.
- Parsing is not provenance. A filtered green run, forged completion,
  malicious attributes, suppressed retries, unsupported status or truncated
  suffix must not become a passing claim. Avoid a global green check.
  Make source loss obvious even when underlying notes are still intact.
- Storing everything would leak issue text, logs and code; storing nothing
  loses decisions and draft edits. Keep explicit edits local and plaintext,
  warn before copy. Never replace dirty text with a refreshed template,
  stale load, alternate writer or newly selected task. Recovery must work
  when there is no pane, issue, workflow or usable checkout.
- A narrow inspector with deep disclosures can hide the important failure.
  Keep freshness visible across tabs; use labels, selectable source, an
  expanded patch view, ordinary native buttons and the existing min-width
  constraint. Verify focus, layout and real pane lifetime, not just models.

## Ordered implementation and verification plan

1. Extend the Git read boundary; add target, comparison, bounded file and
   hunk readers. Exercise real main and linked repos: diverged/missing
   base, detached state, mixed/hostile names, renames, hidden and special
   entries, conflicts, same-size drift, no helper execution. Compare refs,
   index blobs and disk bytes before/after.
2. Implement XML import and saved workflow evidence reads. Exercise the
   real Swift reports above and synthetic failure/error, mismatched,
   unsupported, oversized, linked and malformed files. Verify no implicit
   success, workflow selection change or advancement.
3. Implement scoped criteria, review storage, refresh/invalidation and
   explicit copy. Test task, checkout, base and attempt changes, stale
   callbacks, file loss, edits during save, conflicts, quit/reload, exact
   private clipboard bytes and absence of automatic private excerpts.
4. Integrate inspector, offline navigation, save recovery and quit handling.
   Run the focused tests then `make test`, `make app`, Swift formatting,
   bundle/plist and patch checks. Keep M1-M6 tests and removal guards.
5. Run isolated `make run` following [M6](m6-design.md#visible-app-interaction):
   distinct bundle and disposable build, private home, support, providers,
   pasteboard, sockets, synthetic Jira and in-memory credentials. Exercise
   native controls beside a real shell, managed and manual comparisons,
   hunks, XML, criteria, stale external edits, exact copy, switching,
   pending edits, quit and offline relaunch. Compare PIDs, shell-local
   state, Git contents, workflow decisions and removal protections.
6. Clean only task-owned fixtures. Update README, product vision, roadmap,
   architecture and this record with final limits, deviations, observed
   results and unverified checks. No product commit or publication.

## Implementation record

The investigation, proposal, critique and plan above preceded the code.
See [Review usage](../README.md#review-changes-and-prepare-a-pr-optional)
and [architecture and bounds](../docs/architecture.md#review-and-local-handoff).
No new dependency, service, credential, workflow schema or terminal protocol.

- **Target and snapshot.** `ReviewGit` reuses the M4 identities and Git
  process boundary, not its status categories. A manual target must be a
  trusted main checkout. Linked worktrees require the saved association.
  Compare only after inspection and local base selection. Refresh follows
  the same branch and named base to new tips, not a replacement checkout
  or a different branch. `ReviewDisk` hashes actual contents, including
  non-ignored untracked files, rather than trusting Git's stat cache.
  Ignored files are outside this review, **not** outside M4 removal checks.
- **Incomplete vs omitted.** A conflict, hidden index entry, submodule
  working tree or failed disk read makes the comparison incomplete. A
  known blob or observed file can instead have a complete identity but
  no safe text preview. For example, a 300 KiB text file fits the disk
  budget but not `ReviewPatch`'s 256 KiB per-side limit. The UI retains
  the path, change and available IDs and explains the omission. The
  selectable display is neither a patch to apply nor a hosted PR preview.
- **Evidence.** One temporary `ReviewReport`, one optional saved workflow
  version and current Jira context. `WorkflowStore` checks the chosen
  run's accepted prefix and current attempt on a copy. Its revision covers
  the task's whole run record: even another saved run changing can require
  reselection. A Jira detail reload gets a fresh identity even if the
  text looks identical. These conservative invalidations cost an extra
  review rather than carrying decisions across versions.
- **Decisions.** The active inspector checks again on activation, about
  five seconds after each check, and before assessing, previewing or
  copying. Superseded reads cannot install a new scope. The current
  decision for each criterion starts **Unverified**. Editing that item
  or its evidence note resets it. Changing the comparison, manual
  verification notes, selected evidence or visit retires previous
  decisions. Refresh alone cannot make old evidence current. Parsed
  failures and skips remain visible; they don't decide for the developer.
- **Recovery and handoff.** `ReviewStore` saves intentional edits and
  comparison metadata outside the checkout. No automatic source excerpts.
  Local criteria are limited to 4 KiB each and evidence notes to 8 KiB
  each. Save after 350 ms of inactivity and flush on departure. Quit
  waits for both review and workflow edits. On a revision conflict keep
  the in-memory version available to preserve before explicit discard.
  Offline recovery does not run Git. Copy rechecks the exact preview,
  evidence and saved revision, then writes only the chosen string. The
  surrounding gap summary never becomes part of the PR text.

## Verification on macOS 26.7.3 arm64

### Automated and packaged checks

**O** `make test` passed **75 tests in 14 suites**, including the 57
baseline tests. The 18 additions use Swift Testing:

- [ReviewGitTests](../Tests/AgentWorkspaceTests/ReviewGitTests.swift)
  (7): real disposable main and linked checkouts, divergent history,
  moving and missing bases, unrelated roots, detached HEAD, mixed edits,
  rename with pathspec syntax and control characters, intent-to-add,
  staged deletion plus untracked replacement and unmerged index stages.
  Compared refs, index bytes, staged entries, working and untracked bytes
  before and after reading all four groups. Verified distinct hunks,
  same-size drift with restored mtime, byte-distinct Unicode and final
  newlines. Tested links, binary and oversized files, gitlinks, hidden
  flags, redirected and busy storage. The configured helper marker
  wasn't created.
- [ReviewReportTests](../Tests/AgentWorkspaceTests/ReviewReportTests.swift)
  (5): Swift Testing output samples from the disposable package above,
  including the skipped-count discrepancy and a filtered single case.
  **F** Additional multi-suite, error, skip, log, counter, malformed,
  unsupported, DTD and oversized inputs. Observed counts, timing and
  bounded case details; no success inferred from log text or a valid
  prefix. Changing, removing or linking the selected file invalidated it.
- [ReviewControllerTests](../Tests/AgentWorkspaceTests/ReviewControllerTests.swift)
  (6): exercised local storage and a private AppKit pasteboard, stale
  copy, report loss, index-only changes, criterion edits, offline recovery,
  task/checkout/base isolation, late refresh and competing writers.
  **F** A submitted `verification.md` saying "all tests passed" alongside
  an approved plan produced **no** parsed report or positive assessment.
  Replacing the plan or retrying the stage invalidated the selected
  evidence. Review didn't change the saved run selection or revision.
  Checked that the review JSON didn't acquire the case name, XML path
  or working-file sample.

**O** Strict `swift-format` lint on changed Swift files and `make app`
passed. Checked the bundle plist and compared the executable and resources
with their inputs. The existing Command Line Tools linker warnings about
missing Xcode search paths remain.

### Visible app interaction

**O** Used an isolated `make run` build with a distinct bundle ID,
disposable home, app support and provider directories, private tmux
socket and unique pasteboard. Exercised the visible native inspector
beside a real shell. **F** Jira data and credentials were isolated
fixtures; the XML was local sample output, not tests of the changes
under review. Supplied fixture URLs instead of driving the system
checkout and XML panels. No fixture wiring ships in the product.

1. Inspected a managed worktree and a separate manually specified
   detached checkout. Opened changes and hunks across the four groups.
   The live zsh pane kept its PID through inspector use, resizing and
   task switching. Review sent no input to the terminal.
2. Exercised report import, mapped and local criteria, explicit assessment
   and selection of saved workflow evidence with an approved plan.
   Edited the local PR text, previewed it and checked exact title and
   description copies on the private pasteboard. No automatic handoff.
3. Rewrote a reviewed file externally with the same size and restored
   its modification time. The previous observation became stale. After
   refresh, switching tasks, quitting and reopening offline, recovered
   draft text and notes without restoring a current assessment.
4. The dirty, unmerged worktree still could not be removed through M4.
   M5 approvals and workflow state stayed unchanged. Independent Git
   checks found unchanged refs, indexes, staged blobs and working and
   untracked contents apart from the deliberate external edit. The
   private tmux server exited and the disposable labs were removed.

### Limits and remaining manual checks

**?** This is a bounded observation, not a filesystem transaction. A
writer can change a file between checks. Large or unconventional checkouts
can exceed the limits; normalized Git content may differ from disk. No
report authenticates the command, environment, coverage or tested bytes.
No live Jira, normal Keychain restore, signed-in provider, CI, real remote,
hosted comparison or publication was used to establish these results.

Still check the native file panels and permission prompts, VoiceOver,
physical keyboard navigation, IME, appearance on the intended displays,
cross-app copy with harmless text and other supported macOS/Git versions.
The private pasteboard check establishes exact strings, not how a hosting
site renders them. No commit or PR was created in the product repository.
