import Foundation
import Observation

extension WorkspaceTask {
    func issueKey(jira: [JiraIssue], github: [GitHubIssue]) -> String? {
        let source = self.source
        if isJira { return jira.first { $0.id == source }?.key }
        if isGitHub { return github.first { $0.id == source }?.key }
        return nil
    }

    func sidebarLabel(jira: [JiraIssue], github: [GitHubIssue]) -> String {
        if isRepository { return "Repository" }
        guard let key = issueKey(jira: jira, github: github) else { return shortLabel }
        return isGitHub ? "GitHub \(key)" : key
    }
}

@MainActor
@Observable
final class HiddenTasks {
    private static let key = "hiddenSidebarTasks"
    private let defaults: UserDefaults
    private var tasks: Set<WorkspaceTask>

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        tasks = Set((defaults.stringArray(forKey: Self.key) ?? []).compactMap(WorkspaceTask.init(metadata:)))
    }

    // An issue follows its provider identity. Local work belongs to one checkout.
    private func identity(_ task: WorkspaceTask) -> WorkspaceTask {
        task.isIssue ? task.source : task
    }

    func contains(_ task: WorkspaceTask) -> Bool { tasks.contains(identity(task)) }

    func hide(_ task: WorkspaceTask) {
        tasks.insert(identity(task))
        persist()
    }

    func restore(_ task: WorkspaceTask) {
        tasks.remove(identity(task))
        persist()
    }

    private func persist() {
        defaults.set(tasks.map(\.id).sorted(), forKey: Self.key)
    }
}

struct SidebarTasks {
    struct Row: Identifiable {
        // Keep the row stable across checkout changes. Actions use the full scoped task.
        var id: WorkspaceTask { task.source }
        let task: WorkspaceTask
        let key: String
        let title: String
        var status: String?
    }

    struct Issues {
        let rows: [Row]
        let count: Int

        @MainActor
        init<I: Identifiable>(
            _ matches: [I], hidden: HiddenTasks, selected: WorkspaceTask, expanded: Bool, row: (I) -> Row
        ) where I.ID == WorkspaceTask {
            let available = matches.filter { !hidden.contains($0.id) }
            count = available.count
            if expanded || count <= 3 {
                rows = available.map(row)
            } else {
                var preview = available.prefix(3).map(row)
                if let current = available.dropFirst(3).first(where: { $0.id == selected.source }) {
                    preview.append(row(current))
                }
                rows = preview
            }
        }
    }

    let assignments: Issues
    let issues: Issues
    let hidden: [Row]

    @MainActor
    init(
        terminal: TerminalController, jira: JiraController, github: GitHubIssues, savedTasks: [WorkspaceTask],
        hiddenTasks: HiddenTasks, allJira: Bool = false, allGitHub: Bool = false
    ) {
        let repository = terminal.repositoryTask
        let currentGitHub = github.repository == terminal.repository
        assignments = Issues(
            jira.visibleIssues, hidden: hiddenTasks, selected: terminal.task,
            expanded: allJira || !jira.query.isEmpty, row: { Self.row($0, in: repository) })
        issues = Issues(
            currentGitHub ? github.visible : [], hidden: hiddenTasks, selected: terminal.task,
            expanded: allGitHub || !github.query.isEmpty, row: { Self.row($0, in: repository) })

        // Keep Restore available even while search or status filters are active.
        let loadedGitHub = currentGitHub ? github.page?.issues ?? [] : []
        var hiddenRows =
            jira.assignedIssues.filter { hiddenTasks.contains($0.id) }.map { Self.row($0, in: repository) }
            + loadedGitHub.filter { hiddenTasks.contains($0.id) }.map { Self.row($0, in: repository) }
        Self.appendScopedWork(to: &hiddenRows, terminal: terminal, savedTasks: savedTasks) {
            $0.isIssue && hiddenTasks.contains($0)
        }
        hidden = hiddenRows
    }

    @MainActor
    static func commandRows(
        terminal: TerminalController, jira: JiraController, github: GitHubIssues, savedTasks: [WorkspaceTask],
        hiddenTasks: HiddenTasks
    ) -> [Row] {
        let repository = terminal.repositoryTask
        let assignments = jira.assignedIssues
        let issues = github.repository == terminal.repository ? github.page?.issues ?? [] : []
        var rows =
            assignments.filter { !hiddenTasks.contains($0.id) }.map { row($0, in: repository) }
            + issues.filter { !hiddenTasks.contains($0.id) }.map { row($0, in: repository) }
        appendScopedWork(to: &rows, terminal: terminal, savedTasks: savedTasks) {
            !$0.isIssue || !hiddenTasks.contains($0)
        }
        return rows
    }

    @MainActor
    private static func appendScopedWork(
        to rows: inout [Row], terminal: TerminalController, savedTasks: [WorkspaceTask],
        include: (WorkspaceTask) -> Bool
    ) {
        let repository = terminal.repositoryTask
        var listed = Set(rows.map(\.id))

        func append(_ task: WorkspaceTask, title: String) {
            guard include(task), listed.insert(task.source).inserted else { return }
            let label = task.isRepository ? "Repository" : task.shortLabel
            rows.append(Row(task: task, key: label, title: title))
        }

        if let repository, let checkout = terminal.repository,
            terminal.sessions.contains(where: { $0.task == repository })
                || terminal.catalog.workspace(for: repository, in: checkout) != nil
        {
            append(repository, title: checkout.name)
        }
        for tree in terminal.catalog.worktrees where tree.repository == terminal.repository {
            append(tree.task.scoped(to: repository), title: tree.url.lastPathComponent)
        }
        for task in savedTasks where task.repositoryID == repository?.id {
            append(task, title: "Saved workflow")
        }
    }

    private static func row(_ issue: JiraIssue, in repository: WorkspaceTask?) -> Row {
        Row(task: issue.id.scoped(to: repository), key: issue.key, title: issue.summary, status: issue.status)
    }

    private static func row(_ issue: GitHubIssue, in repository: WorkspaceTask?) -> Row {
        Row(task: issue.id.scoped(to: repository), key: issue.key, title: issue.title, status: "Open")
    }
}
