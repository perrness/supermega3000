import AppKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

struct VerificationObservedReports: View {
    let evidence: VerificationEvidence

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(evidence.uncertain ? "JUnit evidence uncertain" : "Captured JUnit results").font(.caption.bold())
            ForEach(evidence.issues.indices, id: \.self) { index in
                Text(verbatim: evidence.issues[index]).foregroundStyle(.secondary)
            }
            ForEach(evidence.reports) { report in
                DisclosureGroup {
                    VerificationJUnitResults(report: report.parsed, ambiguous: evidence.ambiguous)
                } label: {
                    Text(verbatim: report.id)
                }
            }
        }.font(.caption)
    }
}

struct VerificationJUnitResults: View {
    let report: VerificationJUnit
    var ambiguous: Set<VerificationJUnit.Test.Identity> = []

    var body: some View {
        if report.incomplete { Text("Empty or incomplete JUnit results.").foregroundStyle(.secondary) }
        ForEach(report.suites) { suite in
            DisclosureGroup {
                if suite.tests.isEmpty { Text("No cases listed in this suite.").foregroundStyle(.secondary) }
                ForEach(suite.tests) { test in
                    VStack(alignment: .leading) {
                        let status = ambiguous.contains(test.identity) ? "Ambiguous · " : ""
                        Text(verbatim: status + test.outcome.rawValue + duration(test.duration))
                        Text(verbatim: test.identity.className + " · " + test.identity.name)
                        if !test.detail.isEmpty {
                            Text(verbatim: test.detail).font(.caption.monospaced()).foregroundStyle(.secondary)
                        }
                    }.textSelection(.enabled)
                }
            } label: {
                Text(verbatim: suite.names.joined(separator: " / ") + duration(suite.duration))
            }
        }
    }

    private func duration(_ seconds: Double?) -> String {
        seconds.map { " · \($0.formatted(.number.precision(.fractionLength(0...4)))) s" } ?? ""
    }
}

struct VerificationEvidenceSources: View {
    let controller: VerificationController
    let context: ReviewContext
    let current: @MainActor () -> Bool
    let pullRequests: PullRequestsController
    let agent: AgentReading?

    @Environment(\.scenePhase) private var scenePhase
    @State private var picker = false
    @State private var slot: VerificationImports.Slot = .single
    @State private var importing = false
    @State private var error: String?
    @State private var revision: (request: Refresh, check: VerificationRevisionCheck)?
    @State private var refresh = UUID()
    @State private var showCI = false

    private struct Refresh: Equatable {
        let run: UUID?
        let request: UUID
        let scene: ScenePhase
        let showCI: Bool
    }

    var body: some View {
        let run = controller.completed[context]
        let request = Refresh(run: run?.id, request: refresh, scene: scenePhase, showCI: showCI)
        let check = revision.flatMap { $0.request == request ? $0.check : nil }
        VStack(alignment: .leading, spacing: 12) {
            if let run {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Local revision provenance").font(.subheadline.bold())
                    if let check, let snapshot = check.snapshot {
                        Text(verbatim: run.currency(snapshot) + " · Checked " + check.checkedAt.formatted())
                    } else {
                        Text("Checking local revision and checkout inputs…")
                    }
                }
            }
            if context.checkout != nil {
                Button("Refresh Local Revision") { refresh = UUID() }.disabled(scenePhase != .active)
            }
            ci(check)
            DisclosureGroup("Externally imported evidence") {
                Text("Imported files have unverified revision provenance.").foregroundStyle(.secondary)
                ViewThatFits {
                    HStack { importButtons }
                    VStack(alignment: .leading) { importButtons }
                }
                if let files = controller.imports[context] {
                    if let single = files.single {
                        VerificationArtifactView(label: "Imported", file: single, current: current).id(single.id)
                    }
                    if files.before != nil || files.after != nil {
                        ViewThatFits {
                            HStack(alignment: .top) { pair(files) }
                            VStack(alignment: .leading) { pair(files) }
                        }
                    }
                    Button("Clear Imported Evidence") { controller.clearImports(context: context) }
                }
                if let error { Text(verbatim: error).foregroundStyle(.red) }
            }
            DisclosureGroup("Agent activity summary") {
                if let agent, case .signal(let kind) = agent.state {
                    Text(
                        verbatim: (agent.indicator.badge?.title ?? kind.rawValue)
                            + (agent.observed.map { " · " + $0.formatted() } ?? ""))
                } else {
                    Text("No current agent activity report.")
                }
                Text("Agent activity cannot establish test execution.").foregroundStyle(.secondary)
            }
        }.font(.caption)
            .fileImporter(isPresented: $picker, allowedContentTypes: [.item]) { result in
                receive(result, slot: slot)
            }
            .task(id: request) {
                guard scenePhase == .active, let checkout = context.checkout else { return }
                let git = ReviewGit(store: controller.runner.store)
                repeat {
                    let check = await VerificationRevisionCheck.read(checkout, git: git, includeInputs: run != nil)
                    guard !Task.isCancelled, current() else { return }
                    revision = (request, check)
                    guard run != nil || showCI else { return }
                    do { try await Task.sleep(for: .seconds(5)) } catch { return }
                } while !Task.isCancelled && current()
            }
    }

    private func ci(_ check: VerificationRevisionCheck?) -> some View {
        let rows = matchingChecks(check)
        return DisclosureGroup("CI checks · Cached GitHub rollups", isExpanded: $showCI) {
            if check == nil, context.checkout != nil {
                Text("Checking the selected checkout revision…")
            } else if rows.isEmpty {
                Text("No cached PR check rollup matches the selected checkout commit.")
            }
            ForEach(rows) { row in
                VStack(alignment: .leading) {
                    Text(verbatim: "\(row.baseRepository.slug)#\(row.number) · \(row.status)")
                    Text(verbatim: "\(row.headRepository.slug) · \(row.commit)")
                    Text(verbatim: "GitHub @\(row.account.login) · \(row.observed.formatted())")
                        .foregroundStyle(.secondary).textSelection(.enabled)
                }
            }
            Text("Rollups describe the GitHub commit. They do not identify tests or cover local changes.")
                .foregroundStyle(.secondary)
        }
    }

    private func matchingChecks(_ check: VerificationRevisionCheck?) -> [PullRequestsController.CheckSnapshot] {
        guard showCI, let session = context.sessionID, let repository = check?.repository, let oid = check?.revision
        else { return [] }
        return pullRequests.checks(session: session, repository: repository, revision: oid)
    }

    @ViewBuilder private var importButtons: some View {
        Button("Import File") { select(.single) }.disabled(importing)
        Button("Choose Before") { select(.before) }.disabled(importing)
        Button("Choose After") { select(.after) }.disabled(importing)
    }

    @ViewBuilder private func pair(_ files: VerificationImports) -> some View {
        if let before = files.before {
            VerificationArtifactView(label: "Before", file: before, current: current).id(before.id)
        } else {
            Text("Before file unavailable")
        }
        if let after = files.after {
            VerificationArtifactView(label: "After", file: after, current: current).id(after.id)
        } else {
            Text("After file unavailable")
        }
    }

    private func select(_ newSlot: VerificationImports.Slot) {
        guard current() else { return }
        slot = newSlot
        picker = true
    }

    private func receive(_ result: Result<URL, any Error>, slot: VerificationImports.Slot) {
        guard current() else { return }
        importing = true
        error = nil
        Task {
            defer { importing = false }
            do {
                let url = try result.get()
                let file = try await Task.detached(priority: .utility) { try VerificationEvidenceFile(importing: url) }
                    .value
                if current() { controller.addImport(file, slot: slot, context: context) }
            } catch {
                if current() { self.error = error.localizedDescription }
            }
        }
    }
}

struct VerificationArtifactView: View {
    let label: String
    let file: VerificationEvidenceFile
    let current: @MainActor () -> Bool
    @State private var error: String?
    @State private var thumbnail: CGImage?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: label + " · " + file.name).font(.caption.bold())
            Text(file.importedAt.formatted()).foregroundStyle(.secondary)
            preview
            Button("Save a Local Copy…") { save() }
            if let error { Text(verbatim: error).foregroundStyle(.red) }
        }.frame(maxWidth: .infinity, alignment: .leading)
            .task(id: file.id) {
                if let image = raster {
                    thumbnail = image
                    return
                }
                let frame = await VerificationVideo.thumbnail(file.data)
                if !Task.isCancelled { thumbnail = frame }
            }
    }

    @ViewBuilder private var preview: some View {
        if file.isJUnit {
            if let parsed = file.junit {
                VerificationJUnitResults(
                    report: parsed,
                    ambiguous: Set(
                        Dictionary(grouping: parsed.suites.flatMap(\.tests), by: \.identity)
                            .filter { $0.value.count > 1 }.keys))
            } else {
                Text("JUnit unavailable. The selected report is malformed, unsupported or too large.")
            }
        } else if let image = thumbnail {
            Image(decorative: image, scale: 1).resizable().scaledToFit().frame(maxHeight: 240)
                .accessibilityLabel(label + " preview")
        } else if let text = String(data: file.data.prefix(32 * 1024), encoding: .utf8),
            !text.utf8.contains(0)
        {
            ScrollView { Text(verbatim: text).font(.caption.monospaced()).textSelection(.enabled) }.frame(
                maxHeight: 200)
            if file.data.count > 32 * 1024 { Text("Preview limited to 32 KiB.").foregroundStyle(.secondary) }
        } else {
            Text("Preview unavailable. Save a local copy to inspect this file.")
        }
    }

    private var raster: CGImage? {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard file.data.count <= 8 * 1024 * 1024,
            file.data.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]) || file.data.starts(with: [255, 216, 255]),
            let source = CGImageSourceCreateWithData(file.data as CFData, options),
            let identifier = CGImageSourceGetType(source) as String?,
            [UTType.png.identifier, UTType.jpeg.identifier].contains(identifier),
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any],
            let width = properties[kCGImagePropertyPixelWidth] as? Int, (1...8192).contains(width),
            let height = properties[kCGImagePropertyPixelHeight] as? Int, (1...8192).contains(height),
            width * height <= 20_000_000
        else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(
            source, 0,
            [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 720,
            ] as CFDictionary)
    }

    private func save() {
        guard current() else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = file.name
        guard panel.runModal() == .OK, current(), let destination = panel.url else { return }
        do {
            try file.data.write(to: destination, options: .atomic)
            NSWorkspace.shared.activateFileViewerSelecting([destination])
        } catch {
            self.error = "The local evidence copy could not be saved."
        }
    }
}
