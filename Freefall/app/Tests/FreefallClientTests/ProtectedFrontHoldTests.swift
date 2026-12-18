import CoreVideo
import Foundation
import Testing
@testable import FreefallClient
@testable import FreefallCore

/// Sidekick 0.2.40: with System Settings in front every planner command
/// failed stale_target · lost_screen although samples were fresh. Its
/// Accessibility answers are slow, so the password check now and then could
/// not tell ("focused element unknown") and held a frame. Each hold called
/// onGap, which invalidated every frame sent so far, and reset the change
/// baseline, so the next frame counted as a full repaint. A brief hold now
/// pauses (earlier frames need a newer, unchanged sample) and changes are
/// measured against the last published picture.
extension QuietStreamTests {
    @Test func aBriefPasswordCheckHoldPausesInsteadOfLosingTheScreen() throws {
        let (c, box) = try capturer(quiet: 2)
        var gaps = 0
        var pauses: [SecureFieldMask.Hold] = []
        c.onGap = { gaps += 1 }
        c.onPause = { pauses.append($0) }
        let image = try SecureFieldMaskTests.white()
        let t = c.clock.now()
        c.process(image, status: nil, displayTime: nil, captured: t - 1.5)
        #expect(box.frames.count == 1)
        // Alternating verdicts, as with System Settings in front.
        for (i, at) in [t - 1.2, t - 0.9, t - 0.6, t - 0.3].enumerated() {
            c.secureFields = { _ in i % 2 == 0 ? .hold(.focusedUnknown) : .mask([]) }
            c.lastSent = at - 2  // each one is due as a heartbeat
            c.process(image, status: nil, displayTime: nil, captured: at)
        }
        #expect(gaps == 0, "a hold must not lose the screen")
        #expect(pauses == [.focusedUnknown, .focusedUnknown])
        // Frames after a hold: unchanged against the last published picture, not a full repaint.
        #expect(box.frames.count == 3)
        #expect(box.frames.dropFirst().allSatisfy { $0.changedRect == [] }, "\(box.frames.map(\.changedRect))")
        // Without a pause handler a hold still loses the screen, and says why.
        c.onPause = nil
        c.secureFields = { _ in .hold(.noBounds) }
        c.lastSent = t - 2
        c.process(image, status: nil, displayTime: nil, captured: t)
        #expect(gaps == 1 && c.gapReason == "lost_screen:hold:noBounds")
    }
}
