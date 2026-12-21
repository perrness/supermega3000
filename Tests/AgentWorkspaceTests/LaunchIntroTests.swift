import Observation
import Testing

@testable import AgentWorkspace

@MainActor
struct LaunchIntroTests {
    @Test(arguments: [false, true])
    func introUsesTheExpectedPhasesAndCannotReplay(reduceMotion: Bool) async {
        let intro = LaunchIntro()
        var phases: [LaunchIntro.Phase] = []
        var delays: [Duration] = []
        #expect(intro.isVisible)
        await intro.play(reduceMotion: reduceMotion) { duration in
            phases.append(intro.phase)
            delays.append(duration)
        }
        #expect(phases == (reduceMotion ? [.entering] : [.entering, .holding, .fading]))
        #expect(
            delays
                == (reduceMotion ? [.milliseconds(500)] : [.milliseconds(75), .milliseconds(1125), .milliseconds(280)]))
        #expect(intro.phase == .finished)
        #expect(!intro.isVisible)
        await intro.play(reduceMotion: !reduceMotion) { _ in
            Issue.record("Finished intro started again")
        }
    }

    @Test func skippingAnIntroImmediatelyFinishesItAndIsIdempotent() async {
        let intro = LaunchIntro()
        let playback = Task { await intro.play(reduceMotion: false) }
        await Task.yield()
        intro.dismiss()
        #expect(!intro.isVisible)
        intro.dismiss()
        playback.cancel()
        await playback.value
        #expect(intro.phase == .finished)
    }

    @Test func aCancelledPresentationRevealsTheWorkspace() async {
        let intro = LaunchIntro()
        let playback = Task { await intro.play(reduceMotion: false) }
        withObservationTracking {
            _ = intro.phase
        } onChange: {
            // Cancel as playback enters the hold, regardless of when the main actor is free.
            playback.cancel()
        }
        await playback.value
        #expect(playback.isCancelled)
        #expect(!intro.isVisible)
        await intro.play(reduceMotion: false)
        #expect(intro.phase == .finished)
    }
}
