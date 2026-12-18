import SwiftUI

struct IssueReader<Content: View>: View {
    let issue: WorkspaceTask
    let key: String
    let title: String
    let status: String
    let project: String?
    let url: URL?
    @ViewBuilder let content: () -> Content

    var body: some View {
        ScrollView {
            // Nested lazy stacks can repeatedly invalidate each other's height estimates
            // when the worktree or agent controls resize the reader on macOS.
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        Text(verbatim: key).font(.callout.weight(.semibold)).monospacedDigit()
                            .layoutPriority(1)
                        IssueStatus(status: status, github: issue.isGitHub)
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .background((issue.isGitHub ? Color.green : .blue).opacity(0.12), in: Capsule())
                            .layoutPriority(1).help(status)
                        if let project {
                            ViewThatFits(in: .horizontal) {
                                Text(verbatim: project).font(.callout).foregroundStyle(.secondary)
                                Color.clear.frame(width: 0, height: 0)
                            }
                        }
                        Spacer(minLength: 0)
                        if let url {
                            let label = issue.isGitHub ? "View on GitHub" : "View in Jira"
                            Link(destination: url) {
                                ViewThatFits(in: .horizontal) {
                                    HStack(spacing: 4) {
                                        Text(label)
                                        Image(systemName: "arrow.up.right").imageScale(.small)
                                    }
                                    .fixedSize()
                                    Image(systemName: "arrow.up.right.square")
                                }
                            }
                            .accessibilityLabel(label).help(url.absoluteString)
                        }
                    }
                    .lineLimit(1)
                    Text(verbatim: title)
                        .font(.title.weight(.semibold)).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityAddTraits(.isHeader)
                }
                Divider()
                content()
            }
            .frame(maxWidth: 740, alignment: .leading)
            .padding(22)
            .frame(maxWidth: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background { WorkspaceCanvas() }
        .id(issue)
    }
}

struct IssueStatus: View {
    let status: String
    let github: Bool

    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(github ? Color.green : .blue).frame(width: 6, height: 6)
            Text(verbatim: status).lineLimit(1)
        }
        .font(.caption.weight(.medium))
    }
}

struct IssueBody: View {
    let blocks: [IssueBlock]
    var placeholder = "No description available."
    var inLazyList = false

    var body: some View {
        if blocks.isEmpty {
            Text(verbatim: placeholder).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        } else {
            blockStack {
                ForEach(blocks.indices, id: \.self) { index in
                    row(at: index)
                }
            }
            .textSelection(.enabled)
        }
    }

    func row(at index: Int) -> some View {
        row(at: index) { _ in nil as EmptyView? }
    }

    func row<Replacement: View>(at index: Int, replacingContent: (IssueBlock.Content) -> Replacement?) -> some View {
        let block = blocks[index]
        return HStack(alignment: .firstTextBaseline, spacing: 6) {
            if let marker = block.marker { label(marker) }
            content(block.content, replacement: replacingContent(block.content))
        }
        .padding(.leading, CGFloat(min(4, max(0, block.depth - (block.marker == nil ? 0 : 1)))) * 20)
        .padding(.leading, block.quoted ? 14 : 0)
        .overlay(alignment: .leading) {
            if block.quoted { Capsule().fill(.secondary.opacity(0.4)).frame(width: 3) }
        }
        .padding(.top, spacing(before: index))
        .font(.system(size: 14)).lineSpacing(3)
    }

    // Measure ordinary issues in full. For long documents, avoid creating hundreds
    // of native text selection views up front. Jira already loads comments by row.
    @ViewBuilder private func blockStack<Rows: View>(@ViewBuilder rows: () -> Rows) -> some View {
        if blocks.count > 64 && !inLazyList {
            LazyVStack(alignment: .leading, spacing: 0, content: rows)
        } else {
            VStack(alignment: .leading, spacing: 0, content: rows)
        }
    }

    private func spacing(before index: Int) -> CGFloat {
        if index == 0 { return 0 }
        if case .heading = blocks[index].content { return 18 }
        if blocks[index].depth > 0, blocks[index - 1].depth > 0 { return 6 }
        return 11
    }

    @ViewBuilder private func label(_ marker: IssueBlock.Marker) -> some View {
        switch marker {
        case .bullet:
            Text("•").fontWeight(.semibold).frame(width: 14)
        case .number(let ordinal):
            Text(verbatim: "\(ordinal).").monospacedDigit().frame(minWidth: 14, alignment: .trailing)
        case .task(let checked):
            Image(systemName: checked ? "checkmark.square.fill" : "square")
                .foregroundStyle(checked ? Color.accentColor : .secondary)
                .accessibilityLabel(checked ? "Completed" : "Incomplete")
        }
    }

    @ViewBuilder private func content<Replacement: View>(
        _ content: IssueBlock.Content, replacement: Replacement?
    ) -> some View {
        switch content {
        case .paragraph(let text):
            Text(text).fixedSize(horizontal: false, vertical: true)
        case .heading(let level, let text):
            Text(text).font(.system(size: level == 1 ? 19 : level == 2 ? 17 : 15, weight: .semibold))
                .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
        case .code(let code, let language):
            VStack(alignment: .leading, spacing: 7) {
                if let language, !language.isEmpty {
                    Text(verbatim: language).font(.caption.weight(.medium)).foregroundStyle(.secondary)
                }
                ScrollView(.horizontal) {
                    if let replacement {
                        replacement
                    } else {
                        Text(verbatim: code).font(.system(.body, design: .monospaced)).fixedSize()
                    }
                }
            }
            .padding(12)
            .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 8))
        case .divider:
            Rectangle().fill(.separator).frame(height: 1)
        case .table(let rows, let header):
            ScrollView(.horizontal) {
                Group {
                    if let replacement {
                        replacement
                    } else {
                        Grid(alignment: .topLeading, horizontalSpacing: 0, verticalSpacing: 0) {
                            ForEach(rows.indices, id: \.self) { row in
                                GridRow {
                                    ForEach(rows[row].indices, id: \.self) { column in
                                        Text(rows[row][column])
                                            .fontWeight(header && row == 0 ? .semibold : .regular)
                                            .frame(maxWidth: 280, alignment: .leading)
                                            .fixedSize(horizontal: false, vertical: true)
                                            .padding(.horizontal, 12).padding(.vertical, 7)
                                    }
                                }
                                .background(row.isMultiple(of: 2) ? Color.secondary.opacity(0.09) : .clear)
                            }
                        }
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.quaternary))
            }
        }
    }
}
