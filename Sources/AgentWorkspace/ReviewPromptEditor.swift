import SwiftUI

struct ReviewPromptEditor: View {
    let title: String
    @State var text: String
    let chat: ReviewChat?
    let isCurrent: @MainActor () -> Bool
    var contentError: ((String) -> String?)? = nil
    let insert: (String) -> Void
    let copy: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @FocusState private var editing: Bool
    @State private var available = false
    @State private var checking = false

    var body: some View {
        let printable = ReviewPrompt.accepts(text)
        let error = printable ? contentError?(text) : nil
        let valid = printable && error == nil
        VStack(alignment: .leading, spacing: 12) {
            Text(verbatim: title).font(.headline)
            Text("Edit the prompt before inserting it. Submit it manually in your agent’s terminal.")
                .foregroundStyle(.secondary)
            TextEditor(text: $text)
                .font(.body.monospaced()).focused($editing).disableAutocorrection(true)
                .accessibilityLabel("Review prompt")
                .frame(minHeight: 220)
                .border(.quaternary)
            HStack {
                if !printable {
                    Text("Use one printable line of up to \(ReviewPrompt.byteLimit) UTF-8 bytes.")
                        .foregroundStyle(.secondary)
                } else if let error {
                    Text(verbatim: error).foregroundStyle(.secondary)
                } else if !isCurrent() {
                    Text("The review selection changed.").foregroundStyle(.secondary)
                } else if checking {
                    ProgressView().controlSize(.small)
                    Text("Checking the selected terminal…").foregroundStyle(.secondary)
                } else if !available {
                    Text("No eligible agent in the selected terminal.").foregroundStyle(.secondary)
                }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Copy Prompt") { copy(text) }.disabled(!valid || !isCurrent())
                if available {
                    Button("Insert into Chat") { insert(text) }
                        .buttonStyle(.borderedProminent)
                        .disabled(!valid || !isCurrent())
                }
            }
        }
        .padding(20)
        .frame(width: 660)
        .task {
            editing = true
            guard let chat else { return }
            checking = true
            available = (try? await chat.isAvailable()) == true && isCurrent()
            checking = false
        }
    }
}
