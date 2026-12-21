import Foundation
import Testing

@testable import AgentWorkspace

@MainActor
struct KeepAwakeTests {
    @MainActor
    private final class Assertions {
        enum Call: Equatable {
            case acquire(Int), release(UInt32)
        }

        var calls: [Call] = []
        var failAcquire = false
        var failRelease = false
        private var nextID: UInt32 = 1

        func acquire(seconds: Int) -> UInt32? {
            calls.append(.acquire(seconds))
            guard !failAcquire else { return nil }
            defer { nextID += 1 }
            return nextID
        }

        func release(_ id: UInt32) -> Bool {
            calls.append(.release(id))
            return !failRelease
        }

        func controller() -> KeepAwakeController {
            KeepAwakeController(acquire: acquire, release: release)
        }
    }

    @MainActor
    private final class Clock {
        typealias Instant = ContinuousClock.Instant

        var now = ContinuousClock.now
        private(set) var sleepers: [Instant: CheckedContinuation<Void, Never>] = [:]
        private(set) var returned: [Instant] = []

        func sleep(until deadline: Instant) async {
            await withCheckedContinuation { sleepers[deadline] = $0 }
            returned.append(deadline)
        }

        func wake(_ deadline: Instant) {
            sleepers.removeValue(forKey: deadline)?.resume()
        }

        func wakeAll() {
            for deadline in Array(sleepers.keys) { wake(deadline) }
        }

        func controller(_ assertions: Assertions) -> KeepAwakeController {
            KeepAwakeController(
                acquire: assertions.acquire, release: assertions.release, now: { self.now }, sleep: sleep)
        }
    }

    @Test func durationChoicesReplaceTheAssertionAndUntilQuitHasNoDeadline() {
        let power = Assertions()
        let awake = power.controller()
        #expect(awake.choice == .off)
        #expect(power.calls.isEmpty)
        let durations: [(KeepAwakeController.Choice, Int)] = [
            (.fifteenMinutes, 900), (.thirtyMinutes, 1800), (.oneHour, 3600),
            (.twoHours, 7200), (.fourHours, 14400),
        ]
        var expected: [Assertions.Call] = []
        for (index, duration) in durations.enumerated() {
            if index > 0 { expected.append(.release(UInt32(index))) }
            expected.append(.acquire(duration.1))
            awake.select(duration.0)
            #expect(awake.choice == duration.0)
            #expect(awake.deadline != nil)
            #expect(power.calls == expected)
        }

        awake.select(.untilQuit)
        #expect(awake.choice == .untilQuit)
        #expect(awake.deadline == nil)
        #expect(awake.remainingSeconds == nil)
        awake.select(.off)
        awake.select(.off)
        #expect(awake.choice == .off)
        #expect(power.calls == expected + [.release(5), .acquire(0), .release(6)])
    }

    @Test func repeatingADurationStartsFreshAndItsOldTimerCannotStopIt() async throws {
        let power = Assertions()
        let clock = Clock()
        let awake = clock.controller(power)
        defer {
            awake.select(.off)
            clock.wakeAll()
        }
        awake.select(.fifteenMinutes)
        let first = try #require(awake.deadline)
        try await waitUntil { clock.sleepers[first] != nil }

        clock.now = first.advanced(by: .seconds(-1))
        #expect(awake.remainingSeconds == 1)
        awake.select(.fifteenMinutes)
        let second = try #require(awake.deadline)
        #expect(second == clock.now.advanced(by: .seconds(900)))
        #expect(awake.remainingSeconds == 900)
        try await waitUntil { clock.sleepers[second] != nil }

        clock.wake(first)
        try await waitUntil { clock.returned.contains(first) }
        #expect(awake.deadline == second)
        #expect(power.calls == [.acquire(900), .release(1), .acquire(900)])

        clock.now = second.advanced(by: .seconds(42))
        #expect(awake.remainingSeconds == 0)
        clock.wake(second)
        try await waitUntil { awake.choice == .off }
        #expect(awake.deadline == nil)
        #expect(power.calls.last == .release(2))
    }

    @Test func untilQuitSurvivesAnOlderTimerAndOffReleasesOnlyOnce() async throws {
        let power = Assertions()
        let clock = Clock()
        let awake = clock.controller(power)
        defer {
            awake.select(.off)
            clock.wakeAll()
        }
        awake.select(.oneHour)
        let end = try #require(awake.deadline)
        try await waitUntil { clock.sleepers[end] != nil }

        awake.select(.untilQuit)
        clock.now = end.advanced(by: .seconds(120))
        clock.wake(end)
        try await waitUntil { clock.returned.contains(end) }
        #expect(awake.choice == .untilQuit)
        #expect(power.calls == [.acquire(3600), .release(1), .acquire(0)])

        awake.select(.off)
        awake.select(.off)
        #expect(power.calls == [.acquire(3600), .release(1), .acquire(0), .release(2)])
    }

    @Test func anAcquireFailureClearsActivityAndAllowsAnotherSelection() {
        let power = Assertions()
        let awake = power.controller()
        defer { awake.select(.off) }
        awake.select(.oneHour)
        power.failAcquire = true
        awake.select(.twoHours)
        #expect(awake.choice == .off)
        #expect(awake.problem == .acquire)
        #expect(awake.deadline == nil)
        #expect(power.calls == [.acquire(3600), .release(1), .acquire(7200)])

        power.failAcquire = false
        awake.select(.untilQuit)
        #expect(awake.choice == .untilQuit)
        #expect(awake.problem == nil)
        #expect(power.calls.last == .acquire(0))
    }

    @Test func aReleaseFailureBlocksReplacementAndRetriesTheSameID() {
        let power = Assertions()
        let awake = power.controller()
        defer { awake.select(.off) }
        awake.select(.oneHour)
        power.failRelease = true
        awake.select(.twoHours)
        awake.select(.fourHours)
        #expect(awake.problem == .release)
        #expect(awake.remainingSeconds == nil)
        #expect(power.calls == [.acquire(3600), .release(1), .release(1)])

        power.failRelease = false
        awake.select(.off)
        #expect(awake.problem == nil)
        #expect(awake.choice == .off)
        awake.select(.untilQuit)
        #expect(power.calls == [.acquire(3600), .release(1), .release(1), .release(1), .acquire(0)])
    }

    @Test func expiredCountdownStaysClearedIfReleaseFails() async throws {
        let power = Assertions()
        let clock = Clock()
        let awake = clock.controller(power)
        defer {
            power.failRelease = false
            awake.select(.off)
            clock.wakeAll()
        }
        awake.select(.oneHour)
        let end = try #require(awake.deadline)
        try await waitUntil { clock.sleepers[end] != nil }
        power.failRelease = true
        clock.now = end
        clock.wake(end)
        try await waitUntil { awake.problem == .release }
        #expect(awake.remainingSeconds == nil)
        #expect(power.calls == [.acquire(3600), .release(1)])
    }

    @Test func countdownFormattingAndRounding() {
        #expect(KeepAwakeController.countdown(0) == "0:00")
        #expect(KeepAwakeController.countdown(59) == "0:59")
        #expect(KeepAwakeController.countdown(60) == "1:00")
        #expect(KeepAwakeController.countdown(3599) == "59:59")
        #expect(KeepAwakeController.countdown(3600) == "1:00:00")
        #expect(KeepAwakeController.countdown(7201) == "2:00:01")
        #expect(KeepAwakeController.countdown(59, compact: true) == "59s")
        #expect(KeepAwakeController.countdown(61, compact: true) == "2m")
        #expect(KeepAwakeController.countdown(3600, compact: true) == "1h")
        #expect(KeepAwakeController.countdown(7201, compact: true) == "2h01")

        let clock = Clock()
        let awake = clock.controller(Assertions())
        defer { awake.select(.off) }
        awake.select(.fifteenMinutes)
        clock.now = clock.now.advanced(by: .milliseconds(1))
        #expect(awake.remainingSeconds == 900)
        clock.now = clock.now.advanced(by: .milliseconds(999))
        #expect(awake.remainingSeconds == 899)
    }
}
