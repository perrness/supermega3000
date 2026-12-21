import Darwin

package enum ParentExit {
    nonisolated(nonsending)
        package static func wait(
            for expectedParent: pid_t,
            currentParent: () -> pid_t = { getppid() },
            now: () -> ContinuousClock.Instant = { ContinuousClock().now },
            sleep: (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
        ) async -> Bool
    {
        guard expectedParent > 1 else { return false }
        let deadline = now() + .seconds(60)
        while !Task.isCancelled {
            let remaining = now().duration(to: deadline)
            guard remaining > .zero else { return false }
            // Observe our own reparenting since the original PID can be reused.
            let parent = currentParent()
            if parent == 1 { return true }
            guard parent == expectedParent else { return false }
            do {
                try await sleep(min(.milliseconds(25), remaining))
            } catch {
                return false
            }
        }
        return false
    }
}
