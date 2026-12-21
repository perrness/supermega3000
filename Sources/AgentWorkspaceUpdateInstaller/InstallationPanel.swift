import AgentWorkspaceUpdate
import AppKit

@MainActor
final class InstallationPanel {
    private let status = NSTextField(labelWithString: "Verifying the update…")
    private let indicator = NSProgressIndicator()
    private let panel: NSPanel

    init(bundle: URL, version: ReleaseVersion) {
        NSApplication.shared.setActivationPolicy(.accessory)
        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 424, height: 118),
            styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.title = "Software Update"
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false

        let title = NSTextField(labelWithString: "Installing supermega3000 \(version)")
        title.font = .systemFont(ofSize: 15, weight: .semibold)
        status.textColor = .secondaryLabelColor
        indicator.style = .bar
        indicator.isIndeterminate = true
        indicator.setAccessibilityLabel(status.stringValue)

        let icon = NSImageView(image: NSWorkspace.shared.icon(forFile: bundle.path))
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.setAccessibilityElement(false)
        let details = NSStackView(views: [title, status, indicator])
        details.orientation = .vertical
        details.alignment = .leading
        details.spacing = 7
        details.setCustomSpacing(12, after: status)
        let row = NSStackView(views: [icon, details])
        row.alignment = .centerY
        row.spacing = 16
        row.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        content.addSubview(row)
        panel.contentView = content
        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: 56),
            icon.heightAnchor.constraint(equalTo: icon.widthAnchor),
            indicator.widthAnchor.constraint(equalTo: details.widthAnchor),
            row.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 22),
            row.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -22),
            row.centerYAnchor.constraint(equalTo: content.centerYAnchor),
        ])
        panel.center()
        panel.orderFrontRegardless()
        indicator.startAnimation(nil)
    }

    func show(_ message: String) {
        status.stringValue = message
        indicator.setAccessibilityLabel(message)
    }

    func dismiss() {
        indicator.stopAnimation(nil)
        panel.orderOut(nil)
    }
}
