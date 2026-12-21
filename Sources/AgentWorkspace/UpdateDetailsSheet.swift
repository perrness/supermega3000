import AppKit
import SwiftUI

struct UpdateDetailsSheet: View {
    @Environment(\.colorScheme) private var colorScheme
    @Bindable var updates: UpdateController

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 20) {
                header
                if let offer = updates.offer {
                    releaseNotes(offer)
                }
                if let progress = updates.progress {
                    progressBar(progress)
                }
                if let message = updates.message {
                    Text(message)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(24)
            Divider()
            actions
                .padding(.horizontal, 24)
                .padding(.vertical, 14)
        }
        .frame(width: 540)
        .background(alignment: .top) {
            LinearGradient(
                stops: [
                    .init(color: .cyan.opacity(colorScheme == .dark ? 0.14 : 0.13), location: 0),
                    .init(color: .indigo.opacity(colorScheme == .dark ? 0.12 : 0.08), location: 0.45),
                    .init(color: .clear, location: 1),
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            .frame(height: 112)
            .mask {
                LinearGradient(colors: [.white, .clear], startPoint: .top, endPoint: .bottom)
            }
            .accessibilityHidden(true)
        }
        .interactiveDismissDisabled(updates.working && updates.offer != nil)
    }

    private var header: some View {
        HStack(spacing: 16) {
            Image(nsImage: NSApplication.shared.applicationIconImage)
                .resizable()
                .scaledToFit()
                .frame(width: 64, height: 64)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                Text(updates.offer == nil ? "Software Update" : "supermega3000 Update")
                    .font(.title2.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                if let offer = updates.offer, let installed = updates.installedVersion {
                    HStack(spacing: 8) {
                        Text(installed)
                            .foregroundStyle(.secondary)
                        Image(systemName: "arrow.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Text(offer.version.description)
                            .fontWeight(.semibold)
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Color.accentColor.opacity(0.15), in: Capsule())
                    }
                    .monospacedDigit()
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Installed version \(installed), update version \(offer.version.description)")
                } else {
                    Text(updates.versionLabel)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 12)
            if let offer = updates.offer {
                Label(
                    offer.downloadSize.formatted(.byteCount(style: .file)),
                    systemImage: "arrow.down.to.line"
                )
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
                .accessibilityLabel("Download size")
                .accessibilityValue(offer.downloadSize.formatted(.byteCount(style: .file)))
            }
        }
    }

    private func releaseNotes(_ offer: UpdateOffer) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Release Notes")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            ScrollView {
                Text(verbatim: offer.notes.isEmpty ? "No release notes were provided." : offer.notes)
                    .lineSpacing(3)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
            }
            .id(offer.version.description)
            .frame(height: 208)
            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))
            .overlay {
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(.quaternary)
                    .allowsHitTesting(false)
            }
        }
    }

    private func progressBar(_ title: String) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            if case let .downloading(received, total) = updates.preparationProgress {
                ProgressView(value: Double(received), total: Double(total)) {
                    HStack {
                        Text(title)
                        Spacer()
                        Text(
                            "\(received.formatted(.byteCount(style: .file))) of \(total.formatted(.byteCount(style: .file)))"
                        )
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                    }
                    .font(.callout)
                }
                .accessibilityLabel(title)
                .accessibilityValue(
                    "\(received.formatted(.byteCount(style: .file))) of \(total.formatted(.byteCount(style: .file)))")
            } else {
                ProgressView(title)
                    .font(.callout)
            }
        }
        .progressViewStyle(.linear)
    }

    private var actions: some View {
        HStack(spacing: 10) {
            if updates.message != nil {
                Button("Check Again") { updates.check(manual: true) }
                    .disabled(updates.working)
            }
            Spacer()
            Button(updates.offer == nil ? "Close" : "Later") { updates.presentsDetails = false }
                .keyboardShortcut(.cancelAction)
                .disabled(updates.working && updates.offer != nil)
            if updates.offer != nil {
                Button("Install and Restart") { updates.install() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(updates.working)
            }
        }
    }
}
