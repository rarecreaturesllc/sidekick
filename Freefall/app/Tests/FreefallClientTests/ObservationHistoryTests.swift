import Foundation
import Testing
@testable import FreefallClient
import FreefallCore

@Suite struct ObservationHistoryTests {
    private func frame(_ time: Double, changed: Bool = true) -> CapturedFrame {
        CapturedFrame(jpeg: Data([1]), seq: 1, ts: time, width: 160, height: 120,
                      display: SecureFieldMaskTests.area, changedRect: changed ? [0, 0, 20, 20] : [], captured: time)
    }

    @Test func heartbeatsLeaveLastDistinctImageIntactAndHistoryExpires() {
        let history = ObservationHistory()
        history.record(frame(1))
        history.record(frame(2))
        history.record(frame(2.2, changed: false))
        #expect(history.read(at: 2.3)?.captured == 2.2)
        #expect(history.read(at: 2.3, previous: true)?.captured == 1)
        #expect(history.read(at: 2.4) == nil)
        #expect(history.read(at: 2.4, previous: true) == nil)
        history.record(frame(6.1, changed: false))
        #expect(history.read(at: 6.1, previous: true) == nil)
    }

    /// "What just changed?" compares with the picture before the last real
    /// change: a caret blink or a pointer move after it does not replace it.
    @Test func caretBlinksAndPointerMovesKeepTheEarlierPicture() {
        func small(_ time: Double, masked: Bool) -> CapturedFrame {
            var f = frame(time)
            f.changedRect = masked ? [0, 0, 160, 120] : [10, 10, 2, 12]  // caret and pointer in opposite corners
            guard masked else { return f }
            var mask = ChangeMask(cols: FrameGate.cols, rows: FrameGate.rows, width: 160, height: 120)
            for r in 0..<4 { mask.set(col: 0, row: r); mask.set(col: 250, row: 150 + r) }
            f.changeMask = mask
            return f
        }
        let history = ObservationHistory()
        history.record(frame(1))
        history.record(frame(2))  // the change
        for i in 1...8 { history.record(small(2 + Double(i) / 4, masked: i % 2 == 0)) }
        #expect(history.read(at: 4)?.captured == 4)
        #expect(history.read(at: 4, previous: true)?.captured == 1)
        history.record(frame(4.5))  // the next real change
        #expect(history.read(at: 4.5, previous: true)?.captured == 4)
        // With no earlier picture left, a small change is the last change.
        history.record(small(9.2, masked: true))
        #expect(history.read(at: 9.2, previous: true)?.captured == 4.5)
    }

    @Test func lateCallbacksNeverResurrectPixelsAcrossGaps() {
        let history = ObservationHistory()
        history.record(frame(0.91))
        history.record(frame(0.95))
        let epoch = history.epoch
        history.invalidate(at: 1)
        #expect(history.epoch != epoch)
        history.record(frame(0.99))
        history.record(frame(1))
        #expect(history.read(at: 1.05) == nil)
        history.record(frame(1.02))
        #expect(history.read(at: 1.05, previous: true) == nil)
        #expect(history.read(at: 1.05)?.captured == 1.02)
        var next = frame(1.03)
        next.display.x += 1
        history.record(next)
        #expect(history.read(at: 1.05, previous: true) == nil)
    }

    @Test func malformedAndReorderedFramesCannotOverwriteTheLatest() {
        let history = ObservationHistory()
        history.record(frame(2))
        history.record(frame(1.99))
        var bad = frame(2.01)
        bad.captured = nil
        history.record(bad)
        bad.captured = 2.02
        history.record(bad)
        #expect(history.read(at: 2.05)?.captured == 2)
        #expect(history.read(at: 2.05, previous: true) == nil)
    }

    @Test func onDemandSnapshotStillRespectsTheMask() throws {
        let fixture = QuietStreamTests()
        let (source, box) = try fixture.capturer(quiet: 0)
        var gap = false
        source.onGap = { gap = true }
        source.secureFields = { _ in .hold(.noAccess) }
        source.interact(refresh: true)
        fixture.drain(source)
        fixture.drain(source)
        #expect(box.asked == 1)
        #expect(box.frames.isEmpty && gap)
    }

    @Test func interactionRaisesQualityAndShortensHeartbeat() {
        var config = CaptureOptions()
        config.adaptive = true
        config.heartbeat = 0.3
        config.jpegQuality = 0.84
        let source = ScreenCapturer(options: config, clock: SessionClock()) { _ in }
        #expect(source.quality == 0.7 && source.heartbeat == 1)
        source.interact()
        source.queue.sync {}
        #expect(source.quality == 0.84 && source.heartbeat == 0.3)
        source.fastUntil = -1
        #expect(source.idle)
    }
}
