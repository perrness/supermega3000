import CoreServices
import Foundation

// FSEvents is a wake-up signal only. Always re-read Git and the working files through
// ReviewGit, including after dropped events, a root move or a change to worktree metadata.
@MainActor
final class ReviewMonitor {
    struct Target: Equatable {
        let visit: UUID
        let paths: Set<String>

        @MainActor
        init(_ controller: ReviewController) {
            visit = controller.visit
            var paths = Set<String>()
            for comparison in controller.comparisons {
                paths.insert(comparison.id)
                if comparison.checkout.managed != nil || comparison.checkout.linked != nil {
                    paths.insert(comparison.checkout.repository.path + "/.git")
                }
            }
            self.paths = paths
        }
    }

    private var changed = false

    func watch(_ target: Target, controller: ReviewController) async {
        let stream = start(target.paths)
        defer {
            if let stream {
                FSEventStreamStop(stream)
                FSEventStreamInvalidate(stream)
                FSEventStreamRelease(stream)
            }
        }
        // Opening Review already starts a read. Reactivation needs an immediate check.
        changed = !controller.busy
        var lastCheck = ContinuousClock.now
        while !Task.isCancelled, controller.visit == target.visit {
            let retry = stream == nil || controller.comparisons.contains { $0.problem != nil }
            let due = lastCheck + .seconds(retry ? 2 : 20)
            if !controller.busy, changed || .now >= due {
                changed = false
                await controller.checkForChanges(visit: target.visit)
                lastCheck = .now
            }
            // Coalesce bursts of saves, index updates and ref writes during a commit.
            do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
        }
    }

    private func start(_ paths: Set<String>) -> FSEventStreamRef? {
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
            retain: { info in
                if let info { _ = Unmanaged<ReviewMonitor>.fromOpaque(info).retain() }
                return info
            },
            release: { info in
                if let info { Unmanaged<ReviewMonitor>.fromOpaque(info).release() }
            },
            copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, _, _, _, _ in
            guard let info else { return }
            let monitor = Unmanaged<ReviewMonitor>.fromOpaque(info).takeUnretainedValue()
            MainActor.assumeIsolated { monitor.changed = true }
        }
        guard
            let stream = FSEventStreamCreate(
                nil, callback, &context, Array(paths) as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
                0.25, FSEventStreamCreateFlags(kFSEventStreamCreateFlagWatchRoot))
        else { return nil }
        FSEventStreamSetDispatchQueue(stream, .main)
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            return nil
        }
        return stream
    }
}
