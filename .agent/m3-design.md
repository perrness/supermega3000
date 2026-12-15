# M3 design: read-only Jira Cloud

## Decisions before implementation

The user selected Jira Cloud with their own scoped API token and Atlassian
account email for this private, local build. This is **not** permission to
connect to a live tenant during development. Do not use Copilot's MCP
connection, read another program's credentials, or require an agent to run.
No Data Center support, backend, or new package dependencies.

- Use the [scoped token gateway](https://support.atlassian.com/atlassian-account/docs/manage-api-tokens-for-your-atlassian-account/)
  with [Basic auth](https://developer.atlassian.com/cloud/jira/platform/basic-auth-for-rest-apis/).
  Accept only a single `*.atlassian.net` site label over HTTPS. Look up its
  [Cloud ID](https://support.atlassian.com/jira/kb/retrieve-my-atlassian-sites-cloud-id/)
  **without** credentials. Authorize only fixed GETs under
  `https://api.atlassian.com/ex/jira/{cloudId}/rest/api/3/`. Refuse redirects,
  cookies, shared credentials and caching. Surface local errors, not remote
  bodies or request diagnostics.
- Validate [myself](https://developer.atlassian.com/cloud/jira/platform/rest/v3/api-group-myself/#api-rest-api-3-myself-get)
  before saving one site/account-scoped generic password in the
  [macOS Keychain](https://developer.apple.com/documentation/technotes/tn3137-on-mac-keychains).
  Keep the connection together there; pin the Cloud ID on restore. Delete on
  disconnect. The token requires `read:jira-user` and `read:jira-work`, not
  write or admin scopes. Expiry means reconnecting; this is not a distributable
  sign-in design. Atlassian recommends [3LO](https://developer.atlassian.com/cloud/jira/platform/oauth-2-3lo-apps/)
  for third-party apps and prohibits collecting customers' tokens. Its documented
  exchange requires a client secret; shipping one in a native binary is not safe.
- Use [enhanced search](https://developer.atlassian.com/cloud/jira/platform/rest/v3/api-group-issue-search/#api-rest-api-3-search-jql-get)
  with `assignee = currentUser()` and stable ordering. Follow `nextPageToken`,
  not legacy offsets or page length. Fetch only row fields. Keep one complete
  in-memory snapshot: more initial reads than server-side filtering, but instant
  key/summary/status filtering without sending user input as JQL. No disk cache
  or stale private issue text after failure, loss of access or disconnect.
- Resolve a unique visible custom field by exact name (default "Acceptance
  Criteria") or explicit ID against [field metadata](https://developer.atlassian.com/cloud/jira/platform/rest/v3/api-group-issue-fields/#api-rest-api-3-field-get).
  Never guess. Read [issue](https://developer.atlassian.com/cloud/jira/platform/rest/v3/api-group-issues/#api-rest-api-3-issue-issueidorkey-get)
  fields by immutable ID with `updateHistory=false`. Retain the entire
  description for inline criteria and explain missing/ambiguous fields.
  Page [comments](https://developer.atlassian.com/cloud/jira/platform/rest/v3/api-group-issue-comments/#api-rest-api-3-issue-issueidorkey-comment-get)
  newest first with explicit older-page loading (`startAt`, actual count,
  `total`). Flatten [ADF](https://developer.atlassian.com/cloud/jira/platform/apis/document/structure/)
  and plain strings into inert native text, sacrificing rich styling and
  embeds. No HTML, active links, prompt generation or terminal input.
- Preserve `LOCAL-01` through `LOCAL-03` exactly. For Jira, persist only a
  strictly framed SHA-256 digest of canonical Cloud ID and numeric issue ID
  in `@aw-task`. No key, account, field text, or extra local index. The opaque
  reference survives renames, but cannot recover a title offline. Always
  list sessions without a visible task in a separate fallback section.
  Do not change tmux ownership checks, attach semantics or terminal lifetime.
- Give Jira its own observable state and cancellable reads. Recheck relevance
  before publishing any result. Selection and filtering never start or stop
  a pane. Show native context in the idle area and on demand while attached.
  Route terminal editing only with actual terminal focus, including during a
  late attach; setup and filtering use native editors.

## Verification plan

Baseline: all 12 M2 tests passed on macOS 26.7.3, Swift 6.4 and tmux 3.8a.
Use synthetic HTTP responses and isolated credentials for mapping, trust
boundaries, failures, cancellation and restore. Exercise the visible app with
two private shells across filtering, refresh and offline reopening. Verify
focus and paste, PIDs and shell-local variables, then clean up only those
fixtures. Run `make test`, `make app` and `make run`. Keep live checks manual.

## Results on macOS 26.7.3 arm64

`make test` passed 25 tests (including the 12 baseline tests). `make app`
and `make run` succeeded. Launch Services reported the production bundle
finished launching with one on-screen window. Swift formatting, plist, JS
syntax and patch whitespace checks passed. The Command Line Tools linker
still warns about unused Xcode search paths.

The Swift tests use synthetic HTTP responses and an in-memory credential
store. A temporary in-process driver also hosted the real `WorkspaceView`
in visible windows across **three separate app processes**. It used a
fixture-only HTTP transport, unique Keychain service, private pasteboard,
disposable directory and private tmux root. No live Jira or agent access.

| Check | Observed |
| --- | --- |
| Setup and input isolation | Started a local Shell. Entered synthetic values with native editors, Select All and Paste in the site, email and secure token fields. Clicked Connect. The scoped Keychain item round-tripped. Search also kept keyboard input away from the attached pane, including a late resume. Terminal-focused Paste, Select All and Copy still worked. No fixture markers appeared in xterm, the pane, tmux options or server environment. |
| Assignments and context | Two assignment pages, key/summary and status filters, inert ADF, verified criteria and two comment pages. Native outline selection opened the preview without creating a process. Explicit Start created the second Shell. Loading feedback was moved out of selectable rows after an AppKit table reentrancy warning during refresh; the final runs were clean. |
| Session identity | Local PID `66683` held shell-local `alpha`; issue PID `66735` held `bravo`. Filtering, Detach/Resume, a renamed key, refresh, reassignment and switching preserved the processes. Reopening with the fixture online restored the saved connection and grouped the original issue session by ID. |
| Offline and cleanup | A fresh offline launch discovered both with zero clients. Resuming the fallback and local rows returned the same PIDs and values. Disconnect removed the Keychain item and left `66735` running. Stopping it through the controller left `66683` and `alpha` intact. Both test shells were then gone. Removed the driver, temporary bundle, private root and test artifacts. |

The driver delivered events and edit actions directly to the app's own windows
and used the controller for some actions. It did not have system keyboard
focus. This does **not** verify cross-application shortcuts, physical input,
the native folder panel, the Stop/Restart dialogs, Ghostty or provider
interaction on this build. The M2 tests cover isolated stop/restart behavior.

### Manual checks requiring the user

1. With permission, sign in **in the app** using the two read scopes in the
   [README](../README.md#connect-jira-cloud-optional). Verify your site allows
   tenant lookup and the scoped gateway. Compare assigned issues and status
   with `assignee = currentUser()` in Jira.
2. Inspect an issue with known criteria. Compare the displayed custom field ID
   or inline description, readable formatting, author and comment order,
   restricted visibility and older pages. No tenant-specific mapping or token
   permissions were verified against a live site.
3. With a disposable shell, try harmless text and physical Command-A/C/V in
   native fields versus the terminal. Check the folder picker and confirmation
   dialogs; use Copy Attach Command or Ghostty if installed. Quit and reopen
   online and offline, then disconnect and verify no connection on relaunch.
   Revoke the test token at Atlassian when finished.
