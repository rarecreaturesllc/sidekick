import CoreVideo
import Foundation
import Testing
@testable import FreefallClient
@testable import FreefallCore

extension QuietStreamTests {
    @Test func aStoppedSourceCannotRestartWithAWatchdogPicture() throws {
        for failure in [true, false] {
            for pending in [true, false] {
                let (c, box) = try capturer(quiet: 2, answer: false)
                var gaps = 0, failures = [String]()
                c.onGap = { gaps += 1 }
                c.onError = { failures.append($0) }
                if pending { c.quietTick() }
                c.retire(failed: failure)
                c.retire(failed: !failure)
                c.stop()
                let image = try SecureFieldMaskTests.white()
                box.pending?(image)
                drain(c)
                c.quietTick()
                c.process(image, status: nil, displayTime: nil, captured: c.clock.now())
                c.send(Data([1]), width: 160, height: 120, changed: [], area: c.display, windows: nil)
                #expect(c.stopped && gaps == 1 && c.stream == nil)
                #expect(failures == (failure ? [ScreenCapturer.streamFailure] : []))
                #expect(box.asked == (pending ? 1 : 0))
                #expect(box.frames.isEmpty && !c.snapshotPending && c.framesSeen == 0)
            }
        }
    }

    @Test func anUnpublishedPictureCannotBecomeTheHeartbeatBaseline() throws {
        let (c, box) = try capturer(quiet: 2)
        let light = try SecureFieldMaskTests.white()
        let dark = try SecureFieldMaskTests.white()
        CVPixelBufferLockBaseAddress(dark, [])
        let stride = CVPixelBufferGetBytesPerRow(dark)/4
        let p = CVPixelBufferGetBaseAddress(dark)!.assumingMemoryBound(to: UInt32.self)
        for y in 0..<120 { (p+y*stride).update(repeating: 0xff000000, count: 160) }
        CVPixelBufferUnlockBaseAddress(dark, [])
        func feed(_ image: CVPixelBuffer, _ at: Double) {
            c.process(image, status: nil, displayTime: nil, captured: at)
        }
        let t = c.clock.now()
        feed(light, t*0.25)
        c.secureFields = { _ in .hold(.focusedUnknown) }
        feed(dark, t*0.5)
        #expect(box.frames.count == 1)
        c.secureFields = { _ in .mask([]) }
        c.lastSent = t-2
        feed(dark, t*0.75)
        #expect(box.frames.count == 2)
        #expect(box.frames.last?.changedRect == [0,0,160,120])
        feed(light, t*0.5)
        #expect(box.frames.count == 2)
        feed(light, t)
        #expect(box.frames.count == 3)
    }

    @Test func aFilterChangeInvalidatesAnOutstandingSnapshot() throws {
        let (c, box) = try capturer(quiet: 2, answer: false)
        c.quietTick()
        let answer = try #require(box.pending)
        c.queue.sync { c.filterGeneration += 1 }
        answer(try SecureFieldMaskTests.white())
        drain(c)
        #expect(box.frames.isEmpty && !c.snapshotPending)
    }

    @Test func frameSequenceCannotWrap() throws {
        let (c, box) = try capturer(quiet: 2)
        c.seq = UInt32.max - 1
        for _ in 0..<2 {
            c.send(Data([1]), width: 160, height: 120, changed: [], area: c.display, windows: nil)
        }
        #expect(box.frames.map(\.seq) == [UInt32.max])
    }
}
