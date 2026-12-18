import SwiftUI

struct ReviewDiffView: View {
    let controller: ReviewController
    let visit: UUID
    let chat: ReviewChat?
    let wrap: Bool
    @Binding var finding: Bool
    @ViewState private var position = ReviewPosition()

    var body: some View {
        let browser = controller.browser
        let diff = browser.diff
        VStack(spacing: 0) {
            if finding {
                ReviewFindBar(diff: diff, position: position) { finding = false }
                Divider()
            }
            GeometryReader { space in
                ReviewCodeTable(
                    controller: controller, diff: diff, navigation: browser.navigation, position: position,
                    width: space.size.width, wrap: wrap,
                    copy: { copy($0, in: diff) }, ask: chat == nil ? nil : { insert($0, in: diff) })
            }
            .clipped()
            Divider()
            controls(diff)
        }
    }

    private func controls(_ diff: ReviewDiff) -> some View {
        let selection = position.document == diff.id ? position.selection : IndexSet()
        return HStack(spacing: 9) {
            if diff.hunks.count > 1 {
                HStack(spacing: 6) {
                    Button("Previous hunk", systemImage: "chevron.up") { position.move(-1, in: diff) }
                        .disabled(position.hunk == 0).help("Previous change")
                    Button("Next hunk", systemImage: "chevron.down") { position.move(1, in: diff) }
                        .disabled(position.hunk + 1 >= diff.hunks.count).help("Next change")
                }
                .labelStyle(.iconOnly).buttonStyle(.borderless)
            }
            if let receipt = position.receipt {
                Label(receipt, systemImage: "checkmark").foregroundStyle(.secondary)
                    .lineLimit(1)
            } else if selection.isEmpty {
                ViewThatFits(in: .horizontal) {
                    Text("Drag or Shift-click to select lines")
                    Text("Select lines")
                    Color.clear.frame(width: 0, height: 0)
                }
                .foregroundStyle(.secondary)
            } else if selection.count < 1000,
                let reference = controller.selectionText(selection, in: diff, visit: visit, includeCode: false)
            {
                Text(verbatim: reference).font(.caption.monospaced())
                    .lineLimit(1).truncationMode(.middle).help(reference)
            } else {
                Text("\(selection.count) selected").monospacedDigit().foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
            Button("Copy with line numbers", systemImage: "doc.on.doc") { copy(selection, in: diff) }
                .labelStyle(.iconOnly).buttonStyle(.borderless).disabled(selection.isEmpty)
                .help("Copy code with file paths and line numbers (⌘C)")
            if chat != nil {
                Button("Add to Chat", systemImage: "text.bubble") { insert(selection, in: diff) }
                    .buttonStyle(.borderedProminent).disabled(selection.isEmpty)
                    .workspaceShortcut(ContextShortcut.insertReference)
                    .help("Insert the selected paths and line numbers in the current prompt without submitting (⌘L)")
                    .fixedSize()
            }
        }
        .font(.caption).controlSize(.small).padding(.horizontal, 12).frame(height: 38).background(.bar)
        .task(id: position.receipt) {
            guard position.receipt != nil else { return }
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            position.receipt = nil
        }
    }

    private func copy(_ rows: IndexSet, in diff: ReviewDiff) {
        if controller.copyLines(rows, in: diff, visit: visit) { position.receipt = "Copied" }
    }

    private func insert(_ rows: IndexSet, in diff: ReviewDiff) {
        guard let chat else { return }
        Task {
            guard controller.context?.sessionID == chat.sessionID,
                let text = controller.selectionText(rows, in: diff, visit: visit, includeCode: false)
            else { return }
            let added = try? await chat.insert(text)
            guard controller.visit == visit else { return }
            if added == true {
                position.receipt = "Added to chat"
            } else {
                controller.error = "Couldn’t add the selection. Check that the agent is attached and try again."
            }
        }
    }
}

private struct ReviewFindBar: View {
    let diff: ReviewDiff
    let position: ReviewPosition
    let close: () -> Void
    @FocusState private var focused: Bool
    @ViewState private var query = ""
    @ViewState private var matches: [Int] = []
    @ViewState private var index = 0

    var body: some View {
        HStack {
            TextField("Find in displayed lines", text: $query)
                .textFieldStyle(.roundedBorder).focused($focused).disableAutocorrection(true)
                .onSubmit { select(index + 1) }
                .onExitCommand(perform: close)
            if !query.isEmpty {
                Text(matches.isEmpty ? "No matches" : "\(index + 1) of \(matches.count)")
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            Button("Previous match", systemImage: "chevron.up") { select(index - 1) }
                .workspaceShortcut(ContextShortcut.previousMatch).disabled(matches.isEmpty)
            Button("Next match", systemImage: "chevron.down") { select(index + 1) }
                .workspaceShortcut(ContextShortcut.nextMatch).disabled(matches.isEmpty)
            Button("Close find", systemImage: "xmark", action: close).buttonStyle(.borderless)
        }
        .labelStyle(.iconOnly).controlSize(.small).padding(8)
        .onAppear { focused = true }
        .task(id: [query, diff.id.uuidString]) {
            matches = []
            guard !query.isEmpty else { return }
            do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
            let search = Task.detached { [diff, query] in diff.matches(query) }
            let results = await withTaskCancellationHandler {
                await search.value
            } onCancel: {
                search.cancel()
            }
            guard !Task.isCancelled else { return }
            matches = results
            select(0)
        }
    }

    private func select(_ next: Int) {
        guard let table = position.table, !matches.isEmpty else { return }
        index = (next + matches.count) % matches.count
        let row = matches[index]
        guard row < table.numberOfRows else { return }
        table.coordinator?.reveal(row, selecting: true)
    }
}

@MainActor @Observable
final class ReviewPosition {
    var selection = IndexSet()
    var document: UUID?
    var hunk = 0
    var receipt: String?
    @ObservationIgnored weak var table: ReviewCodeTable.Table?

    func move(_ delta: Int, in diff: ReviewDiff) {
        guard diff.hunks.indices.contains(hunk + delta), let table else { return }
        hunk += delta
        table.coordinator?.reveal(diff.hunks[hunk], selecting: false)
    }
}
