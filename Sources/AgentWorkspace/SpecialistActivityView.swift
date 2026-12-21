import SwiftUI

struct SpecialistActivityView: View {
    let history: SpecialistTabHistory
    let activity: SpecialistObservation?
    let paneWidth: CGFloat

    @Environment(\.workspacePalette) private var palette
    private enum Route: Identifiable {
        case list
        case output(SpecialistWorker.ID)

        var id: Int { 0 }

        var worker: SpecialistWorker.ID? {
            if case .output(let worker) = self { return worker }
            return nil
        }
    }

    @State private var route: Route?

    private static let liveCardSize = CGSize(width: 226, height: 92)
    private static let chevronSize: CGFloat = 28
    private static let buttonSpacing: CGFloat = 2
    private static let cardSpacing: CGFloat = 4

    var body: some View {
        let now = Date.now
        let currentRoute = route
        TimelineView(.explicit(updates(from: now, ticking: currentRoute?.worker != nil))) { timeline in
            let now = timeline.date
            let workers = history.ordered(at: now)
            let reading = activity?.reading(at: now)
            if !workers.isEmpty || history.limited || reading?.hasEvidence == true {
                GeometryReader { space in
                    badge(workers, reading: reading, at: now, space: space.size, route: currentRoute)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                }
            }
        }
    }

    private func badge(
        _ workers: [SpecialistWorker], reading: SpecialistActivity.Reading?, at now: Date, space: CGSize,
        route currentRoute: Route?
    ) -> some View {
        let live = history.workers.filter { $0.status(at: now).live }
            .sorted { $0.row.number < $1.row.number }
        let visible = live.isEmpty ? Array(workers.prefix(1)) : live
        let liveWidth = Self.liveCardSize.width + Self.buttonSpacing + Self.chevronSize
        let gaps = CGFloat(max(0, visible.count - 1)) * Self.cardSpacing
        // Keep the original single-card threshold and leave room below a taller stack.
        let availableHeight = max(Self.chevronSize, space.height - 16)
        let expanded =
            !live.isEmpty && space.width >= liveWidth + 64
            && space.height >= 2 * Self.liveCardSize.height + 8
            && CGFloat(visible.count) * Self.liveCardSize.height + gaps <= availableHeight
        let compactHeight = CGFloat(visible.count) * Self.chevronSize + gaps
        let cards = cards(
            visible, expanded: expanded, historyCount: workers.count,
            notice: noticeTitle(reading), at: now)
        return Group {
            if !expanded && visible.count > 1 && compactHeight > availableHeight {
                ScrollView {
                    cards
                }
                .fixedSize(horizontal: true, vertical: false)
                .frame(height: availableHeight)
            } else {
                cards
            }
        }
        .buttonStyle(.plain)
        .font(.caption.weight(.medium))
        .popover(item: $route, arrowEdge: .top) { initial in
            popover(workers, reading: reading, at: now, selected: (currentRoute ?? initial).worker)
        }
    }

    private func cards(
        _ workers: [SpecialistWorker], expanded: Bool, historyCount: Int, notice: String?, at now: Date
    ) -> some View {
        VStack(alignment: .trailing, spacing: Self.cardSpacing) {
            HStack(alignment: expanded ? .top : .center, spacing: Self.buttonSpacing) {
                if let first = workers.first {
                    workerButton(first, expanded: expanded, besideChevron: true, at: now)
                }
                Button {
                    route = .list
                } label: {
                    HStack(spacing: 4) {
                        if workers.isEmpty, let notice {
                            Image(systemName: "hourglass")
                            if paneWidth >= 140 { Text(notice).lineLimit(1) }
                        }
                        Image(systemName: "chevron.down")
                            .font(.caption2.weight(.semibold))
                    }
                    .padding(.horizontal, 7)
                    .frame(width: expanded ? Self.chevronSize : nil, height: Self.chevronSize)
                    .contentShape(Rectangle())
                }
                .accessibilityLabel("Show specialists")
                .accessibilityValue(notice ?? "\(historyCount) specialists")
                .help("Show specialists")
            }
            .background { cardBackground }

            ForEach(workers.dropFirst()) { worker in
                workerButton(worker, expanded: expanded, besideChevron: false, at: now)
                    .background { cardBackground }
            }
        }
        .fixedSize()
    }

    private var cardBackground: some View {
        RoundedRectangle(cornerRadius: 8)
            .fill(palette.base)
            .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(.primary.opacity(0.15)) }
            .allowsHitTesting(false)
    }

    private func workerButton(
        _ worker: SpecialistWorker, expanded: Bool, besideChevron: Bool, at now: Date
    ) -> some View {
        let title = title(worker)
        let status = worker.status(at: now)
        let summary = expanded ? Self.liveSummary(for: worker, at: now) : (current: nil, last: nil)
        let last = summary.last.map { "Last · \($0)" }
        let details = [status.rawValue, summary.current, last].compactMap { $0 }
        return Button {
            route = .output(worker.id)
        } label: {
            if expanded {
                liveLabel(worker, title: title, status: status, current: summary.current, last: last, at: now)
                    .padding(.trailing, besideChevron ? 0 : Self.buttonSpacing + Self.chevronSize)
                    .contentShape(Rectangle())
            } else {
                compactLabel(worker, title: title, at: now)
            }
        }
        .accessibilityLabel("Show output for \(title)")
        .accessibilityValue(details.joined(separator: ", "))
        .help(expanded ? ([title] + details).joined(separator: "\n") : "\(title) · \(status.rawValue)")
    }

    static func liveSummary(for worker: SpecialistWorker, at now: Date) -> (current: String?, last: String?) {
        guard worker.status(at: now).live else { return (nil, nil) }
        let action = worker.row.currentAction(at: now)
        let current = action.flatMap { action in
            action.phase == .started && (action.kind == .permission || worker.row.inFlight.contains(action))
                ? action.title : nil
        }
        let last = worker.actions.first { $0.phase != .started && $0.title != current }?.title
        return (current, last)
    }

    private func liveLabel(
        _ worker: SpecialistWorker, title: String, status: SpecialistActivity.Row.Status,
        current: String?, last: String?, at now: Date
    ) -> some View {
        HStack(spacing: 9) {
            avatar(worker, at: now, width: 72)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: title).font(.callout.weight(.semibold))
                Label(status.rawValue, systemImage: status.symbol).foregroundStyle(tint(status))
                if let current { Text(verbatim: current) }
                if let last {
                    Text(verbatim: last).font(.caption2).foregroundStyle(.secondary)
                }
            }
            .lineLimit(1)
            .truncationMode(.middle)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.leading, 10)
        .frame(width: Self.liveCardSize.width, height: Self.liveCardSize.height)
    }

    private func noticeTitle(_ reading: SpecialistActivity.Reading?) -> String? {
        if reading?.pending.isEmpty == false { return "Launch pending" }
        if reading?.starts.isEmpty == false { return "Specialist started" }
        return nil
    }

    private func updates(from now: Date, ticking: Bool) -> [Date] {
        let reading = activity?.reading(at: now)
        var dates: Set<Date> = [now]
        for row in history.workers where row.current {
            dates.insert(row.row.observed.addingTimeInterval(SpecialistActivity.activityLife))
            dates.insert(row.row.observed.addingTimeInterval(SpecialistActivity.recentLife))
            for action in row.row.pendingPermissions ?? [] {
                dates.insert(action.date.addingTimeInterval(SpecialistActivity.activityLife))
            }
        }
        for launch in reading?.pending ?? [] {
            dates.insert(launch.date.addingTimeInterval(SpecialistActivity.launchLife))
        }
        for start in reading?.starts ?? [] {
            dates.insert(start.date.addingTimeInterval(SpecialistActivity.noticeLife))
        }
        if ticking, let latest = history.workers.filter({ $0.status(at: now).live }).map(\.row.observed).max() {
            let seconds = Int(ceil(latest.addingTimeInterval(SpecialistActivity.activityLife).timeIntervalSince(now)))
            for offset in 1...max(1, seconds) { dates.insert(now.addingTimeInterval(Double(offset))) }
        }
        return dates.filter { $0 >= now }.sorted()
    }

    private func title(_ worker: SpecialistWorker) -> String {
        let role = SpecialistActivity.roleTitle(worker.row.role)
        let sameRole = history.workers.filter { SpecialistActivity.roleTitle($0.row.role) == role }
        let title = SpecialistActivity.roleTitle(worker.row.role, number: sameRole.count > 1 ? worker.row.number : nil)
        let duplicates = sameRole.filter { $0.row.number == worker.row.number }
        guard duplicates.count > 1, let ordinal = duplicates.firstIndex(where: { $0.id == worker.id }) else {
            return title
        }
        return "\(title) · \(worker.program.title) \(ordinal + 1)"
    }

    private func compactLabel(_ worker: SpecialistWorker, title: String, at now: Date) -> some View {
        let status = worker.status(at: now)
        let showStatus = paneWidth >= 220
        return HStack(spacing: 5) {
            avatar(worker, at: now, width: 25)
            if paneWidth >= 130 {
                Text(verbatim: title)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: min(128, paneWidth - (showStatus ? 158 : 100)), alignment: .leading)
            }
            Image(systemName: status.symbol).foregroundStyle(tint(status))
            if showStatus { Text(status.rawValue).foregroundStyle(tint(status)) }
        }
        .padding(.horizontal, 6)
        .frame(height: Self.chevronSize)
        .contentShape(Rectangle())
    }

    private func popover(
        _ workers: [SpecialistWorker], reading: SpecialistActivity.Reading?, at now: Date,
        selected: SpecialistWorker.ID?
    ) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                if selected != nil {
                    Button("Back", systemImage: "chevron.left") { route = .list }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                }
                Text(selected == nil ? "Specialists" : "Specialist output").font(.headline)
                Spacer()
                Button("Close", systemImage: "xmark") { route = nil }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
            }
            .padding(10)
            Divider()
            if let selected {
                if let worker = workers.first(where: { $0.id == selected }) {
                    SpecialistOutputView(
                        worker: worker, title: title(worker),
                        status: worker.status(at: now), now: now, tint: tint(worker.status(at: now))
                    )
                    .id(selected)
                } else {
                    Text("This specialist is no longer in recent activity.")
                        .foregroundStyle(.secondary)
                        .frame(maxHeight: .infinity)
                }
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(workers) { worker in
                            let status = worker.status(at: now)
                            Button {
                                route = .output(worker.id)
                            } label: {
                                HStack(spacing: 8) {
                                    avatar(worker, at: now, width: 35)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(verbatim: title(worker)).fontWeight(.semibold)
                                        let action =
                                            status.live ? worker.row.currentAction(at: now) : worker.actions.first
                                        if let action {
                                            let label =
                                                !status.live && action.phase == .started
                                                ? "Last · \(action.title)" : action.title
                                            Text(verbatim: label).font(.caption).foregroundStyle(.secondary)
                                        }
                                    }
                                    .lineLimit(1)
                                    Spacer(minLength: 4)
                                    Label(status.rawValue, systemImage: status.symbol).foregroundStyle(tint(status))
                                }
                                .padding(7)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(palette.canvas, in: RoundedRectangle(cornerRadius: 7))
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel(title(worker))
                            .accessibilityValue(status.rawValue)
                            .accessibilityHint("Show output")
                        }
                        ForEach(reading?.pending ?? []) { launch in
                            Label(
                                "\(SpecialistActivity.roleTitle(launch.role)) · Launch pending",
                                systemImage: "hourglass"
                            )
                            .foregroundStyle(palette.attention)
                        }
                        ForEach(Array((reading?.starts ?? []).enumerated()), id: \.offset) { _, start in
                            Label("\(SpecialistActivity.roleTitle(start.role)) · Started", systemImage: "person")
                        }
                        if history.limited {
                            Label("Showing up to 24 recent specialists", systemImage: "info.circle")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .padding(8)
                }
                .accessibilityLabel("Recent specialists")
            }
        }
        .frame(
            width: selected == nil ? 340 : 400,
            height: selected == nil ? listHeight(workers.count, reading: reading) : 365
        )
        .background(palette.base)
        .onExitCommand { route = nil }
    }

    private func listHeight(_ count: Int, reading: SpecialistActivity.Reading?) -> CGFloat {
        let notices = (reading?.starts.count ?? 0) + (reading?.pending.count ?? 0) + (history.limited ? 1 : 0)
        return min(355, 56 + CGFloat(count) * 52 + CGFloat(notices) * 23)
    }

    private func tint(_ status: SpecialistActivity.Row.Status) -> Color {
        switch status {
        case .active: palette.working
        case .waiting: palette.attention
        case .stopped: palette.done
        case .recent, .lastReported: .secondary
        }
    }

    private func avatar(_ worker: SpecialistWorker, at now: Date, width: CGFloat) -> some View {
        let pose: SpecialistAvatar.Pose
        switch worker.status(at: now) {
        case .active:
            let action = worker.row.currentAction(at: now)
            pose = action?.phase == .started && action?.kind != .model ? .typing : .thinking
        case .waiting: pose = .waiting
        case .lastReported: pose = .quiet
        case .recent: pose = .recent
        case .stopped: pose = .done
        }
        return SpecialistAvatar(number: worker.row.number, pose: pose)
            .frame(width: width, height: width * 0.8)
            .accessibilityHidden(true)
    }
}

private struct SpecialistOutputView: View {
    let worker: SpecialistWorker
    let title: String
    let status: SpecialistActivity.Row.Status
    let now: Date
    let tint: Color

    private struct Lookup: Equatable {
        let date: Date
        let codex: SpecialistCodexLookup?
    }

    @State private var output: SpecialistOutput?
    @State private var loading = true

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 9) {
                HStack(alignment: .firstTextBaseline) {
                    Text(verbatim: title).fontWeight(.semibold)
                    Spacer()
                    Label(status.rawValue, systemImage: status.symbol).foregroundStyle(tint)
                    if let elapsed = worker.row.elapsed(at: status.live ? now : .distantFuture) {
                        Text(
                            Duration.seconds(elapsed.rounded(.down)).formatted(
                                .time(pattern: elapsed >= 3600 ? .hourMinuteSecond : .minuteSecond))
                        )
                        .monospacedDigit().foregroundStyle(.secondary)
                    }
                }
                if loading {
                    ProgressView("Loading output…").controlSize(.small)
                } else if let output {
                    if output.messages.isEmpty, !output.truncated {
                        Text("No messages yet").foregroundStyle(.secondary)
                    }
                    ForEach(Array(output.messages.enumerated()), id: \.offset) { index, message in
                        if index > 0 { Divider() }
                        Text(verbatim: message)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if output.truncated {
                        Label("Output truncated", systemImage: "info.circle").foregroundStyle(.secondary)
                    }
                } else {
                    Text("Local output unavailable").foregroundStyle(.secondary)
                }
                Divider()
                Text("Recent activity").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                if worker.row.stopped { entry("Turn ended", at: worker.row.observed) }
                ForEach(Array(worker.actions.enumerated()), id: \.offset) { _, action in
                    entry(action.title, at: action.date)
                }
                if let started = worker.row.started {
                    entry("Started", at: started)
                } else if worker.actions.isEmpty, !worker.row.stopped {
                    entry("Last reported", at: worker.row.observed)
                }
            }
            .padding(10)
            .accessibilityElement(children: .contain)
        }
        .task(id: Lookup(date: worker.lookupDate, codex: worker.row.lookup)) {
            let reader = SpecialistOutputReader()
            var previous: SpecialistOutputReader.Snapshot?
            repeat {
                let read = Task.detached(priority: .utility) { [worker, previous] in
                    reader.refresh(worker, previous: previous)
                }
                let result = await withTaskCancellationHandler {
                    await read.value
                } onCancel: {
                    read.cancel()
                }
                guard !Task.isCancelled else { return }
                previous = result
                if output != result?.output { output = result?.output }
                loading = false
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
            } while !Task.isCancelled
        }
    }

    private func entry(_ label: String, at date: Date) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(verbatim: label)
            Spacer()
            Text(date, format: .dateTime.hour().minute().second())
                .monospacedDigit().foregroundStyle(.secondary)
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
