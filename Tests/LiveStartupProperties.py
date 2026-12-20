"""R064 (de0d6ee). Stop between startup callbacks, never using a real stream."""
import subprocess
import tempfile
from pathlib import Path

path = Path(__file__).resolve().parents[1] / "Freefall/app/Sources/FreefallClient/Capture.swift"
source = path.read_text()


def block(start, end):
    i = source.index(start)
    return source[i:source.index(end, i + len(start))]


# The fixture always provides the requested target on the final lookup.
# Skip filter construction only. Keep preflight, retries, stream launch,
# lifecycle locks, late-start handling, watchdog registration and retirement.
start = block("    public func start() async throws", "        let plan = CaptureSource.choose")
if start.count("try await Task.sleep(nanoseconds:") != 1:
    raise ValueError("Review the virtual startup clock binding")
start = start.replace("try await Task.sleep(nanoseconds:", "await Schedule.delay(nanoseconds:")
production = (start + "        let filter = 1\n"
              + block("        let s = SCStream(filter:", "    var fullDisplay:")
              + block("    public func stop()", "    /// The target process instance"))
swift = r'''
import Foundation

struct NSWorkspace { static let shared = Self(); let notificationCenter = NotificationCenter() }
enum Mode { case app, screen }
struct NSRunningApplication { let processIdentifier = 42 }
struct SCRunningApplication {}
struct SCShareableContent {
    static func excludingDesktopWindows(_ desktop: Bool, onScreenWindowsOnly: Bool) async throws -> Self {
        Schedule.record("enumerate")
        return Self()
    }
}
final class SCStream {
    init(filter: Int, configuration: Int, delegate: Capturer) {}
    func addStreamOutput(_ owner: Capturer, type: Mode, sampleHandlerQueue: Queue) throws {
        Schedule.record("configured")
    }
    func startCapture() async throws { Schedule.record("started") }
    func stopCapture() async throws { Schedule.events.append("released") }
}
struct Queue { func async(_ work: () -> Void) { work() } }
struct Clock { func now() -> Double { 1 } }
enum Schedule {
    static var events = [String]()
    static var stopAt = 0, misses = 0
    static var interrupt = {}
    static func record(_ name: String) {
        events.append(name)
        if events.count == stopAt { interrupt() }
    }
    static func delay(nanoseconds: UInt64) async { record("retry") }
}
final class Capturer {
    var options = (mode: Mode.app, targetApp: Optional("Example"), targetWait: 60.0)
    let queue = Queue(), clock = Clock(), display = 1
    var lastRegionCheck = 0.0, lastCallback = 0.0
    var drawObserver: NSObjectProtocol?, launchObserver: NSObjectProtocol?, watchdog: DispatchSourceTimer?
    var snapshotFilter: Int?, nextDrawFilter: Int?, onGap: (() -> Void)?, gapReason = "", onError: ((String) -> Void)?
    func configuration(for display: Int) -> Int { display }
    func wireMaskLog() { Schedule.record("mask") }
    func startWatchdog() { Schedule.record("watchdog") }
    static func targetProcess(_ target: String) -> NSRunningApplication? {
        Schedule.record("lookup")
        defer { Schedule.misses -= 1 }
        return Schedule.misses > 0 ? nil : NSRunningApplication()
    }
    static func capturableApp(pid: Int, in content: SCShareableContent) -> SCRunningApplication? {
        SCRunningApplication()
    }
    // PRODUCTION
}

@main enum Startup {
    static func main() async throws {
        var checks = 0
        for retries in -1...6 {
            let screen = retries < 0
            let repeated = Array(repeating: ["lookup","retry","enumerate"], count: max(0,retries)).flatMap { $0 }
            let expected = ["mask","enumerate"] + repeated + (screen ? [] : ["lookup"]) + ["configured","started"]
            // The watchdog itself is an observable callback. Include an
            // interruption inside registration and a fully uninterrupted run.
            for cut in 0...(expected.count + 2) {
                // Cut at asynchronous returns, final lookup, stream registration or before entry.
                if cut == 1 || (cut > 1 && cut <= expected.count && expected[cut-1] == "lookup" && cut != expected.count-2) { continue }
                let owner = Capturer()
                if screen { owner.options.mode = .screen; owner.options.targetApp = nil }
                var gaps = 0
                owner.onGap = { gaps += 1 }
                Schedule.events = []
                Schedule.misses = retries
                Schedule.stopAt = cut
                Schedule.interrupt = { owner.stop(); owner.stop() }
                if cut == 0 { Schedule.interrupt() }
                do { try await owner.start() }
                catch { precondition((error as NSError) == Capturer.stoppedError) }
                let cancelled = cut <= expected.count + 1
                var oracle = Array(expected.prefix(cut))
                if cut > expected.count { oracle.append("watchdog") }
                if cancelled && cut >= expected.count { oracle.append("released") }
                precondition(Schedule.events == oracle, "retries \(retries), cut \(cut): \(Schedule.events) vs \(oracle)")
                precondition(owner.stopped == cancelled && (owner.stream == nil) == cancelled)
                precondition(gaps == (cancelled ? 1 : 0) && (owner.snapshotFilter == nil) == cancelled)
                checks += 1
            }
        }
        print("PASS Live display startup and retirement schedules", checks)
    }
}
'''
with tempfile.TemporaryDirectory() as directory:
    main = Path(directory) / "Startup.swift"
    main.write_text(swift.replace("// PRODUCTION", production))
    binary = main.with_suffix("")
    subprocess.run(["xcrun", "swiftc", "-swift-version", "5", "-parse-as-library",
                    str(main), "-o", str(binary)], check=True)
    subprocess.run([str(binary)], check=True)
