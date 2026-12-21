import SwiftUI

struct SessionActivityButton: View {
    struct AttachActions {
        let openInGhostty: () -> Void
        let openDisabled: Bool
        let copyAttachCommand: () -> Void
    }

    let session: WorkspaceSession
    let activity: SessionActivity
    var compact = false
    var attachActions: AttachActions? = nil
    @Environment(\.workspacePalette) private var palette
    @Environment(\.backgroundProminence) private var prominence
    @State private var shown = false

    private var tint: Color { prominence == .increased ? .white : palette.accent }
    private var waiting: Bool { activity.specialists.contains { $0.status == .waiting } }
    private var specialist: SessionActivity.Specialist? {
        activity.specialists.first { $0.status == .waiting } ?? activity.specialists.first
    }
    private var app: TerminalApp? { activity.apps.first { !$0.ports.isEmpty } ?? activity.apps.first }
    private var live: SessionCheckoutLocation? { activity.live.first { $0.id != activity.launch?.id } }
    private var location: SessionCheckoutLocation? { live ?? activity.last }

    var body: some View {
        Button {
            shown.toggle()
        } label: {
            if compact {
                Image(systemName: "waveform.path")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(tint)
            } else {
                HStack(spacing: 7) {
                    VStack(alignment: .leading, spacing: 4) {
                        if specialist != nil || !activity.apps.isEmpty {
                            ViewThatFits(in: .horizontal) {
                                HStack(spacing: 9) {
                                    specialistLabel
                                    appLabel
                                }
                                VStack(alignment: .leading, spacing: 3) {
                                    specialistLabel
                                    appLabel
                                }
                            }
                        }
                        if let location {
                            HStack(spacing: 5) {
                                Image(systemName: live == nil ? "clock.arrow.circlepath" : "arrow.triangle.branch")
                                    .foregroundStyle(tint)
                                Text(live == nil ? "Last used" : "In use")
                                    .foregroundStyle(.secondary)
                                Text(verbatim: ReviewFile.display(location.branch))
                                    .font(.caption.monospaced().weight(.medium))
                                    .truncationMode(.middle)
                            }
                        }
                        if specialist == nil, activity.apps.isEmpty, location == nil {
                            Label("Session activity", systemImage: "waveform.path")
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 2)
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold)).foregroundStyle(tint)
                        .accessibilityHidden(true)
                }
                .font(.caption)
                .lineLimit(1)
                .padding(.vertical, 5).padding(.horizontal, 7)
                .background(tint.opacity(0.08), in: RoundedRectangle(cornerRadius: 5))
                .contentShape(Rectangle())
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Session activity")
        .accessibilityValue(accessibilitySummary)
        .help(
            attachActions == nil
                ? "Show specialists, apps, ports and worktrees"
                : "Show session activity and options to attach from another terminal"
        )
        .popover(isPresented: $shown, arrowEdge: compact ? .bottom : .trailing) {
            SessionActivityDetail(session: session, activity: activity, attachActions: attachActions)
        }
    }

    @ViewBuilder private var specialistLabel: some View {
        if let specialist {
            HStack(spacing: 4) {
                Image(systemName: waiting ? "exclamationmark.bubble" : "person.2")
                    .foregroundStyle(waiting && prominence != .increased ? palette.attention : tint)
                Text(verbatim: SpecialistActivity.roleTitle(specialist.role)).lineLimit(1)
                if activity.specialists.count > 1 {
                    Text("+\(activity.specialists.count - 1)").monospacedDigit().foregroundStyle(.secondary)
                }
            }
        }
    }

    @ViewBuilder private var appLabel: some View {
        if let app {
            HStack(spacing: 4) {
                Image(systemName: "server.rack").foregroundStyle(tint)
                Text(verbatim: ReviewFile.display(app.name)).lineLimit(1)
                if let port = app.ports.first { Text(verbatim: ":\(port)").monospaced().fixedSize() }
                let additional = activity.apps.count - 1
                if additional > 0 { Text("+\(additional)").monospacedDigit().foregroundStyle(.secondary) }
            }
        }
    }

    private var accessibilitySummary: String {
        var parts: [String] = []
        if let specialist {
            parts.append(
                "\(SpecialistActivity.roleTitle(specialist.role)), \(specialist.status.rawValue), \(activity.specialists.count) specialists"
            )
        }
        if let app {
            parts.append("\(app.name), \(app.ports.map(String.init).joined(separator: ", "))")
        }
        if let location { parts.append("\(live == nil ? "Last used" : "In use") \(location.branch)") }
        return parts.joined(separator: ". ")
    }
}

private struct SessionActivityDetail: View {
    let session: WorkspaceSession
    let activity: SessionActivity
    let attachActions: SessionActivityButton.AttachActions?
    @Environment(\.workspacePalette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "waveform.path").foregroundStyle(palette.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Session activity").font(.headline)
                    Text(verbatim: session.nameAndProgram).font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background { WorkspaceBanner().opacity(0.55) }
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    VStack(alignment: .leading, spacing: 8) {
                        let launchInUse = activity.live.contains { $0.id == session.directory.path }
                        location(
                            launchInUse ? "Launch folder · In use" : "Launch folder",
                            path: session.directory.path, branch: activity.launch?.branch,
                            symbol: "location", emphasized: launchInUse)
                        ForEach(activity.live.filter { $0.id != session.directory.path }) { place in
                            location(
                                "In use", path: place.id, branch: place.branch,
                                symbol: "arrow.triangle.branch", emphasized: true)
                        }
                        if let last = activity.last {
                            location(
                                "Last used", path: last.id, branch: last.branch,
                                symbol: "clock.arrow.circlepath", emphasized: false)
                            if let usage = activity.lastReport {
                                HStack(spacing: 4) {
                                    if let title = usage.tabTitle { Text(verbatim: title + " ·") }
                                    Text(usage.date, style: .relative)
                                }
                                .font(.caption).foregroundStyle(.secondary)
                                .padding(.leading, 22)
                            }
                        }
                    }
                    ForEach(activity.tabs) { tab in
                        tabDetail(tab)
                    }
                    if activity.tabs.isEmpty {
                        Label("Waiting for a terminal sample", systemImage: "clock")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .defaultScrollAnchor(.top)
            .frame(minHeight: 110, idealHeight: 320, maxHeight: 430)
            if let attachActions {
                Divider()
                HStack {
                    Button("Open in Ghostty.app", action: attachActions.openInGhostty)
                        .disabled(attachActions.openDisabled)
                    Button("Copy Attach Command", action: attachActions.copyAttachCommand)
                        .help("Use in another terminal while the tmux session exists")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
            }
        }
        .frame(width: 378)
        .environment(\.backgroundProminence, .standard)
    }

    private func location(
        _ label: String, path: String, branch: String?, symbol: String, emphasized: Bool
    ) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: symbol).foregroundStyle(emphasized ? palette.accent : Color.secondary)
                .frame(width: 14)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(label).font(.caption.weight(.semibold))
                    if let branch {
                        Text(verbatim: ReviewFile.display(branch)).font(.caption.monospaced())
                            .lineLimit(1).truncationMode(.middle)
                    }
                }
                Text(verbatim: ReviewFile.display(path)).font(.caption.monospaced())
                    .foregroundStyle(.secondary).textSelection(.enabled)
                    .lineLimit(2).truncationMode(.middle)
            }
        }
        .accessibilityElement(children: .combine)
        .help([branch, path].compactMap { $0 }.map(ReviewFile.display).joined(separator: "\n"))
    }

    private func tabDetail(_ tab: SessionActivity.Tab) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(tab.title, systemImage: "terminal").font(.callout.weight(.semibold))
                Spacer()
                if tab.active {
                    Text("Selected tab").font(.caption).foregroundStyle(.secondary)
                }
            }
            if !tab.specialists.isEmpty {
                let roles = Dictionary(grouping: tab.specialists, by: \.role)
                ForEach(tab.specialists) { specialist in
                    let duplicate = (roles[specialist.role]?.count ?? 0) > 1
                    let title = SpecialistActivity.roleTitle(
                        specialist.role, number: duplicate ? specialist.number : nil)
                    HStack(spacing: 7) {
                        SpecialistAvatar(
                            number: specialist.number,
                            pose: specialist.status == .waiting ? .waiting : .thinking, animates: false
                        )
                        .frame(width: 25, height: 20).clipShape(RoundedRectangle(cornerRadius: 4))
                        Text(verbatim: title).font(.callout).lineLimit(1)
                        Spacer()
                        Text(specialist.status.rawValue)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(specialist.status == .waiting ? palette.attention : palette.accent)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            ForEach(tab.apps) { app in
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    Image(systemName: "server.rack").foregroundStyle(palette.accent)
                    Text(verbatim: ReviewFile.display(app.name)).font(.callout).lineLimit(1)
                    Spacer()
                    if !app.ports.isEmpty {
                        Text(verbatim: app.ports.map { ":\($0)" }.joined(separator: "  "))
                            .font(.caption.monospaced().weight(.medium)).lineLimit(3)
                            .foregroundStyle(palette.accent)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(palette.accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 4))
                            .textSelection(.enabled)
                            .accessibilityLabel(
                                "Listening TCP ports " + app.ports.map(String.init).joined(separator: ", "))
                    }
                }
            }
            ForEach(tab.locations.filter { $0.id != activity.launch?.id }) { place in
                Label(ReviewFile.display(place.branch), systemImage: "arrow.triangle.branch")
                    .font(.caption.monospaced()).lineLimit(1).truncationMode(.middle)
                    .help(ReviewFile.display(place.branch) + "\n" + ReviewFile.display(place.id))
            }
            if !tab.complete {
                Label(
                    tab.apps.isEmpty ? "App activity unavailable" : "Partial app and port information",
                    systemImage: "exclamationmark.circle"
                )
                .font(.caption).foregroundStyle(.secondary)
            } else if tab.apps.isEmpty, tab.specialists.isEmpty, tab.locations.isEmpty {
                Text("No apps detected").font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(9)
        .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 8))
    }
}
