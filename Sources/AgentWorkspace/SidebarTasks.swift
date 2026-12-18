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

// A task can be listed by its provider, worktree or saved workflow. Pick one row
// across all three, including when a search or the three-row preview omits it.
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
    let local: [Row]
    let worktrees: [Row]
    let saved: [Row]
    let hidden: [Row]

    var available: [Row] { assignments.rows + issues.rows + local + worktrees + saved }

    @MainActor
    init(
        terminal: TerminalController, jira: JiraController, github: GitHubIssues, savedTasks: [WorkspaceTask],
        hiddenTasks: HiddenTasks, allJira: Bool = false, allGitHub: Bool = false, fullSource: Bool = false
    ) {
        let repository = terminal.repositoryTask
        let currentGitHub = github.repository == terminal.repository
        let githubMatches = currentGitHub ? (fullSource ? github.page?.issues ?? [] : github.visible) : []
        let jiraMatches = fullSource ? jira.assignedIssues : jira.visibleIssues
        func assignment(_ issue: JiraIssue) -> Row {
            Row(task: issue.id.scoped(to: repository), key: issue.key, title: issue.summary, status: issue.status)
        }
        func githubRow(_ issue: GitHubIssue) -> Row {
            Row(task: issue.id.scoped(to: repository), key: issue.key, title: issue.title, status: "Open")
        }
        assignments = Issues(
            jiraMatches, hidden: hiddenTasks, selected: terminal.task,
            expanded: fullSource || allJira || !jira.query.isEmpty, row: assignment)
        issues = Issues(
            githubMatches, hidden: hiddenTasks, selected: terminal.task,
            expanded: fullSource || allGitHub || !github.query.isEmpty, row: githubRow)

        // Keep Restore available even while search or status filters are active.
        var hiddenRows = jira.assignedIssues.filter { hiddenTasks.contains($0.id) }.map(assignment)
        if currentGitHub, let page = github.page {
            hiddenRows += page.issues.filter { hiddenTasks.contains($0.id) }.map(githubRow)
        }
        var listed = Set((assignments.rows + issues.rows + hiddenRows).map(\.id))
        func include(_ row: Row) -> Bool {
            guard listed.insert(row.id).inserted else { return false }
            if !hiddenTasks.contains(row.task) { return true }
            hiddenRows.append(row)
            return false
        }

        var tasks: [Row] = []
        if let repository, let checkout = terminal.repository,
            terminal.sessions.contains(where: { $0.task == repository })
                || terminal.catalog.workspace(for: repository, in: checkout) != nil
        {
            tasks.append(Row(task: repository, key: "Repository", title: checkout.name))
        }
        // Without a checkout, expose only local tasks backed by legacy work.
        for source in WorkspaceTask.local {
            let task = source.scoped(to: repository)
            if repository != nil || terminal.sessions.contains(where: { $0.task == task }) || savedTasks.contains(task)
            {
                tasks.append(Row(task: task, key: source.id, title: source.title))
            }
        }
        local = tasks.filter(include)
        func label(_ task: WorkspaceTask) -> String {
            task.sidebarLabel(jira: jiraMatches, github: githubMatches)
        }
        worktrees = terminal.catalog.worktrees.compactMap { tree in
            guard tree.repository == terminal.repository else { return nil }
            let task = tree.task.scoped(to: repository)
            let row = Row(task: task, key: label(task), title: tree.url.lastPathComponent)
            return include(row) ? row : nil
        }
        saved = savedTasks.compactMap { task in
            guard task.repositoryID == repository?.id else { return nil }
            let row = Row(task: task, key: label(task), title: "Saved workflow")
            return include(row) ? row : nil
        }
        hidden = hiddenRows
    }
}
