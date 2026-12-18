import SwiftUI

struct RepositorySelector: View {
    let terminal: TerminalController
    let project: JiraProject?
    let choose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Repository").font(.caption.weight(.medium)).foregroundStyle(.secondary)
                Spacer()
                if terminal.repositoryTask != nil {
                    Button("New Session", systemImage: "plus") {
                        Task { await terminal.startRepository() }
                    }
                    .controlSize(.small).buttonStyle(.borderless)
                    .disabled(terminal.refreshing)
                    .help("Open a new terminal in the main checkout (⌘N)")
                }
            }
            HStack {
                if terminal.repository == nil && terminal.catalog.repositories.isEmpty {
                    Button("Choose Repository...", systemImage: "folder") { choose() }
                } else {
                    Menu {
                        Button("Open Repository...") { choose() }
                        if let project, let mapped = terminal.catalog.suggestion(for: project).repository {
                            Button("Jira suggestion · \(mapped.name)") { select(mapped) }.help(mapped.path)
                        }
                        Divider()
                        ForEach(terminal.catalog.repositories, id: \.path) { repository in
                            Button {
                                select(repository)
                            } label: {
                                if repository == terminal.repository {
                                    Label(repository.path, systemImage: "checkmark")
                                } else {
                                    Text(verbatim: repository.path)
                                }
                            }
                        }
                        Divider()
                        Button("No Repository") { Task { await terminal.selectRepository(at: nil) } }
                    } label: {
                        Label(terminal.repository?.name ?? "Choose Repository...", systemImage: "folder")
                            .lineLimit(1).truncationMode(.middle)
                    }
                    .menuStyle(.button)
                    .help(terminal.repository?.path ?? "Choose a recent repository or open another checkout")
                    Spacer(minLength: 0)
                    Button("Open Repository...", systemImage: "folder.badge.plus") { choose() }
                        .labelStyle(.iconOnly).buttonStyle(.borderless)
                        .help("Open repository (⌘O)")
                }
            }
            if let repository = terminal.repository {
                Text(verbatim: repository.path).lineLimit(1).truncationMode(.middle)
                    .font(.caption).foregroundStyle(.secondary).help(repository.path)
            }
        }
        .padding(12)
        .disabled(terminal.operation != nil || !terminal.catalogLoaded)
    }

    private func select(_ repository: LocalRepository) {
        Task { await terminal.selectRepository(at: repository.url, expecting: repository) }
    }

    static func choose(for terminal: TerminalController) {
        guard terminal.operation == nil, terminal.catalogLoaded,
            let window = NSApp.keyWindow, window.attachedSheet == nil
        else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.directoryURL = terminal.repository?.url.deletingLastPathComponent()
        panel.prompt = "Open Repository"
        panel.message = "Choose a trusted main Git checkout. GitHub issues load through gh for a github.com origin."
        panel.beginSheetModal(for: window) { result in
            guard result == .OK, let url = panel.url else { return }
            Task { await terminal.selectRepository(at: url) }
        }
    }
}

struct GitHubIssueControls: View {
    @Bindable var github: GitHubIssues
    let repository: LocalRepository
    let queueEmpty: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(verbatim: github.page?.remote.slug ?? repository.name)
                    .font(.callout.weight(.medium)).lineLimit(1).truncationMode(.middle)
                Spacer()
                if github.loading {
                    ProgressView().controlSize(.small)
                } else {
                    Button("Refresh GitHub Issues", systemImage: "arrow.clockwise") {
                        Task { await github.refresh(repository) }
                    }
                    .buttonStyle(.borderless).labelStyle(.iconOnly).help("Refresh open GitHub issues")
                }
            }
            if let error = github.error {
                Text(error.localizedDescription).font(.callout).fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(.secondary)
            } else if let page = github.page {
                if !page.issues.isEmpty {
                    TextField("Search GitHub issues", text: $github.query)
                        .textFieldStyle(.roundedBorder).disableAutocorrection(true)
                }
                if github.visible.isEmpty {
                    Text(page.issues.isEmpty ? "No open issues" : "No matching issues").foregroundStyle(.secondary)
                } else if queueEmpty {
                    Text("All matching issues are hidden").foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 3)
    }
}

struct GitHubIssueView: View {
    let issue: GitHubIssue

    var body: some View {
        IssueReader(
            issue: issue.id, key: issue.key, title: issue.title, status: "Open",
            project: issue.repository.slug, url: issue.url
        ) {
            GitHubDescription(markdown: issue.body)
        }
    }
}

private struct GitHubDescription: View {
    let markdown: String
    @ViewState private var blocks: [IssueBlock]?

    var body: some View {
        Group {
            if let blocks {
                IssueBody(blocks: blocks)
            } else {
                ProgressView("Formatting description...").controlSize(.small)
            }
        }
        .task(id: markdown) {
            // Parse just the selected issue, off the main actor.
            blocks = nil
            let parsed = await Task.detached { [markdown] in IssueBlock.markdown(markdown) }.value
            if !Task.isCancelled { blocks = parsed }
        }
    }
}
