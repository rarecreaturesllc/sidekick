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
