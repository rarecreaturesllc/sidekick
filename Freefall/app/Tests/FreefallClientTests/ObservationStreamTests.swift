import AppKit
import ScreenCaptureKit
import Testing
@testable import FreefallClient
import FreefallCore

/// Opt-in integration test. The only capture source is this process's own
/// synthetic window. No desktop filter, permission prompt or files.
@MainActor @Suite struct ObservationStreamTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["SIDEKICK_WINDOW_FIXTURE"] == "1"))
    func observesRealWindowChanges() async throws {
        try #require(CGPreflightScreenCaptureAccess())
        _ = NSApplication.shared
        let window = NSWindow(contentRect: CGRect(x: 50, y: 50, width: 320, height: 180), styleMask: .borderless,
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.backgroundColor = .white
        window.hasShadow = false
        window.orderFrontRegardless()
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(100))
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        let fixture = try #require(content.windows.first { $0.windowID == window.windowNumber && $0.owningApplication?.processID == getpid() })
        let clock = SessionClock()
        let history = ObservationHistory()
        var options = CaptureOptions()
        options.mode = .screen
        options.adaptive = true
        options.maxFPS = 10
        options.heartbeat = 0.3
        let receiver = ScreenCapturer(options: options, clock: clock) { history.record($0) }
        let area = DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 320, heightPt: 180, scale: 1)
        receiver.display = area
        receiver.fullDisplay = area
        receiver.activeGeometry = { _ in area }
        // Use a known fixture rectangle instead of scanning other applications.
        receiver.secureFields = { _ in .mask([CGRect(x: 0, y: 0, width: 80, height: 180)]) }
        receiver.onGap = { history.invalidate(at: clock.now()) }
        let config = receiver.configuration(for: area)
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        let stream = SCStream(filter: SCContentFilter(desktopIndependentWindow: fixture), configuration: config, delegate: receiver)
        try stream.addStreamOutput(receiver, type: .screen, sampleHandlerQueue: receiver.queue)
        receiver.interact()
        try await stream.startCapture()
        defer { receiver.stop(); Task { try? await stream.stopCapture() } }

        func waitForColor(white: Bool) async throws -> CapturedFrame? {
            let start = clock.now()
            while clock.now() - start < 2 {
                if let frame = history.sample(at: clock.now())?.current,
                   let image = NSBitmapImageRep(data: frame.jpeg),
                   let center = image.colorAt(x: 160, y: 90)?.usingColorSpace(.deviceRGB),
                   let masked = image.colorAt(x: 40, y: 90)?.usingColorSpace(.deviceRGB),
                   white ? center.redComponent > 0.9 : center.redComponent < 0.1 {
                    #expect(masked.redComponent < 0.1)
                    return frame
                }
                try await Task.sleep(for: .milliseconds(8))
            }
            return nil
        }

        let initial = try await waitForColor(white: true)
        try #require(initial != nil)
        // ScreenCaptureKit can report a startup gap after the first image.
        // Complete one warm-up transition before measuring steady state.
        window.backgroundColor = .black
        window.display()
        let dark = try await waitForColor(white: false)
        let before = try #require(dark)
        let epoch = history.epoch
        let start = clock.now()
        window.backgroundColor = .white
        window.display()
        let next = try await waitForColor(white: true)
        let current = try #require(next)
        #expect(before.seq < current.seq)
        #expect(before.jpeg != current.jpeg)
        let pair = history.sample(at: clock.now())
        if epoch == history.epoch {
            let previous = try #require(pair?.previous)
            #expect(previous.seq < current.seq)
            #expect(previous.jpeg != current.jpeg)
        } else {
            // Never reintroduce an old image across a stream interruption.
            #expect(pair?.previous == nil)
        }
        print("Window color change to masked frame: \(Int(clock.ms(since: start))) ms")
    }
}
