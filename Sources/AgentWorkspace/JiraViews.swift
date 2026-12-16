import SwiftUI

struct JiraSidebar: View {
    @Bindable var jira: JiraController
    let queueEmpty: Bool
    @ViewState private var setup = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            switch jira.connection {
            case .initial, .restoring, .forgetting:
                ProgressView("Accessing Keychain...").controlSize(.small)
            case .restoreFailed:
                Text(JiraError.keychain.message)
                Button("Retry Restore") { Task { await jira.restore() } }
            case .forgetFailed:
                Text("The saved account could not be removed. Unlock Keychain and try again.")
                Button("Retry Disconnect") { Task { await jira.disconnect() } }
            case .disconnected, .connecting, .saving:
                Button("Connect Jira Cloud...", systemImage: "person.crop.circle.badge.plus") { setup = true }
            case .connected:
                HStack {
                    Text(verbatim: jira.site ?? "").font(.headline).lineLimit(1)
                    Spacer()
                    Button("Refresh Issues", systemImage: "arrow.clockwise") { jira.refresh() }
                        .labelStyle(.iconOnly).buttonStyle(.borderless)
                        .help("Refresh active assignments").disabled(jira.loading)
                    Menu("Jira Account", systemImage: "person.crop.circle") {
                        Button("Disconnect and Forget", role: .destructive) {
                            Task { await jira.disconnect() }
                        }
                    }
                    .labelStyle(.iconOnly).menuStyle(.borderlessButton).fixedSize()
                    .help("Jira account")
                }
                HStack {
                    TextField("Search key or summary", text: $jira.query)
                        .textFieldStyle(.roundedBorder)
                        .disableAutocorrection(true)
                    if !jira.query.isEmpty {
                        Button("Clear Search", systemImage: "xmark.circle.fill") { jira.query = "" }
                            .labelStyle(.iconOnly).buttonStyle(.borderless)
                    }
                }
                if !jira.statuses.isEmpty {
                    Picker("Status", selection: $jira.status) {
                        Text("All active statuses").tag(String?.none)
                        ForEach(jira.statuses, id: \.self) { status in
                            Text(verbatim: status).tag(Optional(status))
                        }
                    }
                }
                if jira.loading {
                    ProgressView("Loading issues...").controlSize(.small)
                } else if let error = jira.listError {
                    Text(error.message).font(.callout).fixedSize(horizontal: false, vertical: true)
                } else if jira.visibleIssues.isEmpty {
                    Text(jira.hasAssignments ? "No matching issues" : "No active assignments")
                        .foregroundStyle(.secondary)
                } else if queueEmpty {
                    Text("All matching assignments are hidden").foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 3)
        .sheet(isPresented: $setup) { JiraSetup(jira: jira) }
    }
}

private struct JiraSetup: View {
    let jira: JiraController
    @Environment(\.dismiss) private var dismiss
    @ViewState private var site = ""
    @ViewState private var email = ""
    @ViewState private var token = ""
    @ViewState private var field = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Connect Jira Cloud").font(.title2.bold())
            Text(
                "Use a scoped API token with read:jira-user and read:jira-work. The connection is saved in your Mac's Keychain."
            )
            .fixedSize(horizontal: false, vertical: true)
            Form {
                TextField("Site", text: $site, prompt: Text("team.atlassian.net"))
                TextField("Atlassian email", text: $email)
                SecureField("API token", text: $token)
                TextField("Criteria field", text: $field, prompt: Text("Acceptance Criteria"))
            }
            .disableAutocorrection(true)
            .disabled(jira.connection != .disconnected)
            Text(
                "Optional: enter the exact custom field name or ID for acceptance criteria. Inline criteria stay in the description."
            )
            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let error = jira.loginError { Text(error.message) }
            HStack {
                if jira.connection != .disconnected {
                    ProgressView("Connecting...").controlSize(.small)
                }
                Spacer()
                Button("Cancel") {
                    jira.cancelLogin()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                .disabled(jira.connection == .saving)
                Button("Connect") {
                    jira.connect(site: site, email: email, token: token, criteriaField: field)
                    token = ""
                }
                .keyboardShortcut(.defaultAction)
                .disabled(jira.connection != .disconnected || site.isEmpty || email.isEmpty || token.isEmpty)
            }
        }
        .padding(24)
        .frame(width: 480)
        .interactiveDismissDisabled()
        .onChange(of: jira.connection) { _, state in
            if state == .connected { dismiss() }
        }
    }
}

struct JiraIssueView: View {
    let jira: JiraController

    var body: some View {
        if let issue = jira.issue {
            IssueReader(
                issue: issue.id, key: issue.key, title: issue.summary, status: issue.status,
                project: issue.project?.project.name, url: jira.issueLink?.url
            ) {
                if let details = jira.details {
                    IssueBody(blocks: details.description?.blocks ?? [])
                    Divider()
                    HStack {
                        Text("Acceptance criteria").font(.headline).accessibilityAddTraits(.isHeader)
                        if case .mapped(let id) = jira.criteria {
                            Text(verbatim: id).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    IssueBody(
                        blocks: details.criteria?.blocks ?? [],
                        placeholder: "\(jira.criteria.explanation) Check the description for inline criteria.")
                    Divider()
                    LazyVStack(alignment: .leading, spacing: 16) { comments }
                } else if let error = jira.detailError {
                    Text(error.message)
                    Button("Refresh Issues") { jira.refresh() }
                } else {
                    ProgressView("Loading details...").controlSize(.small)
                }
            }
        }
    }

    @ViewBuilder private var comments: some View {
        HStack {
            Text("Comments").font(.headline).accessibilityAddTraits(.isHeader)
            Text("Newest first").font(.caption).foregroundStyle(.secondary)
        }
        ForEach(jira.comments) { comment in
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Image(systemName: "person.crop.circle.fill").foregroundStyle(.secondary)
                    Text(verbatim: comment.author?.displayName ?? "Unknown author").fontWeight(.semibold)
                    if let created = comment.created,
                        let date = (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(created))
                            ?? (try? Date.ISO8601FormatStyle().parse(created))
                    {
                        Text(date.formatted(date: .abbreviated, time: .shortened))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                IssueBody(blocks: comment.body?.blocks ?? [], placeholder: "Comment text unavailable.", inLazyList: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 10))
        }
        if jira.loadingComments {
            ProgressView("Loading comments...").controlSize(.small)
        } else if let error = jira.commentError {
            Text(error.message)
            Button("Retry Comments") { jira.loadComments() }
        } else if jira.nextComment != nil {
            Button("Load Older Comments") { jira.loadComments() }
        } else if jira.comments.isEmpty {
            Text("No visible comments.").foregroundStyle(.secondary)
        }
    }
}
