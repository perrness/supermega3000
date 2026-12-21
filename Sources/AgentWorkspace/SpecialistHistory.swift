import Foundation

struct SpecialistTabScope: Equatable, Hashable, Sendable {
    let session: UUID
    let window: UInt32?
}

struct SpecialistWorker: Equatable, Identifiable, Sendable {
    struct ID: Equatable, Hashable, Sendable {
        let invocation: UUID
        let session: String
        let row: String
    }

    let id: ID
    let program: Program
    var row: SpecialistActivity.Row
    var lookupDate: Date
    var current: Bool
    var earlierActions: [SpecialistAction] = []

    var actions: [SpecialistAction] { row.actions + earlierActions }

    func status(at now: Date) -> SpecialistActivity.Row.Status {
        if row.stopped { return .stopped }
        return current ? row.status(at: now) : .lastReported
    }
}

struct SpecialistTabHistory: Equatable {
    private static let limit = 24

    private(set) var workers: [SpecialistWorker] = []
    private(set) var limited = false

    mutating func observe(_ observation: SpecialistObservation?, at now: Date) {
        let previouslyCurrent = Set(workers.lazy.filter(\.current).map(\.id))
        for index in workers.indices { workers[index].current = false }
        guard let observation, let snapshot = observation.snapshot, let reading = observation.reading(at: now) else {
            return
        }
        limited = limited || reading.limited
        for row in reading.rows {
            let id = SpecialistWorker.ID(invocation: snapshot.id, session: snapshot.session, row: row.id)
            let lookupDate = reading.lookupDates[row.id] ?? row.observed
            if let index = workers.firstIndex(where: { $0.id == id }) {
                let previous = workers[index].row
                workers[index].lookupDate = min(workers[index].lookupDate, lookupDate)
                if !previous.stopped, row.stopped || row.observed >= previous.observed {
                    // A fresh row can omit actions from before an observation gap.
                    let earlier = workers[index].actions.filter { $0.date < observation.since }
                    workers[index].earlierActions = Array(
                        earlier.prefix(max(0, SpecialistActivity.historyLimit - row.actions.count)))
                    workers[index].row = row
                }
                let newReport =
                    row.observed > previous.observed
                    || (row.observed == previous.observed && previouslyCurrent.contains(id))
                workers[index].current = newReport && !workers[index].row.stopped
            } else {
                workers.append(
                    SpecialistWorker(
                        id: id, program: snapshot.program, row: row,
                        lookupDate: lookupDate, current: !row.stopped))
            }
        }
        if workers.count > Self.limit {
            workers = Array(ordered(at: now).prefix(Self.limit))
            limited = true
        }
    }

    func ordered(at now: Date) -> [SpecialistWorker] {
        workers.sorted {
            let live = $0.status(at: now).live
            let otherLive = $1.status(at: now).live
            if live != otherLive { return live }
            if $0.row.observed != $1.row.observed { return $0.row.observed > $1.row.observed }
            if $0.row.number != $1.row.number { return $0.row.number < $1.row.number }
            // Preserve insertion order for ties, including identical row numbers from different invocations.
            return false
        }
    }
}
