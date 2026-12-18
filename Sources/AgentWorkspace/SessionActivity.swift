import Foundation

struct SessionCheckoutLocation: Equatable, Identifiable, Sendable {
    let checkout: ReviewCheckout
    let branch: String
    let prefixes: LocationPrefixes

    var id: String { checkout.path }
    var directory: DirectoryID { checkout.managed?.directory ?? checkout.linked?.directory ?? checkout.repository.directory }
    var admin: DirectoryID { checkout.managed?.admin ?? checkout.linked?.admin ?? checkout.repository.gitDirectory }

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
        guard let inventory, let location = inventory.deepestMatch(prefixes), location.existed(at: date) else { return nil }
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
        return inventory?.checkouts.filter { location in
            !active.contains(location.id) && used[location.id]?.branch.utf8.elementsEqual(location.branch.utf8) == true
                && pins[location.id] == Pin(directory: location.directory, admin: location.admin)
        }.max {
            (used[$0.id]?.date ?? .distantPast, $0.id) < (used[$1.id]?.date ?? .distantPast, $1.id)
        }
    }
}
