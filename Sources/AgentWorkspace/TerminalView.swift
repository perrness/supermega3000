import SwiftUI
import WebKit

enum Assets {
    static let bundle = Bundle.main.bundleURL.pathExtension == "app" ? Bundle.main : Bundle.module
    static let page = bundle.url(forResource: "index", withExtension: "html", subdirectory: "Terminal")
    static let tmux = bundle.url(forResource: "tmux", withExtension: "conf")
}

@MainActor
final class TerminalDisplay: WKWebView {
    func loadTerminal() {
        guard let page = Assets.page else { return }
        loadFileURL(page, allowingReadAccessTo: page.deletingLastPathComponent())
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        if url != nil && !isLoading { applyAppearance() }
    }

    func applyAppearance(onFailure: (() -> Void)? = nil) {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        callAsyncJavaScript("setTerminalTheme(dark)", arguments: ["dark": dark], in: nil, in: .page) { result in
            if case .failure = result { onFailure?() }
        }
    }

    func prepare(for program: Program) async throws {
        window?.makeFirstResponder(self)
        _ = try await callAsyncJavaScript(
            "startTerminal(isAgent)", arguments: ["isAgent": program != .shell], contentWorld: .page)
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

    func makeCoordinator() -> Coordinator { Coordinator(terminal) }

    func makeNSView(context: Context) -> TerminalDisplay {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.userContentController.add(context.coordinator, name: "terminal")
        let display = TerminalDisplay(frame: .zero, configuration: config)
        display.navigationDelegate = context.coordinator
        terminal.display = display
        display.loadTerminal()
        return display
    }

    func updateNSView(_ view: TerminalDisplay, context: Context) {}

    static func dismantleNSView(_ view: TerminalDisplay, coordinator: Coordinator) {
        view.configuration.userContentController.removeScriptMessageHandler(forName: "terminal")
        view.navigationDelegate = nil
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        private let terminal: TerminalController

        init(_ terminal: TerminalController) {
            self.terminal = terminal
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
            terminal.display?.applyAppearance { [weak self] in self?.terminal.rendererFailed() }
        }

        func userContentController(
            _ userContentController: WKUserContentController, didReceive message: WKScriptMessage
        ) {
            guard message.webView === terminal.display, message.frameInfo.isMainFrame, let page = Assets.page,
                message.frameInfo.request.url?.standardizedFileURL == page.standardizedFileURL,
                let body = message.body as? [String: Any]
            else { return }
            switch body["type"] as? String {
            case "size":
                guard let columns = body["columns"] as? Int, let rows = body["rows"] as? Int,
                    let size = TerminalSize(columns: columns, rows: rows)
                else { return }
                terminal.resize(to: size)
            case "input":
                if let text = body["data"] as? String { terminal.send(Data(text.utf8)) }
            case "binary":
                if let text = body["data"] as? String, let bytes = Data(base64Encoded: text) {
                    terminal.send(bytes)
                }
            default:
                break
            }
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            terminal.rendererFailed()
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            terminal.rendererFailed()
        }

        func webView(
            _ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error
        ) {
            terminal.rendererFailed()
        }
    }
}
