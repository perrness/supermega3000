import Foundation

struct SessionCheckoutLocation: Equatable, Identifiable, Sendable {
    let checkout: ReviewCheckout
    let branch: String
    let prefixes: LocationPrefixes

    var id: String { checkout.path }
    var directory: DirectoryID {
        checkout.managed?.directory ?? checkout.linked?.directory ?? checkout.repository.directory
    }
    var admin: DirectoryID { checkout.managed?.admin ?? checkout.linked?.admin ?? checkout.repository.gitDirectory }

    func matchesCheckout(_ expected: ReviewCheckout) -> Bool {
        guard checkout.repository == expected.repository, checkout.path.utf8.elementsEqual(expected.path.utf8),
            directory == (expected.managed?.directory ?? expected.linked?.directory ?? expected.repository.directory),
            admin == (expected.managed?.admin ?? expected.linked?.admin ?? expected.repository.gitDirectory)
        else { return false }
        // Legacy task records can differ from the scoped task in ReviewContext.
        return checkout.managed?.id == expected.managed?.id && checkout.linked == expected.linked
    }

    func existed(at date: Date) -> Bool {
        for identity in [directory, admin] {
            let birth = Date(timeIntervalSince1970: Double(identity.created) + Double(identity.nanoseconds) / 1e9)
            if birth > date { return false }
        }
        return true
    }
}

struct SessionCheckoutInventory: Sendable {
    let launch: SessionCheckoutLocation
    let checkouts: [SessionCheckoutLocation]

    func deepestMatch(_ prefixes: LocationPrefixes) -> SessionCheckoutLocation? {
        checkouts.filter { prefixes.contains($0.prefixes) }.max { $0.prefixes.depth < $1.prefixes.depth }
    }
}

struct SessionReviewChoices {
    enum Evidence: String {
        case live = "In use"
        case last = "Last used"
    }

    struct Choice: Identifiable {
        let location: SessionCheckoutLocation
        let evidence: Evidence?

        var id: String { location.id }
        var label: String {
            ReviewFile.display(location.branch) + " · " + ReviewFile.display(location.checkout.path)
                + (evidence.map { " · " + $0.rawValue } ?? "")
        }
    }

    let launch: SessionCheckoutLocation?
    let alternatives: [Choice]
    let suggestion: SessionCheckoutLocation?
    private let launchPath: String?

    func compactLabel(for path: String?) -> String {
        guard let path, path != launchPath else { return "Launched checkout" }
        var otherPaths = alternatives.map(\.id).filter { $0 != path }
        if let launchPath { otherPaths.append(launchPath) }
        var suffix = ""
        for component in path.split(separator: "/").reversed() {
            suffix = suffix.isEmpty ? String(component) : "\(component)/\(suffix)"
            if !otherPaths.contains(where: { $0.hasSuffix("/" + suffix) }) {
                return ReviewFile.display(suffix)
            }
        }
        return ReviewFile.display(path)
    }

    init(
        context: ReviewContext, inventory: SessionCheckoutInventory?, live: [SessionCheckoutLocation] = [],
        last: SessionCheckoutLocation? = nil
    ) {
        launchPath = context.checkout?.path
        guard context.sessionID != nil, let checkout = context.checkout, let inventory,
            inventory.launch.matchesCheckout(checkout)
        else {
            launch = nil
            alternatives = []
            suggestion = nil
            return
        }
        launch = inventory.launch
        let observed = Dictionary(grouping: live, by: \.id)
        func matches(_ location: SessionCheckoutLocation, _ evidence: SessionCheckoutLocation) -> Bool {
            location.matchesCheckout(evidence.checkout) && location.branch.utf8.elementsEqual(evidence.branch.utf8)
        }
        var included = Set([inventory.launch.id])
        var current: [Choice] = []
        var recent: [Choice] = []
        var others: [Choice] = []
        for location in inventory.checkouts
        where location.checkout.repository == checkout.repository && included.insert(location.id).inserted {
            if observed[location.id]?.contains(where: { matches(location, $0) }) == true {
                current.append(Choice(location: location, evidence: .live))
            } else if let last, matches(location, last) {
                recent.append(Choice(location: location, evidence: .last))
            } else {
                others.append(Choice(location: location, evidence: nil))
            }
        }
        alternatives = current + recent + others
        suggestion = current.isEmpty ? recent.first?.location : current.count == 1 ? current[0].location : nil
    }
}

struct SessionActivity: Equatable, Sendable {
    struct Specialist: Equatable, Identifiable, Sendable {
        let id: String
        let role: String
        let status: SpecialistActivity.Row.Status
        let number: Int
    }

    struct Tab: Equatable, Identifiable, Sendable {
        let id: UInt32
        let title: String
        let active: Bool
        var specialists: [Specialist] = []
        var apps: [TerminalApp] = []
        var locations: [SessionCheckoutLocation] = []
        var complete: Bool
    }

    var launch: SessionCheckoutLocation?
    var live: [SessionCheckoutLocation] = []
    var last: SessionCheckoutLocation?
    var lastReport: Usage?
    var tabs: [Tab] = []

    struct Usage: Equatable, Sendable {
        let date: Date
        let branch: String
        let tabTitle: String?
    }

    var specialists: [Specialist] { tabs.flatMap(\.specialists) }
    var apps: [TerminalApp] { tabs.flatMap(\.apps) }

    var reviewLocations: [SessionCheckoutLocation] {
        var locations = live.filter { $0.id != launch?.id }
        if let last, last.id != launch?.id, !locations.contains(where: { $0.id == last.id }) {
            locations.append(last)
        }
        return locations
    }
}

struct SessionLocationHistory {
    private struct Pin: Equatable {
        let directory: DirectoryID
        let admin: DirectoryID
    }

    private var pins: [String: Pin] = [:]
    private var used: [String: SessionActivity.Usage] = [:]

    mutating func report(
        _ prefixes: LocationPrefixes, at date: Date, tabTitle: String? = nil, in inventory: SessionCheckoutInventory?
    ) -> SessionCheckoutLocation? {
        guard let inventory, let location = inventory.deepestMatch(prefixes), location.existed(at: date) else {
            return nil
        }
        let pin = Pin(directory: location.directory, admin: location.admin)
        if let previous = pins[location.id] {
            guard previous == pin else { return nil }
        } else {
            guard pins.count < 128 else { return nil }
            pins[location.id] = pin
        }
        if location.id != inventory.launch.id, used[location.id].map({ $0.date < date }) ?? true {
            used[location.id] = SessionActivity.Usage(date: date, branch: location.branch, tabTitle: tabTitle)
        }
        return location
    }

    func report(for location: SessionCheckoutLocation?) -> SessionActivity.Usage? {
        location.flatMap { used[$0.id] }
    }

    func lastUsed(in inventory: SessionCheckoutInventory?, excluding live: [SessionCheckoutLocation])
        -> SessionCheckoutLocation?
    {
        let active = Set(live.map(\.id))
        var latest: (location: SessionCheckoutLocation, date: Date, unique: Bool)?
        for location in inventory?.checkouts ?? [] {
            guard !active.contains(location.id), let usage = used[location.id],
                usage.branch.utf8.elementsEqual(location.branch.utf8),
                pins[location.id] == Pin(directory: location.directory, admin: location.admin)
            else { continue }
            if let current = latest, usage.date <= current.date {
                if usage.date == current.date && location.id != current.location.id {
                    latest?.unique = false
                }
                continue
            }
            latest = (location, usage.date, true)
        }
        guard let latest, latest.unique else { return nil }
        return latest.location
    }
}
