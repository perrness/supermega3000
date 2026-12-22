import SwiftUI

struct ReviewPromptEditor: View {
    let title: String
    @State var text: String
    let chat: ReviewChat?
    let isCurrent: @MainActor () -> Bool
    var contentError: ((String) -> String?)? = nil
    var editorLabel = "Review prompt"
    var compose: (String) -> String = { $0 }
    var copyWhenStale = false
    var allowsCopy = true
    var guidance: String? = nil
    var showsComposedPrompt = false
    let insert: (String) -> Void
    let copy: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @FocusState private var editing: Bool
    @State private var available = false
    @State private var checking = false

    var body: some View {
        let prompt = compose(text)
        let printable = ReviewPrompt.accepts(prompt)
        let error = printable ? contentError?(prompt) : nil
        let valid = printable && error == nil
        VStack(alignment: .leading, spacing: 12) {
            Text(verbatim: title).font(.headline)
            Text(guidance ?? "Edit the prompt before inserting it. Submit it manually in your agent’s terminal.")
                .foregroundStyle(.secondary)
            if showsComposedPrompt {
                ScrollView {
                    Text(verbatim: prompt).font(.body.monospaced()).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(8)
                }
                .frame(height: 180).border(.quaternary).accessibilityLabel("Composed prompt")
                Text("Additional instructions").font(.subheadline)
            }
            TextEditor(text: $text)
                .font(.body.monospaced()).focused($editing).disableAutocorrection(true)
                .accessibilityLabel(editorLabel)
                .frame(minHeight: showsComposedPrompt ? 80 : 220)
                .border(.quaternary)
            HStack {
                if !printable {
                    Text("Use one printable line of up to \(ReviewPrompt.byteLimit) UTF-8 bytes.")
                        .foregroundStyle(.secondary)
                } else if let error {
                    Text(verbatim: error).foregroundStyle(.secondary)
                } else if !isCurrent() {
                    Text("The selection changed.").foregroundStyle(.secondary)
                } else if checking {
                    ProgressView().controlSize(.small)
                    Text("Checking the selected terminal…").foregroundStyle(.secondary)
                } else if !available {
                    Text("No eligible agent in the selected terminal.").foregroundStyle(.secondary)
                }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                if allowsCopy {
                    Button("Copy Prompt") { copy(prompt) }.disabled(!valid || (!copyWhenStale && !isCurrent()))
                }
                if available {
                    Button("Insert into Chat") { insert(prompt) }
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
