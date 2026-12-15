import SwiftUI

// Plain source, without rich paste, smart quotes, link detection or undo shared between attempts.
struct WorkflowTextView: NSViewRepresentable {
    let label: String
    var text: String
    var edit: ((String) -> Bool)?
    var diff = false

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        guard let editor = scroll.documentView as? NSTextView else { return scroll }
        editor.isRichText = false
        editor.importsGraphics = false
        editor.isAutomaticLinkDetectionEnabled = false
        editor.isAutomaticDataDetectionEnabled = false
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.isAutomaticSpellingCorrectionEnabled = false
        editor.isContinuousSpellCheckingEnabled = false
        editor.smartInsertDeleteEnabled = false
        editor.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        editor.textContainerInset = NSSize(width: 4, height: 7)
        editor.allowsUndo = true
        editor.delegate = context.coordinator
        scroll.borderType = .bezelBorder
        if diff {
            scroll.hasHorizontalScroller = true
            editor.isHorizontallyResizable = true
            editor.textContainer?.widthTracksTextView = false
            editor.textContainer?.containerSize = NSSize(
                width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let editor = scroll.documentView as? NSTextView else { return }
        context.coordinator.source = self
        editor.setAccessibilityLabel(label)
        editor.isEditable = edit != nil && context.environment.isEnabled
        editor.isSelectable = true
        if !editor.string.utf8.elementsEqual(text.utf8) {
            context.coordinator.undo.removeAllActions()
            editor.string = text
            if diff, let storage = editor.textStorage {
                let source = text as NSString
                var start = 0
                storage.beginEditing()
                while start < source.length {
                    let line = source.lineRange(for: NSRange(location: start, length: 0))
                    let color: NSColor
                    switch source.character(at: start) {
                    case 43: color = .systemGreen
                    case 45: color = .systemRed
                    case 64: color = .systemBlue
                    default: color = .textColor
                    }
                    storage.addAttribute(.foregroundColor, value: color, range: line)
                    start = NSMaxRange(line)
                }
                storage.endEditing()
            }
            editor.scrollToBeginningOfDocument(nil)
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var source: WorkflowTextView
        let undo = UndoManager()

        init(_ source: WorkflowTextView) { self.source = source }

        func undoManager(for view: NSTextView) -> UndoManager? { undo }

        func textDidChange(_ notification: Notification) {
            guard let editor = notification.object as? NSTextView else { return }
            if source.edit?(editor.string) == true {
                source.text = editor.string
            } else {
                undo.removeAllActions()
                editor.string = source.text
            }
        }
    }
}
