import SwiftUI

struct PullRequestsInspector: View {
    let controller: PullRequestsController
    let session: WorkspaceSession?

    private var activeSession: WorkspaceSession? {
        guard session?.id == controller.sessionID else { return nil }
        return session
    }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    if let session = activeSession, controller.viewer != nil {
                        sessionLinks(session)
                    }
                    feed
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
            }
        }
        .background { WorkspaceCanvas(surface: .sidebar) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Pull Requests")
    }

    private var toolbar: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                Text("Pull Requests").font(.headline)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                if let viewer = controller.viewer {
                    Text("@\(viewer.login)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .help("Signed in as @\(viewer.login)")
                }
                Button("Refresh Pull Requests", systemImage: "arrow.clockwise") {
                    Task { await controller.refresh() }
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .disabled(controller.loading)
                .help("Refresh Pull Requests")
            }

            Picker(
                "Repository scope",
                selection: Binding(
                    get: { controller.scope }, set: { scope in Task { await controller.setScope(scope) } }
                )
            ) {
                ForEach(PullRequestScope.allCases) { scope in Text(scope.title).tag(scope) }
            }
            .labelsHidden()
            .help("Choose which repositories to include on this Mac")

            Picker(
                "Pull request status",
                selection: Binding(
                    get: { controller.filter }, set: { filter in Task { await controller.setFilter(filter) } }
                )
            ) {
                ForEach(PullRequestFilter.allCases) { filter in Text(filter.rawValue).tag(filter) }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
        }
        .padding(14)
    }

    private func sessionLinks(_ session: WorkspaceSession) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Linked to \(session.nameAndProgram)")
                .font(.subheadline.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            if let summary = controller.summary {
                if controller.loadingLinks && summary.unavailable > 0 {
                    ProgressView("Checking linked pull requests…").controlSize(.small)
                } else {
                    Text(summaryText(summary))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                ForEach(controller.links) { link in
                    if let request = link.request {
                        row(request, session: session, linked: true)
                    } else {
                        HStack {
                            Text(controller.loadingLinks ? "Checking pull request…" : "Pull request unavailable")
                                .foregroundStyle(.secondary)
                            Spacer()
                            unlink(link.id, label: "unavailable pull request", session: session)
                        }
                        .padding(9)
                        .background(.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
                    }
                }
                if controller.linkError {
                    Button("Retry Linked Pull Requests") { Task { await controller.resolveLinks() } }
                        .controlSize(.small)
                }
            } else {
                Text("Link a pull request below to track it with this session.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Divider().padding(.top, 4)
        }
    }

    @ViewBuilder private var feed: some View {
        if let error = controller.error {
            Label(error.localizedDescription, systemImage: "exclamationmark.circle")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button("Retry") { Task { await controller.refresh() } }
        } else if controller.loading && controller.viewer == nil {
            ProgressView("Loading pull requests…").controlSize(.small)
        } else if controller.viewer != nil {
            Text(controller.filter == .open ? "Open pull requests" : "Merged and closed pull requests")
                .font(.subheadline.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            ForEach(controller.unlinked) { request in
                row(request, session: activeSession, linked: false)
            }
            if controller.unlinked.isEmpty, !controller.loading {
                Text(emptyMessage)
                    .foregroundStyle(.secondary)
            }
            if controller.loading {
                ProgressView("Loading more…").controlSize(.small)
            } else if controller.canLoadMore {
                Button("Load More") { Task { await controller.loadMore() } }
            }
            if controller.capped {
                Text("GitHub search shows up to 1,000 results per filter.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func row(_ request: GitHubPullRequest, session: WorkspaceSession?, linked: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text("\(request.repository.slug) #\(request.number)")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                Label(stateText(request), systemImage: stateIcon(request))
                    .font(.caption.weight(.medium))
                    .fixedSize()
            }
            Link(destination: request.url) {
                Text(request.title)
                    .font(.callout.weight(.semibold))
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .help("View \(request.repository.slug) #\(request.number) on GitHub")
            HStack(alignment: .top, spacing: 10) {
                Label(commentsText(request.comments), systemImage: "bubble")
                Text(request.updatedAt, style: .relative)
                    .accessibilityLabel("Time since last update")
                    .accessibilityValue(request.updatedAt.formatted(.relative(presentation: .named)))
                    .help("Updated \(request.updatedAt.formatted())")
                Spacer(minLength: 0)
                if let session {
                    if linked {
                        unlink(request.id, label: request.title, session: session)
                    } else {
                        Button("Link") { controller.link(request.id, to: session.id) }
                            .accessibilityLabel("Link \(request.title) to \(session.nameAndProgram)")
                            .help("Link to \(session.nameAndProgram)")
                    }
                }
            }
            .controlSize(.small)
            .font(.caption)
            .foregroundStyle(.secondary)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) { signals(request) }.fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading, spacing: 4) { signals(request) }
            }
            .font(.caption)
            if !linked, session != nil, controller.suggests(request) {
                Label("Matches the session’s branch", systemImage: "arrow.triangle.branch")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Color.accentColor)
            }
        }
        .padding(9)
        .background(.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
    }

    private var emptyMessage: String {
        if !controller.rows.isEmpty { return "All loaded pull requests are linked above." }
        if controller.canLoadMore { return "No matching pull requests on the loaded pages." }
        let scope = controller.scope == .personal ? "your repositories" : "accessible repositories"
        let state = controller.filter == .open ? "open" : "merged or closed"
        return "No \(state) pull requests in \(scope)."
    }

    @ViewBuilder private func signals(_ request: GitHubPullRequest) -> some View {
        status(
            request.unavailableSignals.contains(.review)
                ? ("Review status unavailable", "person.crop.circle", .secondary) : reviewSignal(request.reviewDecision)
        )
        status(
            request.unavailableSignals.contains(.checks)
                ? ("Check status unavailable", "minus.circle", .secondary) : checkSignal(request.checkState))
    }

    private func status(_ signal: (String, String, Color)) -> some View {
        Label {
            Text(signal.0).foregroundStyle(.secondary)
        } icon: {
            Image(systemName: signal.1).foregroundStyle(signal.2)
        }
    }

    private func unlink(_ id: String, label: String, session: WorkspaceSession) -> some View {
        Button("Unlink") { controller.unlink(id, from: session.id) }
            .controlSize(.small)
            .accessibilityLabel("Unlink \(label) from \(session.nameAndProgram)")
            .help("Remove this link from \(session.nameAndProgram)")
    }

    private func summaryText(_ summary: PullRequestsController.Summary) -> String {
        if summary.allMerged { return "All linked pull requests merged" }
        return [
            (summary.open, "open"), (summary.merged, "merged"),
            (summary.closed, "closed"), (summary.unavailable, "unavailable"),
        ].filter { $0.0 > 0 }.map { "\($0.0) \($0.1)" }.joined(separator: " · ")
    }

    private func stateText(_ request: GitHubPullRequest) -> String {
        switch request.state {
        case .open: request.isDraft ? "Draft" : "Open"
        case .closed: "Closed"
        case .merged: "Merged"
        }
    }

    private func stateIcon(_ request: GitHubPullRequest) -> String {
        switch request.state {
        case .open: request.isDraft ? "circle.dashed" : "circle.fill"
        case .closed: "xmark.circle"
        case .merged: "checkmark.circle.fill"
        }
    }

    private func commentsText(_ count: Int?) -> String {
        guard let count else { return "Comment count unavailable" }
        return count == 1 ? "1 comment" : "\(count) comments"
    }

    private func reviewSignal(_ state: String?) -> (String, String, Color) {
        switch state {
        case "APPROVED": ("Review approved", "checkmark.circle", .green)
        case "CHANGES_REQUESTED": ("Changes requested", "exclamationmark.bubble", .orange)
        case "REVIEW_REQUIRED": ("Review required", "person.crop.circle", .secondary)
        default: ("No review decision", "person.crop.circle", .secondary)
        }
    }

    private func checkSignal(_ state: String?) -> (String, String, Color) {
        switch state {
        case "SUCCESS": ("Checks passed", "checkmark.circle", .green)
        case "PENDING", "EXPECTED": ("Checks pending", "clock", .orange)
        case "ERROR", "FAILURE": ("Checks failed", "xmark.circle", .red)
        default: ("No checks reported", "minus.circle", .secondary)
        }
    }
}
