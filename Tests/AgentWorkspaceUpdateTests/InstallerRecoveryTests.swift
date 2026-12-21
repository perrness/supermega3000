import AgentWorkspaceUpdate
import Testing

struct InstallerRecoveryTests {
    private enum RestoreError: Error {
        case unsafeDestination
        case exchangeFailed
    }

    @Test func acknowledgedLaunchCompletesInstallationWithoutRestoring() {
        let decision = InstallerRecovery.resolve(.acknowledged) {
            Issue.record("An acknowledged launch should never restore the previous version")
        }

        #expect(decision == .installed)
    }

    @Test(arguments: [InstallerRecovery.LaunchOutcome.runningUnacknowledged, .timedOut])
    func uncertainLaunchRequiresManualRecoveryWithoutRestoring(outcome: InstallerRecovery.LaunchOutcome) {
        let decision = InstallerRecovery.resolve(outcome) {
            Issue.record("A launch that may still be running should never restore the previous version")
        }

        #expect(decision == .manualRecovery)
    }

    @Test(arguments: [InstallerRecovery.LaunchOutcome.failed, .terminatedBeforeAcknowledgement])
    func failedLaunchRestoresThePreviousVersionOnce(outcome: InstallerRecovery.LaunchOutcome) {
        var restoreCalls = 0

        let decision = InstallerRecovery.resolve(outcome) {
            restoreCalls += 1
        }

        #expect(decision == .restoredPreviousVersion)
        #expect(restoreCalls == 1)
    }

    @Test(
        arguments: [InstallerRecovery.LaunchOutcome.failed, .terminatedBeforeAcknowledgement],
        [RestoreError.unsafeDestination, .exchangeFailed]
    )
    private func unsuccessfulRestoreRequiresManualRecovery(
        outcome: InstallerRecovery.LaunchOutcome, error: RestoreError
    ) {
        var restoreCalls = 0

        let decision = InstallerRecovery.resolve(outcome) {
            restoreCalls += 1
            throw error
        }

        #expect(decision == .manualRecovery)
        #expect(restoreCalls == 1)
    }
}
