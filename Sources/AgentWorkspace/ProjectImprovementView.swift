import SwiftUI

struct ProjectImprovementView: View {
    let controller: ProjectHealthController
    let isCurrent: () -> Bool
    let openProfile: () -> Void

    var body: some View {
        let ids = controller.improvements.ids
        let requestID = controller.request?.id
        VStack(alignment: .leading, spacing: 8) {
            if ids.isEmpty {
                Text("Use a finding’s More menu to add it to the checklist.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            ForEach(Array(ids.enumerated()), id: \.element) { index, id in
                HStack {
                    Text(verbatim: id).font(.caption.monospaced())
                    Spacer()
                    Menu("Checklist Actions", systemImage: "ellipsis.circle") {
                        Button("Move Up") { change(requestID) { controller.improvements.move(id, by: -1) } }
                            .disabled(index == 0)
                        Button("Move Down") { change(requestID) { controller.improvements.move(id, by: 1) } }
                            .disabled(index == ids.count - 1)
                        Button("Remove") { change(requestID) { controller.improvements.exclude(id) } }
                    }.menuStyle(.borderlessButton).fixedSize().labelStyle(.iconOnly)
                }
            }
            Button("Open Local Profile", action: openProfile)
        }.padding(.vertical, 4)
    }

    private func change(_ requestID: String?, action: () -> Void) {
        guard isCurrent(), controller.request?.id == requestID else { return }
        action()
    }
}
