import SwiftUI
import WebKit

enum Assets {
    static let bundle = Bundle.main.bundleURL.pathExtension == "app" ? Bundle.main : Bundle.module
    static let page = bundle.url(forResource: "index", withExtension: "html", subdirectory: "Terminal")
    static let tmux = bundle.url(forResource: "tmux", withExtension: "conf")
}

@MainActor
final class TerminalDisplay: WKWebView {
    var theme = WorkspaceTheme.system {
        didSet {
            if theme != oldValue && url != nil && !isLoading { applyAppearance() }
        }
    }

    func loadTerminal() {
        guard let page = Assets.page else { return }
        loadFileURL(page, allowingReadAccessTo: page.deletingLastPathComponent())
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        if theme == .system && url != nil && !isLoading { applyAppearance() }
    }

    func applyAppearance(onFailure: (() -> Void)? = nil) {
        let resolved: WorkspaceTheme
        if theme == .system {
            resolved = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? .dark : .light
        } else {
            resolved = theme
        }
        callAsyncJavaScript(
            "setTerminalTheme(themeName)", arguments: ["themeName": resolved.rawValue], in: nil, in: .page
        ) { result in
            if case .failure = result { onFailure?() }
        }
    }

    func prepare(for program: Program) async throws -> TerminalSize {
        // WebKit can finish loading after the user has begun editing a native field.
        let focus = !isHidden && window?.attachedSheet == nil && !(window?.firstResponder is NSText)
        if focus { window?.makeFirstResponder(self) }
        let result = try await callAsyncJavaScript(
            "return startTerminal(isAgent, focus)", arguments: ["isAgent": program != .shell, "focus": focus],
            contentWorld: .page)
        guard let grid = result as? [Int], grid.count == 2,
            let size = TerminalSize(columns: grid[0], rows: grid[1])
        else { throw LaunchError.resources }
        return size
    }

    func render(_ data: Data) async throws {
        _ = try await callAsyncJavaScript(
            "await writeTerminal(bytes)", arguments: ["bytes": data.base64EncodedString()], contentWorld: .page)
    }

    func copySelection(to pasteboard: NSPasteboard = .general) {
        evaluateJavaScript("term.getSelection()") { result, _ in
            guard let text = result as? String, !text.isEmpty else { return }
            pasteboard.clearContents()
            pasteboard.setString(text, forType: .string)
        }
    }

    func selectBuffer() {
        evaluateJavaScript("term.selectAll()", completionHandler: nil)
    }

    func pasteText(from pasteboard: NSPasteboard = .general) {
        guard let text = pasteboard.string(forType: .string) else { return }
        window?.makeFirstResponder(self)
        callAsyncJavaScript(
            "term.focus(); term.paste(text)", arguments: ["text": text], in: nil, in: .page,
            completionHandler: nil)
    }
}

struct TerminalView: NSViewRepresentable {
    let terminal: TerminalController
    let connectionID: UUID
    let reviewing: Bool
    @Environment(\.workspaceTheme) private var theme

    func makeCoordinator() -> Coordinator { Coordinator(terminal, connectionID) }

    func makeNSView(context: Context) -> TerminalDisplay {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.userContentController.add(context.coordinator, name: "terminal")
        let display = TerminalDisplay(frame: .zero, configuration: config)
        display.navigationDelegate = context.coordinator
        guard connectionID == terminal.connectionID else { return display }
        terminal.display = display
        display.theme = theme
        display.loadTerminal()
        return display
    }

    func updateNSView(_ view: TerminalDisplay, context: Context) {
        view.theme = theme
        guard view.isHidden != reviewing else { return }
        if reviewing, let responder = view.window?.firstResponder as? NSView, responder.isDescendant(of: view) {
            view.window?.makeFirstResponder(nil)
        }
        view.isHidden = reviewing
        if !reviewing, terminal.phase == .attached, view.window?.attachedSheet == nil {
            view.window?.makeFirstResponder(view)
            view.evaluateJavaScript("term.focus()", completionHandler: nil)
        }
    }

    static func dismantleNSView(_ view: TerminalDisplay, coordinator: Coordinator) {
        view.configuration.userContentController.removeScriptMessageHandler(forName: "terminal")
        view.navigationDelegate = nil
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        private let terminal: TerminalController
        private let connectionID: UUID

        init(_ terminal: TerminalController, _ connectionID: UUID) {
            self.terminal = terminal
            self.connectionID = connectionID
        }

        func webView(
            _ webView: WKWebView, decidePolicyFor action: WKNavigationAction
        ) async -> WKNavigationActionPolicy {
            guard let page = Assets.page, action.targetFrame?.isMainFrame == true,
                action.request.url?.standardizedFileURL == page.standardizedFileURL
            else { return .cancel }
            return .allow
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard connectionID == terminal.connectionID, let display = terminal.display, display === webView
            else { return }
            display.applyAppearance { [weak self] in self?.failed() }
            guard terminal.phase == .connecting, let session = terminal.selected else { return }
            Task { [display] in
                guard connectionID == terminal.connectionID else { return }
                do {
                    let size = try await display.prepare(for: session.program)
                    await terminal.connect(connectionID, size: size) { [weak display] bytes in
                        guard let display else { throw LaunchError.resources }
                        try await display.render(bytes)
                    }
                } catch {
                    failed()
                }
            }
        }

        func userContentController(
            _ userContentController: WKUserContentController, didReceive message: WKScriptMessage
        ) {
            guard connectionID == terminal.connectionID, message.webView === terminal.display,
                message.frameInfo.isMainFrame, let page = Assets.page,
                message.frameInfo.request.url?.standardizedFileURL == page.standardizedFileURL,
                let body = message.body as? [String: Any]
            else { return }
            switch body["type"] as? String {
            case "size":
                guard let columns = body["columns"] as? Int, let rows = body["rows"] as? Int,
                    let size = TerminalSize(columns: columns, rows: rows)
                else { return }
                terminal.resize(to: size, for: connectionID)
            case "input":
                if let text = body["data"] as? String { terminal.send(Data(text.utf8), for: connectionID) }
            case "binary":
                if let text = body["data"] as? String, let bytes = Data(base64Encoded: text) {
                    terminal.send(bytes, for: connectionID)
                }
            default:
                break
            }
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            failed()
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            failed()
        }

        func webView(
            _ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error
        ) {
            failed()
        }

        private func failed() {
            terminal.rendererFailed(for: connectionID)
        }
    }
}
