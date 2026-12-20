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

extension QuietStreamTests {
    /// Paint a 10 x 10 black square at (x, y) in a white 160 x 120 picture.
    static func patched(_ squares: [(Int, Int)]) throws -> CVPixelBuffer {
        let pb = try SecureFieldMaskTests.white()
        CVPixelBufferLockBaseAddress(pb, [])
        let stride = CVPixelBufferGetBytesPerRow(pb) / 4
        let p = CVPixelBufferGetBaseAddress(pb)!.assumingMemoryBound(to: UInt32.self)
        for (x, y) in squares { for row in y..<(y + 10) { (p + row * stride + x).update(repeating: 0xff000000, count: 10) } }
        CVPixelBufferUnlockBaseAddress(pb, [])
        return pb
    }

    /// The cells travel with the frame and, like its rectangle, are measured
    /// against the last published picture, also across a held frame.
    @Test func changedCellsAreMeasuredAgainstTheLastPublishedFrame() throws {
        let (c, box) = try capturer(quiet: 2)
        let t = c.clock.now()
        c.process(try SecureFieldMaskTests.white(), status: nil, displayTime: nil, captured: t - 1)
        c.secureFields = { _ in .hold(.focusedUnknown) }
        c.process(try Self.patched([(5, 5)]), status: nil, displayTime: nil, captured: t - 0.8)
        c.secureFields = { _ in .mask([]) }
        c.process(try Self.patched([(5, 5), (140, 100)]), status: nil, displayTime: nil, captured: t - 0.6)
        #expect(box.frames.count == 2)
        let frame = try #require(box.frames.last)
        let mask = try #require(frame.changeMask)
        // Both squares changed since the published white frame, nothing between them.
        #expect(mask.any(x0: 5, y0: 5, x1: 14, y1: 14) && mask.any(x0: 140, y0: 100, x1: 149, y1: 109))
        #expect(!mask.any(x0: 60, y0: 40, x1: 100, y1: 80))
        #expect(frame.changedRect.map { $0[2] > 100 } == true)  // the box joins them
        #expect(box.frames.first?.changeMask == nil)  // a first frame is a full repaint
    }
}
