import SwiftUI

// The terminal is always the first child. Resizing or toggling the second
// child only changes their placement, keeping the Ghostty display mounted.
struct SpecialistTerminalLayout: Layout {
    let showsPanel: Bool
    let collapsed: Bool
    private static let minimumDetailHeight: CGFloat = 120

    func frames(in size: CGSize) -> (terminal: CGRect, panel: CGRect) {
        let whole = CGRect(origin: .zero, size: size)
        guard showsPanel else { return (whole, .zero) }
        if !collapsed, size.width >= 540, size.height >= Self.minimumDetailHeight {
            let width = min(308, max(224, (size.width * 0.35).rounded()))
            return (
                CGRect(x: 0, y: 0, width: size.width - width, height: size.height),
                CGRect(x: size.width - width, y: 0, width: width, height: size.height)
            )
        }
        let share = (size.height * 0.48).rounded(.down)
        let maximum: CGFloat = collapsed || share < Self.minimumDetailHeight ? 28 : 224
        let height = min(size.height, min(maximum, max(18, share)))
        return (
            CGRect(x: 0, y: 0, width: size.width, height: size.height - height),
            CGRect(x: 0, y: size.height - height, width: size.width, height: height)
        )
    }

    static func compactDisclosure(height: CGFloat, collapsed: Bool) -> Bool {
        height < (collapsed ? 27 : minimumDetailHeight)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let frames = frames(in: bounds.size)
        for (view, frame) in zip(subviews, [frames.terminal, frames.panel]) {
            view.place(
                at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                anchor: .topLeading, proposal: ProposedViewSize(frame.size))
        }
    }
}

struct SpecialistActivityView: View {
    let activity: SpecialistObservation
    let toggle: () -> Void
    @Environment(\.workspacePalette) private var palette
    @State private var showingCompactPanel = false

    var body: some View {
        let now = Date.now
        let reading = activity.reading(at: now)
        GeometryReader { space in
            let compact = SpecialistTerminalLayout.compactDisclosure(
                height: space.size.height, collapsed: activity.collapsed)
            TimelineView(.explicit(ticks(for: reading, from: now, ticking: !compact || showingCompactPanel))) { timeline in
                if let current = activity.reading(at: timeline.date) {
                    if compact {
                        compactDisclosure(current, at: timeline.date)
                    } else {
                        contents(current, at: timeline.date)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(palette.base)
        .overlay { Rectangle().strokeBorder(Color.primary.opacity(0.1)).allowsHitTesting(false) }
        .clipped()
    }

    // A collapsed disclosure refreshes at evidence expiry, without an elapsed-time clock.
    private func ticks(for reading: SpecialistActivity.Reading?, from now: Date, ticking: Bool) -> [Date] {
        guard let reading else { return [now] }
        let live = reading.rows.filter { $0.status(at: now).live }
        let transitions = live.map { $0.observed.addingTimeInterval(SpecialistActivity.activityLife) }
            + reading.starts.map { $0.date.addingTimeInterval(SpecialistActivity.noticeLife) }
            + reading.pending.map { $0.date.addingTimeInterval(SpecialistActivity.launchLife) }
        var updates = Set(transitions.filter { $0 > now })
        updates.insert(now)
        for row in live {
            for permission in row.pendingPermissions ?? [] {
                let expiry = permission.date.addingTimeInterval(SpecialistActivity.activityLife)
                if expiry > now { updates.insert(expiry) }
            }
        }
        for row in reading.rows where row.status(at: now) == .recent {
            updates.insert(row.observed.addingTimeInterval(SpecialistActivity.recentLife))
        }
        if ticking, !activity.collapsed || showingCompactPanel {
            if let last = live.map(\.observed).max() {
                let until = last.addingTimeInterval(SpecialistActivity.activityLife)
                for seconds in 0..<Int(ceil(until.timeIntervalSince(now))) {
                    updates.insert(now.addingTimeInterval(Double(seconds)))
                }
            }
        }
        return updates.sorted()
    }

    private func contents(_ reading: SpecialistActivity.Reading, at now: Date) -> some View {
        VStack(spacing: 0) {
            heading(reading, at: now)
            if !activity.collapsed {
                let statuses = summary(reading, at: now)
                if !statuses.isEmpty {
                    statusLabels(statuses)
                        .padding(.horizontal, 10).padding(.bottom, 5)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(palette.banner)
                        .accessibilityHidden(true)
                }
                Divider()
                cards(reading, at: now)
            }
        }
    }

    private func compactDisclosure(_ reading: SpecialistActivity.Reading, at now: Date) -> some View {
        let counts = summary(reading, at: now)
        return Button { showingCompactPanel.toggle() } label: {
            HStack(spacing: 5) {
                headingTitle(reading.rows.count)
                Spacer(minLength: 0)
                if !counts.isEmpty { statusLabels(counts) }
                Image(systemName: "chevron.up").font(.caption2)
            }
            .padding(.horizontal, 6)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(palette.banner)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Show specialists")
        .accessibilityValue(accessibilitySummary(reading, counts))
        .popover(isPresented: $showingCompactPanel, arrowEdge: .top) {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    headingTitle(reading.rows.count)
                    Spacer()
                    Button("Close", systemImage: "xmark") { showingCompactPanel = false }
                        .labelStyle(.iconOnly).buttonStyle(.borderless)
                }
                .padding(10)
                if !counts.isEmpty {
                    statusLabels(counts).padding(.horizontal, 10).padding(.bottom, 8)
                }
                Divider()
                cards(reading, at: now)
            }
            .frame(width: 300, height: 355)
            .background(palette.base)
        }
    }

    private func cards(_ reading: SpecialistActivity.Reading, at now: Date) -> some View {
        GeometryReader { space in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    rows(reading, at: now, compact: space.size.width < 250 || space.size.height < 130)
                }
                .padding(8)
            }
            .accessibilityLabel("Specialist activity")
        }
    }

    private func headingTitle(_ count: Int) -> some View {
        HStack(spacing: 5) {
            Image(systemName: "person.2.fill").foregroundStyle(palette.accent)
            Text("Specialists").font(.system(size: 13, weight: .semibold))
            if count > 0 {
                Text(count.formatted())
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .padding(.horizontal, 5).padding(.vertical, 1)
                    .background(.primary.opacity(0.08), in: Capsule())
            }
        }
        .lineLimit(1)
        .layoutPriority(1)
    }

    private func accessibilitySummary(_ reading: SpecialistActivity.Reading, _ statuses: [Summary]) -> String {
        (["\(reading.rows.count) specialists"] + statuses.map { "\($0.count) \($0.title)" })
            .joined(separator: ", ")
    }

    private func heading(_ reading: SpecialistActivity.Reading, at now: Date) -> some View {
        let count = reading.rows.count
        let statuses = summary(reading, at: now)
        return Button(action: toggle) {
            HStack(spacing: 6) {
                headingTitle(count)
                Spacer(minLength: 0)
                if activity.collapsed, !statuses.isEmpty {
                    statusLabels(statuses)
                }
                Image(systemName: activity.collapsed ? "chevron.right" : "chevron.down")
                    .font(.caption2.weight(.bold)).foregroundStyle(.secondary)
            }
            .lineLimit(1)
            .padding(.horizontal, 10)
            .frame(height: activity.collapsed ? 27 : 34)
            .background(palette.banner)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(activity.collapsed ? "Expand specialists" : "Collapse specialists")
        .accessibilityValue(accessibilitySummary(reading, statuses))
    }

    private struct Summary {
        let count: Int
        let title: String
        let symbol: String
        let color: Color
    }

    private func summary(_ reading: SpecialistActivity.Reading, at now: Date) -> [Summary] {
        let counts = Dictionary(grouping: reading.rows) { $0.status(at: now) }.mapValues(\.count)
        var result = SpecialistActivity.Row.Status.allCases.compactMap { status -> Summary? in
            guard let count = counts[status] else { return nil }
            return Summary(count: count, title: status.rawValue, symbol: status.symbol, color: tint(status))
        }
        if !reading.pending.isEmpty {
            result.append(Summary(count: reading.pending.count, title: "Launch pending",
                                  symbol: "hourglass", color: palette.accent))
        }
        return result
    }

    private func tint(_ status: SpecialistActivity.Row.Status) -> Color {
        switch status {
        case .active: palette.working
        case .waiting: palette.attention
        case .stopped: palette.done
        case .recent, .lastReported: .secondary
        }
    }

    private func statusLabels(_ statuses: [Summary]) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) {
                ForEach(statuses, id: \.title) { item in
                    Text("\(item.count) \(item.title)").foregroundStyle(item.color)
                }
            }
            .fixedSize()
            HStack(spacing: 5) {
                ForEach(statuses, id: \.title) { item in
                    Label(item.count.formatted(), systemImage: item.symbol)
                        .labelStyle(.titleAndIcon)
                        .foregroundStyle(item.color)
                }
            }
            .fixedSize()
            Image(systemName: "ellipsis.circle")
        }
        .font(.caption2.weight(.medium))
        .help(statuses.map { "\($0.count) \($0.title)" }.joined(separator: " · "))
    }

    @ViewBuilder
    func rows(_ reading: SpecialistActivity.Reading, at now: Date, compact: Bool) -> some View {
        ForEach(reading.pending) { launch in
            HStack(spacing: 6) {
                Image(systemName: "hourglass")
                Text(launch.role).fontWeight(.semibold).truncationMode(.middle)
                Spacer(minLength: 0)
                Text("Launch pending").fixedSize()
            }
            .font(.caption)
            .lineLimit(1)
            .foregroundStyle(palette.attention)
            .padding(8)
            .background(palette.attention.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            .help("Codex requested a launch. Waiting for the spawn tool to return.")
        }
        ForEach(Array(reading.starts.enumerated()), id: \.offset) { index, start in
            HStack(spacing: 8) {
                SpecialistAvatar(number: index + 1, pose: .thinking).frame(width: 45, height: 36)
                Text(start.role).fontWeight(.semibold).truncationMode(.middle)
                Spacer(minLength: 0)
                Text("Started").foregroundStyle(palette.working)
            }
            .lineLimit(1)
            .font(.callout)
            .padding(8)
            .background(palette.canvas, in: RoundedRectangle(cornerRadius: 10))
            .help("Copilot reported a start without a matching agent ID.")
        }
        let roles = Dictionary(grouping: reading.rows, by: \.role)
        ForEach(reading.rows) { row in
            SpecialistCard(row: row, now: now, duplicate: roles[row.role, default: []].count > 1, compact: compact)
        }
        if reading.limited {
            Label("Showing up to 24 recent specialists", systemImage: "info.circle")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct SpecialistCard: View {
    let row: SpecialistActivity.Row
    let now: Date
    let duplicate: Bool
    let compact: Bool
    @Environment(\.workspacePalette) private var palette
    @ViewState private var expanded = false

    private var status: SpecialistActivity.Row.Status { row.status(at: now) }
    private var action: SpecialistAction? { row.currentAction(at: now) }
    private var title: String {
        let role = row.role.replacingOccurrences(of: "_", with: " ").replacingOccurrences(of: "-", with: " ")
        let name = role.prefix(1).uppercased() + role.dropFirst()
        return duplicate ? "\(name) · \(row.number)" : name
    }

    private var color: Color {
        switch status {
        case .active: palette.working
        case .stopped: palette.done
        case .waiting: palette.attention
        case .recent, .lastReported: .secondary
        }
    }

    private var pose: SpecialistAvatar.Pose {
        switch status {
        case .stopped: return .done
        case .waiting: return .waiting
        case .lastReported: return .quiet
        case .recent: return .recent
        case .active:
            if let action, action.phase == .started, action.kind != .model { return .typing }
            return .thinking
        }
    }

    // A result can be the only tagged event available from Copilot.
    // Give it a short acknowledgement without claiming a running agent.
    private var statusTitle: String { status.rawValue }

    private var duration: String? {
        guard let elapsed = row.elapsed(at: now), status != .lastReported || elapsed > 0 else { return nil }
        let duration = Duration.seconds(elapsed.rounded(.down))
        return duration.formatted(.time(pattern: elapsed >= 3600 ? .hourMinuteSecond : .minuteSecond))
    }

    private var displayedTool: String? {
        if status.live, let action, action.phase == .started, let tool = action.tool { return tool }
        return row.tool
    }

    private var displayedAction: SpecialistAction? {
        if action?.kind == .model && (status == .stopped || action?.phase == .returned),
            let tool = row.actions.first(where: { $0.kind != .model && $0.kind != .permission }) { return tool }
        return action
    }

    private var lastToolSummary: String? {
        guard !expanded, status == .active, action?.kind == .model, action?.phase == .started else { return nil }
        let last = row.actions.first {
            $0.phase != .started && $0.kind != .model && $0.kind != .permission && $0.kind != .command
                && ($0.kind != .tool || ($0.tool != nil && $0.tool != "Tool"))
        }
        return last.map { "Last · \($0.title)" }
    }

    private var description: String {
        if let current = displayedAction {
            if !status.live && current.phase == .started { return "Last activity · \(current.title)" }
            return current.title
        }
        if status == .stopped { return "Turn ended" }
        if status == .lastReported { return "No recent updates" }
        return "Getting started"
    }

    var body: some View {
        let lastToolSummary = lastToolSummary
        VStack(alignment: .leading, spacing: 0) {
            Button { expanded.toggle() } label: {
                VStack(alignment: .leading, spacing: 7) {
                    HStack(spacing: compact ? 7 : 10) {
                        let width: CGFloat = compact ? 55 : 70
                        SpecialistAvatar(number: row.number, pose: pose).frame(width: width, height: width * 0.8)
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 3) {
                                Text(verbatim: title)
                                    .font(.system(size: compact ? 12 : 13, weight: .semibold))
                                    .truncationMode(.middle)
                                Spacer(minLength: 0)
                                Image(systemName: expanded ? "chevron.up" : "chevron.down")
                                    .font(.system(size: 9, weight: .bold)).foregroundStyle(.secondary)
                            }
                            HStack(spacing: 5) {
                                Image(systemName: status.symbol).foregroundStyle(color)
                                Text(statusTitle)
                                    .fontWeight(.medium).foregroundStyle(color)
                                Spacer(minLength: 0)
                                if let duration {
                                    Text(duration).monospacedDigit().fixedSize().foregroundStyle(.primary.opacity(0.8))
                                }
                            }
                            .font(.caption)
                            if let tool = displayedTool {
                                Text(verbatim: tool).font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                                    .truncationMode(.middle)
                            }
                        }
                        .lineLimit(1)
                    }
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        Image(systemName: displayedAction?.symbol ?? "sparkle").foregroundStyle(color)
                        Text(verbatim: description)
                            .lineLimit(2).truncationMode(.middle)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .font(.system(size: 12, weight: .medium))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    if let lastToolSummary {
                        Label(lastToolSummary, systemImage: "clock.arrow.circlepath")
                            .font(.caption).foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.middle)
                    }
                    if status == .lastReported || status == .recent {
                        Text("Last reported \(Text(row.observed, style: .relative)) ago")
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                .padding(compact ? 8 : 10)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help([title, description, displayedTool, lastToolSummary,
                   expanded ? "Hide recent activity" : "Show recent activity"]
                .compactMap { $0 }.joined(separator: "\n"))
            .accessibilityLabel([title, statusTitle, duration, description, displayedTool, lastToolSummary]
                .compactMap { $0 }.joined(separator: ", "))
            .accessibilityHint(expanded ? "Hide recent activity" : "Show recent activity")
            .accessibilityValue(expanded ? "Expanded" : "Collapsed")
            if expanded { history }
        }
        .background {
            let shape = RoundedRectangle(cornerRadius: 11, style: .continuous)
            shape.fill(palette.canvas)
                .overlay(shape.fill(LinearGradient(colors: [color.opacity(0.09), .clear],
                                                  startPoint: .topLeading, endPoint: .bottomTrailing)))
                .overlay(shape.strokeBorder(color.opacity(status.live ? 0.35 : 0.18), lineWidth: 1))
        }
    }

    private var history: some View {
        VStack(alignment: .leading, spacing: 7) {
            Divider()
            Text("Recent activity").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            if row.stopped { entry("Turn ended", date: row.observed, symbol: "checkmark.circle") }
            ForEach(Array(row.actions.enumerated()), id: \.offset) { _, action in
                entry(action.title, date: action.date, symbol: action.symbol)
            }
            if let started = row.started { entry("Started", date: started, symbol: "play.circle") }
            if row.stopped {
                Text("The CLI reported a stop. Check the terminal for the outcome.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 10).padding(.bottom, 10)
    }

    private func entry(_ label: String, date: Date, symbol: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Image(systemName: symbol).foregroundStyle(.secondary).frame(width: 13)
            Text(verbatim: label).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Text(date, format: .dateTime.hour().minute().second())
                .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
        }
        .font(.caption)
        .accessibilityElement(children: .combine)
    }
}

private extension SpecialistActivity.Row.Status {
    var symbol: String {
        switch self {
        case .active: "waveform"
        case .waiting: "hourglass"
        case .lastReported: "moon.zzz"
        case .recent: "clock"
        case .stopped: "checkmark.circle.fill"
        }
    }
}

private extension SpecialistAction {
    var symbol: String {
        if phase == .failed || phase == .cancelled { return "exclamationmark.circle" }
        switch kind {
        case .model: return "sparkles"
        case .read: return "doc.text"
        case .edit, .create, .delete: return "pencil"
        case .search, .list: return "magnifyingglass"
        case .test: return "testtube.2"
        case .build: return "hammer"
        case .status, .changes: return "arrow.triangle.branch"
        case .dispatch, .wait: return "person.2"
        case .question: return "questionmark.bubble"
        case .permission: return "lock"
        case .command, .tool: return "terminal"
        }
    }
}
