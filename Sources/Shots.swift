#if SIDEKICK_SHOTS
import AppKit
import SwiftUI

/// Draw every page to PNG from offscreen windows, for design review and the
/// README. Compiled only with -DSIDEKICK_SHOTS, so it never ships.
extension App {
  func shots(_ dir: URL) async {
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let id = UUID().uuidString
    let store = URL.temporaryDirectory.appending(path: id)
    let suite = UserDefaults(suiteName: id)!
    defer {
      suite.removePersistentDomain(forName: id)
      try? FileManager.default.removeItem(at: store)
    }
    let history = History(directory: store, defaults: suite)
    let empty = History(directory: store.appending(path: "empty"), defaults: suite)
    for (minutes, text) in [
      (190.0, "Move the review to Thursday and ask everyone to bring one example."),
      (64, "Remember to water the plants before the weekend."),
      (12, "The trail was quiet this morning. We took the long way back, stopped by the lake and watched the fog lift off the water before anyone else was awake."),
      (3, "Save my trip notes."),
    ] {
      history.add(text, at: Date().addingTimeInterval(-minutes * 60))
    }

    func capture<V: View>(_ view: V, _ name: String, size: CGSize, settle: Int = 350) async {
      for dark in [false, true] {
        let look = NSAppearance(named: dark ? .darkAqua : .aqua)!
        let host = NSHostingView(rootView: view.environment(\.colorScheme, dark ? .dark : .light))
        let window = NSWindow(contentRect: CGRect(origin: CGPoint(x: -20_000, y: -20_000), size: size),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = look
        window.backgroundColor = .clear
        window.isOpaque = false
        window.contentView = host
        host.frame = CGRect(origin: .zero, size: size)
        window.orderFrontRegardless()
        // Views read real permissions when they appear. Show the set-up state.
        session.prepared = true
        session.inputReady = true
        try? await Task.sleep(for: .milliseconds(settle))
        session.inputReady = true
        try? await Task.sleep(for: .milliseconds(60))
        host.layoutSubtreeIfNeeded()
        let bitmap = NSBitmapImageRep(
          bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2),
          bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
          colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        bitmap.size = size
        host.cacheDisplay(in: host.bounds, to: bitmap)
        try! bitmap.representation(using: .png, properties: [:])!
          .write(to: dir.appending(path: name + (dark ? "-dark" : "") + ".png"))
        window.close()
      }
    }

    let page = Metrics.dashboard
    func dashboard(_ log: History) -> some View {
      Dashboard(session: session, history: log, navigation: navigation, updates: nil, live: live)
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
    }
    for item in Page.allCases {
      navigation.page = item
      await capture(dashboard(history), item.rawValue.lowercased(), size: page)
    }
    navigation.page = .history
    await capture(dashboard(empty), "history-empty", size: page)
    session.shortcut = false
    navigation.page = .home
    await capture(dashboard(history), "dictation-conflict", size: page)
    session.shortcut = true

    let saved = UserDefaults.standard.string(forKey: "sidekickSetupPageV3")
    for step in [SetupStep.model, .dictation, .done] {
      UserDefaults.standard.set(step.rawValue, forKey: "sidekickSetupPageV3")
      await capture(SetupView(session: session, models: live.models, voice: voice) {},
                    "setup-\(step.rawValue)", size: Metrics.setup)
    }
    UserDefaults.standard.set(saved, forKey: "sidekickSetupPageV3")

    session.startedAt = Date().addingTimeInterval(-8)
    session.meter.levels = (0..<28).map { abs(sin(Double($0) * 0.75) * cos(Double($0) * 0.24)) }
    func overlay(_ name: String) async {
      await capture(Overlay(session: session, interactive: false), name, size: CGSize(width: 414, height: 174), settle: 120)
    }
    session.phase = .listening
    await overlay("recorder-empty")
    session.preview = "Save my trip notes."
    await overlay("recorder")
    session.phase = .finishing
    await overlay("recorder-finishing")
    session.phase = .retry
    session.notice = Insertion.Outcome.noConnection(app: "Safari", predatesInstall: false).message
    await overlay("recorder-retry")
    session.phase = .error
    session.notice = "The microphone isn’t available. Check that another app isn’t using it."
    await overlay("recorder-error")

    session.liveMode = true
    session.phase = .listening
    session.screenShared = true
    let pill = BubbleLayout(edge: 56, small: true)
    await capture(RecorderSurface(session: session, live: live, layout: pill), "live-pill", size: pill.size, settle: 120)
    live.actionHint = "Opening Safari"
    await capture(RecorderSurface(session: session, live: live, layout: pill), "live-pill-action", size: pill.size, settle: 120)
    for (name, view, size) in companion.shotViews() {
      await capture(view, name, size: size, settle: 120)
    }
    print("Saved shots to \(dir.path)")
  }
}

#endif
