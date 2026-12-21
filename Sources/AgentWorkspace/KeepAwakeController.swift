import Foundation
import IOKit.pwr_mgt
import Observation

@MainActor
@Observable
final class KeepAwakeController {
    enum Choice: CaseIterable {
        case off, fifteenMinutes, thirtyMinutes, oneHour, twoHours, fourHours, untilQuit

        var title: String {
            switch self {
            case .off: "Off"
            case .fifteenMinutes: "15 min"
            case .thirtyMinutes: "30 min"
            case .oneHour: "1 hr"
            case .twoHours: "2 hr"
            case .fourHours: "4 hr"
            case .untilQuit: "Until Quit"
            }
        }

        var seconds: Int {
            switch self {
            case .off, .untilQuit: 0
            case .fifteenMinutes: 15 * 60
            case .thirtyMinutes: 30 * 60
            case .oneHour: 60 * 60
            case .twoHours: 2 * 60 * 60
            case .fourHours: 4 * 60 * 60
            }
        }
    }

    enum Problem: Equatable {
        case acquire, release

        var message: String {
            switch self {
            case .acquire: "Couldn’t start Keep Awake."
            case .release: "Keep Awake may still be active. Choose Off to retry."
            }
        }
    }

    private(set) var choice: Choice = .off
    private(set) var problem: Problem?
    private(set) var deadline: ContinuousClock.Instant?

    private let acquire: @MainActor (Int) -> IOPMAssertionID?
    private let release: @MainActor (IOPMAssertionID) -> Bool
    private let now: @MainActor () -> ContinuousClock.Instant
    private let sleep: @MainActor (ContinuousClock.Instant) async throws -> Void
    @ObservationIgnored private var assertion: IOPMAssertionID?
    @ObservationIgnored private var expiration: Task<Void, Never>?

    init(
        acquire: @escaping @MainActor (Int) -> IOPMAssertionID? = KeepAwakeController.acquireAssertion,
        release: @escaping @MainActor (IOPMAssertionID) -> Bool = KeepAwakeController.releaseAssertion,
        now: @escaping @MainActor () -> ContinuousClock.Instant = { ContinuousClock.now },
        sleep: @escaping @MainActor (ContinuousClock.Instant) async throws -> Void = {
            try await ContinuousClock().sleep(until: $0)
        }
    ) {
        self.acquire = acquire
        self.release = release
        self.now = now
        self.sleep = sleep
    }

    func select(_ choice: Choice) {
        expiration?.cancel()
        expiration = nil
        deadline = nil
        self.choice = .off
        if let assertion {
            guard release(assertion) else {
                problem = .release
                return
            }
            self.assertion = nil
        }
        problem = nil
        guard choice != .off else { return }

        let end = choice.seconds > 0 ? now().advanced(by: .seconds(choice.seconds)) : nil
        guard let assertion = acquire(choice.seconds) else {
            problem = .acquire
            return
        }
        self.assertion = assertion
        self.choice = choice
        deadline = end
        if let end {
            expiration = Task { [weak self, sleep] in
                do {
                    try Task.checkCancellation()
                    try await sleep(end)
                    try Task.checkCancellation()
                } catch { return }
                self?.select(.off)
            }
        }
    }

    var remainingSeconds: Int? {
        guard let deadline else { return nil }
        let remaining = max(.zero, now().duration(to: deadline)).components
        return Int(remaining.seconds) + (remaining.attoseconds > 0 ? 1 : 0)
    }

    static func countdown(_ seconds: Int, compact: Bool = false) -> String {
        if compact {
            if seconds < 60 { return "\(seconds)s" }
            let minutes = (seconds + 59) / 60
            if minutes < 60 { return "\(minutes)m" }
            let remainder = minutes % 60
            return remainder == 0 ? "\(minutes / 60)h" : String(format: "%dh%02d", minutes / 60, remainder)
        }
        let hours = seconds / 3600
        let minutes = (seconds / 60) % 60
        let seconds = seconds % 60
        if hours > 0 { return String(format: "%d:%02d:%02d", hours, minutes, seconds) }
        return String(format: "%d:%02d", minutes, seconds)
    }

    private static func acquireAssertion(seconds: Int) -> IOPMAssertionID? {
        var assertion: IOPMAssertionID = 0
        let status = IOPMAssertionCreateWithDescription(
            kIOPMAssertPreventUserIdleSystemSleep as CFString, "supermega3000 Keep Awake" as CFString,
            nil, nil, nil, Double(seconds), seconds > 0 ? kIOPMAssertionTimeoutActionTurnOff as CFString : nil,
            &assertion)
        return status == kIOReturnSuccess ? assertion : nil
    }

    private static func releaseAssertion(_ assertion: IOPMAssertionID) -> Bool {
        IOPMAssertionRelease(assertion) == kIOReturnSuccess
    }
}
