"""Offline Live display regressions. Run with python3 -IB Tests/LiveDisplayProperties.py."""
import subprocess
import tempfile
from pathlib import Path

client = Path(__file__).resolve().parents[1] / "Freefall/app/Sources/FreefallClient"
session = (client / "ClientSession.swift").read_text()
capture = (client / "Capture.swift").read_text()


def between(source, start, end):
    i = source.index(start)
    return source[i:source.index(end, i + len(start))]


# Keep the stream callbacks, admission, mapping publication and freshness policy.
# Deliver callbacks manually. Omit the transport, history writes and element reads.
remember = between(session, "    func remember(", "    // MARK: element tables")
publish = between(remember, "            frames[f.seq] =", "\n    }\n")
methods = {
    "OWNER": between(session, "    func newCapturer()", "    func startCapture()"),
    "ADMIT": between(session, "    func acceptFrame(", "    /// Publish the mapping"),
    "PUBLISH": publish,
    "FRESH": between(session, "    var lastFrameSeq:", "    /// When ScreenCaptureKit last delivered"),
    "METADATA": between(capture, "        let screen = options.mode == .screen", "        guard let pb = image else"),
    "GAP": between(capture, "    var lastCallback:", "    var snapshotPending"),
    "LAYOUT": between(capture, "        let w = CVPixelBufferGetWidth(pb)", "        var grid: [UInt8]?"),
}
swift = r'''
import Foundation
import CoreFoundation

enum Mode { case screen }
struct Clock {
    var time = 10.0
    func now() -> Double { time }
    func at(hostTicks: UInt64) -> Double { Double(hostTicks) / 100 }
}
struct DisplayGeometry: Equatable { let id = 1; var x = -800 }
enum Displays {
    static var active: DisplayGeometry?
    static func activeGeometry(for id: Int) -> DisplayGeometry? { active }
}
struct CapturedFrame {
    let seq: UInt32, captured: Double?, ts: Double
    let display = DisplayGeometry()
    var mapping: Self { self }
}
enum DispatchQueue {
    enum main {
        static var pending = [() -> Void]()
        static func async(_ body: @escaping () -> Void) { pending.append(body) }
        static func drain() { while !pending.isEmpty { pending.removeFirst()() } }
    }
}
final class ScreenCapturer {
    var seq: UInt32 = 0, stopped = false, onGap: (() -> Void)?, gapReason = "lost_screen", onPause: ((Int) -> Void)?
    let emit: (CapturedFrame) -> Void
    init(options: Mode, clock: Clock, emit: @escaping (CapturedFrame) -> Void) { self.emit = emit }
}
final class Session {
    let config = (captureEnabled: true, captureMode: Mode.screen), dispatchLock = NSLock()
    var clock = Clock(), framesHeld: (why: Int, since: Double)?, latest: CapturedFrame?, delivered = 0
    var frames = [UInt32: CapturedFrame]()
    func configCapture() -> Mode { .screen }
    func noteScreenFrame() { delivered += 1 }
    // OWNER
    // ADMIT
    func sendFrame(_ f: CapturedFrame, source: UUID?) {
        guard acceptFrame(f, source: source) else { return }
        dispatchLock.withLock {
            // PUBLISH
    }
    // FRESH
}

// R049/R051. A delayed callback may arrive on either side of a stream replacement.
for oldFirst in [false, true] {
    for age in [0.0, 0.125, 2.5, 2.5001, 60] {
        Displays.active = DisplayGeometry()
        let s = Session(), first = s.newCapturer()
        first.emit(CapturedFrame(seq: 1, captured: 10, ts: 10))
        DispatchQueue.main.drain()
        precondition(s.hasRecentScreen(after: nil))
        let next = s.newCapturer()
        precondition(next.seq == 1 && !s.hasRecentScreen(after: nil))
        s.clock.time = 11 + min(1, age)
        first.emit(CapturedFrame(seq: 999, captured: 11, ts: s.clock.time))
        if oldFirst { DispatchQueue.main.drain() }
        next.emit(CapturedFrame(seq: 2, captured: 11, ts: s.clock.time))
        if !oldFirst { DispatchQueue.main.pending.reverse() }
        DispatchQueue.main.drain()
        first.stopped = true
        first.onGap?()
        precondition(s.delivered == 2 && s.lastFrameSeq == 2)
        s.clock.time = 11 + age
        precondition(s.hasRecentScreen(after: 10) == (age <= 2.5))
        precondition(!s.hasRecentScreen(after: 11))
        let gap = 12 + age
        s.clock.time = gap
        Displays.active = oldFirst ? nil : DisplayGeometry(x: 800)
        precondition(!s.hasRecentScreen(after: nil))
        Displays.active = DisplayGeometry()
        precondition(!s.hasRecentScreen(after: nil))
        next.emit(CapturedFrame(seq: 3, captured: gap, ts: gap))
        DispatchQueue.main.drain()
        precondition(s.delivered == 2)
        s.clock.time = gap + 1
        next.emit(CapturedFrame(seq: 4, captured: gap + 1, ts: gap + 1))
        DispatchQueue.main.drain()
        precondition(s.hasRecentScreen(after: gap))
        next.stopped = true
        next.onGap?()
        s.clock.time = gap + 2
        next.emit(CapturedFrame(seq: 5, captured: gap + 2, ts: gap + 2))
        DispatchQueue.main.drain()
        precondition(!s.hasRecentScreen(after: nil) && s.delivered == 3)
    }
}

// R059/R065. The read boundary is observable without allocating or addressing pixels.
enum SCFrameStatus: Int { case complete, idle, blank, suspended, started, stopped }
enum Key { case displayTime, status }
struct Pixel { let w, h, stride, length, format: Int; let planar: Bool }
let kCVPixelFormatType_32BGRA = 1
let CVPixelBufferGetWidth = { (p: Pixel) in p.w }, CVPixelBufferGetHeight = { (p: Pixel) in p.h }
let CVPixelBufferGetBytesPerRow = { (p: Pixel) in p.stride }, CVPixelBufferGetDataSize = { (p: Pixel) in p.length }
let CVPixelBufferIsPlanar = { (p: Pixel) in p.planar }, CVPixelBufferGetPixelFormatType = { (p: Pixel) in p.format }
struct Sample { let imageBuffer: Pixel? }
struct Gate { func reset() {} }
final class Stream {
    var options = (mode: Mode.screen, heartbeat: 1.0, adaptive: false)
    let clock = Clock(), gate = Gate()
    var secure = false, idle = false, requestingFresh = false, lastSent = 9.9
    func IsSecureEventInputEnabled() -> Bool { secure }
    var newestScreenSample = 9.0, lastDeliveredCapture: Double? = 8, screenGap = -Double.infinity
    var onGap: (() -> Void)?, reads = 0, gapReason = ""
    var onLog: ((String) -> Void)?
    let leadLock = NSLock()
    var leadMax = 0.0, leadDrops = 0
    static let displayLead = 0.066
    static func clampLead(_ t: Double, now: Double) -> Double { t > now && t - now <= displayLead ? now : t }
    // GAP
    func receive(_ info: [Key:Any]?, _ sb: Sample) {
        let image = sb.imageBuffer
        // METADATA
    }
    func process(_ pb: Pixel, status: SCFrameStatus?, displayTime: UInt64?, captured: Double?, screenCallback: Double?) {
        // LAYOUT
        reads += 1
    }
}
let good = Sample(imageBuffer: Pixel(w: 1, h: 1, stride: 4, length: 4, format: 1, planar: false))
for secure in [true, false] {
    for refresh in [true, false] {
        let stream = Stream()
        stream.options.adaptive = true
        stream.idle = true
        stream.secure = secure
        stream.requestingFresh = refresh
        var gaps = 0
        stream.onGap = { gaps += 1 }
        stream.receive([.displayTime: NSNumber(value: 999)], good)
        precondition(stream.reads == (!secure && refresh ? 1 : 0))
        precondition(gaps == (secure ? 1 : 0))
    }
}
for tick in [800, 850, 899, 900, 901, 999, 1000, 1001, 1007] {
    let stream = Stream()
    stream.receive([.displayTime: NSNumber(value: tick)], good)
    // 1001 leads the callback by 10 ms (macOS 27): within `displayLead`, it is now.
    precondition(stream.reads == ([901, 999, 1000, 1001].contains(tick) ? 1 : 0))
}
// Further ahead than the clamp: dropped, logged once, never a lost screen.
do {
    let stream = Stream()
    var gaps = 0, logs = 0
    stream.onGap = { gaps += 1 }
    stream.onLog = { _ in logs += 1 }
    for _ in 0..<3 { stream.receive([.displayTime: NSNumber(value: 1030)], good) }
    precondition(stream.reads == 0 && gaps == 0 && logs == 1 && stream.leadDrops == 3 && stream.leadMax > 0.29)
}
// Fresh status changes can invalidate the previous image even without
// pixels. A delayed blank frame older than our current sample cannot.
for status in [SCFrameStatus.blank, .suspended, .started, .stopped] {
    for tick in [899, 900, 901, 999] {
        for image in [good, Sample(imageBuffer: nil)] {
            let stream = Stream()
            var gaps = 0
            stream.onGap = { gaps += 1 }
            let meta: [Key:Any] = [.displayTime: NSNumber(value: tick), .status: status.rawValue]
            stream.receive(meta, image)
            stream.receive(meta, image)
            precondition(stream.reads == 0 && gaps == (tick >= 900 ? 1 : 0))
            stream.receive([.displayTime: NSNumber(value: 1000)], good)
            precondition(stream.reads == (tick < 900 ? 1 : 0))
        }
    }
}
// A complete picture delivered over 2.5 s late is dropped, never a lost screen.
for (tick, read) in [(740, 0), (749, 0), (751, 1), (900, 1)] {
    for status: Int? in [nil, SCFrameStatus.complete.rawValue] {
        let stream = Stream()
        stream.newestScreenSample = 1
        stream.lastDeliveredCapture = 1
        var gaps = 0
        stream.onGap = { gaps += 1 }
        var meta: [Key:Any] = [.displayTime: NSNumber(value: tick)]
        if let status { meta[.status] = status }
        stream.receive(meta, good)
        precondition(stream.reads == read && gaps == 0 && stream.screenGap == -.infinity)
    }
}
for code in [NSNumber(value: true), NSNumber(value: false), NSNumber(value: 99)] {
    let stream = Stream()
    stream.receive([.displayTime: NSNumber(value: 995), .status: code], good)
    precondition(stream.reads == 0 && stream.screenGap == 10)
}
for (width,height,pitch) in [(0,1,4),(1,0,4),(3,2,11),(3,2,12),(3,3,17),(19,13,128),(1,2,0)] {
    let row = width * 4
    let minimum = (height - 1) * pitch + row
    for length in [0, minimum - 1, minimum, minimum + 1, pitch * height] where length >= 0 {
        for format in [0,1] {
            for planar in [false,true] {
                let stream = Stream()
                let p = Pixel(w: width,h: height,stride: pitch,length: length,format: format,planar: planar)
                stream.receive([.displayTime: NSNumber(value: 975)], Sample(imageBuffer: p))
                let fits = width > 0 && height > 0 && pitch >= row && minimum <= length
                precondition(stream.reads == (fits && format == 1 && !planar ? 1 : 0))
            }
        }
    }
}
for (w,h) in [(Int.max, 1), (1, Int.max)] {
    let stream = Stream()
    let huge = Pixel(w: w, h: h, stride: .max, length: .max, format: 1, planar: false)
    stream.receive([.displayTime: NSNumber(value: 1000)], Sample(imageBuffer: huge))
    precondition(stream.reads == 0)
}
print("PASS Live stream ownership, capture freshness, callback order and pixel layouts")
'''
for name, method in methods.items():
    if swift.count("// " + name) != 1:
        raise ValueError("Review extraction of " + name)
    swift = swift.replace("// " + name, method)
with tempfile.TemporaryDirectory() as directory:
    source = Path(directory) / "main.swift"
    source.write_text(swift)
    subprocess.run(["xcrun", "swift", "-swift-version", "5", str(source)], check=True)
