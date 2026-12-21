package enum InstallerRecovery {
    package enum LaunchOutcome: Sendable {
        case acknowledged
        case failed
        case terminatedBeforeAcknowledgement
        case runningUnacknowledged
        case timedOut
    }

    package enum Decision: Equatable {
        case installed
        case restoredPreviousVersion
        case manualRecovery
    }

    package static func resolve(_ outcome: LaunchOutcome, restore: () throws -> Void) -> Decision {
        switch outcome {
        case .acknowledged:
            return .installed
        case .failed, .terminatedBeforeAcknowledgement:
            do {
                try restore()
                return .restoredPreviousVersion
            } catch {
                return .manualRecovery
            }
        case .runningUnacknowledged:
            // A running app with no acknowledgement may already own user work.
            return .manualRecovery
        case .timedOut:
            // Launch Services can still open this path after our wait ended.
            return .manualRecovery
        }
    }
}
