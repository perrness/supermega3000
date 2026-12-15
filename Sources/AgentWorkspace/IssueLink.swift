import Foundation

// Only provider identities can supply a workflow link. Never use URLs from issue content.
struct IssueLink: Equatable, Sendable {
    let source: WorkspaceTask
    let url: URL

    init?(github issue: GitHubIssue) {
        guard issue.number > 0, let url = issue.url else { return nil }
        source = issue.id
        self.url = url
    }

    init?(jira issue: JiraIssue, site: String) {
        guard JiraAccount.isValidSite(site),
            issue.key.wholeMatch(of: /[A-Za-z][A-Za-z0-9_]*-[1-9][0-9]*/) != nil,
            let url = URL(string: "https://\(site)/browse/\(issue.key)")
        else { return nil }
        source = issue.id
        self.url = url
    }

    var promptLine: String { "Issue: \(url.absoluteString)" }
}
