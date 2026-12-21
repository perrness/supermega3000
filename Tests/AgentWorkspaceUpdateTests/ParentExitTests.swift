import AgentWorkspaceUpdate
import Testing

struct ParentExitTests {
    @Test(arguments: [[1], [42, 42, 1]] as [[Int32]])
    func waitsForReparenting(parents: [Int32]) async {
        var samples = parents.makeIterator()
        var sleeps: [Duration] = []
        let instant = ContinuousClock().now

        let exited = await ParentExit.wait(
            for: 42, currentParent: { samples.next() ?? 99 },
            now: { instant }, sleep: { sleeps.append($0) })

        #expect(exited)
        #expect(sleeps == Array(repeating: .milliseconds(25), count: parents.count - 1))
        #expect(samples.next() == nil)
    }

    @Test(arguments: [[99, 1], [42, 99, 1]] as [[Int32]])
    func rejectsAnUnexpectedParent(parents: [Int32]) async {
        var samples = parents.makeIterator()
        var sleeps: [Duration] = []
        let instant = ContinuousClock().now

        let exited = await ParentExit.wait(
            for: 42, currentParent: { samples.next() ?? 99 },
            now: { instant }, sleep: { sleeps.append($0) })

        #expect(!exited)
        #expect(sleeps == Array(repeating: .milliseconds(25), count: parents.count - 2))
        #expect(samples.next() == 1)
    }

    @Test(arguments: [-1, 0, 1] as [Int32])
    func rejectsInvalidExpectedParents(expected: Int32) async {
        let exited = await ParentExit.wait(
            for: expected,
            currentParent: {
                Issue.record("An invalid expected PID should be rejected before sampling")
                return 1
            })
        #expect(!exited)
    }

    @Test func capsTheLastSleepAtTheAbsoluteDeadline() async {
        let start = ContinuousClock().now
        let deadline = start + .seconds(60)
        var instants = [start, start, deadline - .milliseconds(10), deadline].makeIterator()
        var samples = [42, 42, 1].makeIterator()
        var sleeps: [Duration] = []

        let exited = await ParentExit.wait(
            for: 42, currentParent: { Int32(samples.next() ?? 99) },
            now: { instants.next() ?? deadline }, sleep: { sleeps.append($0) })

        #expect(!exited)
        #expect(sleeps == [.milliseconds(25), .milliseconds(10)])
        #expect(samples.next() == 1)
    }

    @Test func cancellationBeforeSamplingStopsTheWait() async {
        let exited = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await ParentExit.wait(
                for: 42,
                currentParent: {
                    Issue.record("A canceled wait should not sample the parent")
                    return 1
                })
        }.value
        #expect(!exited)
    }

    @Test func cancellationDuringSleepStopsTheWait() async {
        let exited = await Task {
            var samples = [42, 1].makeIterator()
            let result = await ParentExit.wait(
                for: 42, currentParent: { Int32(samples.next() ?? 99) },
                sleep: { _ in withUnsafeCurrentTask { $0?.cancel() } })
            #expect(samples.next() == 1)
            return result
        }.value
        #expect(!exited)
    }

    @Test func sleepFailureStopsTheWait() async {
        var samples = [42, 1].makeIterator()
        let exited = await ParentExit.wait(
            for: 42, currentParent: { Int32(samples.next() ?? 99) },
            sleep: { _ in throw CancellationError() })
        #expect(!exited)
        #expect(samples.next() == 1)
    }
}
