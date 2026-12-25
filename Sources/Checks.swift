import AVFoundation
import Carbon.HIToolbox
import FreefallClient
import InputBridge
import InputMethodKit
import Speech
import SwiftUI

// This fixture models a remote client whose state can change between checks.
// It has no access to other apps, the user's keyboard, or an actual editor.
private final class ChangingClient: NSObject {
  var carets = [NSRange(location: 0, length: 0)]
  var marks = [NSRange(location: NSNotFound, length: 0)]
  var commits = 0
  var target = "test.editor"
  var echo: String?
  var afterEcho: (() -> Void)?
  var selectedPrefix: String?
  // Empty right-neighbor replies require another ownership check before
  // the two-unit fallback. Keep the simulated edit after the last preflight.
  private var beforeCommit: Int?
  func emptyField(then after: NSRange) {
    beforeCommit = commits
    let empty = NSRange(location: 0, length: 0)
    carets = [empty, empty, empty, after]
  }
  @objc func attributedSubstringFromRange(_ range: NSRange) -> NSAttributedString? {
    if commits == beforeCommit { return nil }
    if let selectedPrefix, range == NSRange(location: 0, length: selectedPrefix.utf16.count) {
      return NSAttributedString(string: selectedPrefix)
    }
    guard let echo, range.location == 0, range.length == echo.utf16.count else { return nil }
    if commits > 0 { afterEcho?() }
    return NSAttributedString(string: echo)
  }
  @objc func bundleIdentifier() -> String { target }
  @objc func selectedRange() -> NSRange {
    carets.count > 1 ? carets.removeFirst() : carets[0]
  }
  @objc func markedRange() -> NSRange {
    marks.count > 1 ? marks.removeFirst() : marks[0]
  }
  @objc func insertText(_ text: String, replacementRange: NSRange) {
    precondition(replacementRange == NSRange(location: NSNotFound, length: 0))
    commits += 1
  }
}

extension App {
  func render() {
    func save<V: View>(_ view: V, _ file: String, _ scale: CGFloat = 2) {
      let renderer = ImageRenderer(content: view)
      renderer.scale = scale
      let png = NSBitmapImageRep(cgImage: renderer.cgImage!).representation(
        using: .png, properties: [:])!
      try! png.write(to: URL(fileURLWithPath: file))
    }
    save(Icon(), ".build/icon.png", 1)
    let id = UUID().uuidString
    let dir = URL.temporaryDirectory.appending(path: id)
    let defaults = UserDefaults(suiteName: id)!
    defer {
      defaults.removePersistentDomain(forName: id)
      try? FileManager.default.removeItem(at: dir)
    }
    let sample = History(directory: dir, defaults: defaults)
    session.prepared = true
    session.inputReady = true
    for page in Page.allCases {
      if page != .home && page != .companion { continue } // ImageRenderer cannot render AppKit scroll views.
      navigation.page = page
      let dashboard = Dashboard(
        session: session, history: sample, navigation: navigation, updates: nil, live: live
      )
      .clipShape(RoundedRectangle(cornerRadius: 24))
      let name = page == .home ? "Sidekick" : page.rawValue.lowercased()
      save(dashboard.environment(\.colorScheme, .light), "docs/\(name).png")
      save(dashboard.environment(\.colorScheme, .dark), ".build/\(name)-dark.png")
    }
    save(
      MenuIcon(frame: 0),
      ".build/menu.png", 4)
    session.phase = .listening
    session.preview = "Save my trip notes."
    session.startedAt = Date().addingTimeInterval(-8)
    session.meter.levels = (0..<28).map { index in
      let x = Double(index)
      return abs(sin(x * 0.75) * cos(x * 0.24))
    }
    save(
      Overlay(session: session, interactive: false).environment(\.colorScheme, .light),
      "docs/recorder.png")
    save(
      Overlay(session: session, interactive: false).environment(\.colorScheme, .dark),
      ".build/recorder-dark.png")
    session.phase = .finishing
    save(
      Overlay(session: session, interactive: false).environment(\.colorScheme, .dark),
      ".build/finishing-dark.png")
    session.inputReady = true
    session.phase = .retry
    session.notice = Insertion.Outcome.noConnection(app: "Safari", predatesInstall: false).message
    save(
      Overlay(session: session, interactive: false).environment(\.colorScheme, .dark),
      ".build/retry-dark.png")
    session.phase = .ready
    session.shortcut = false
    session.shortcutIssue = "Control–Option–Space is unavailable. Choose another shortcut."
    session.binding = .controlOptionSpace
    for page in [Page.home] {
      navigation.page = page
      let dashboard = Dashboard(
        session: session, history: sample, navigation: navigation, updates: nil, live: live)
      save(dashboard.environment(\.colorScheme, .dark), ".build/\(page.rawValue)-conflict.png")
    }
    let startup = Session()
    startup.phase = .preparing
    save(Overlay(session: startup).environment(\.colorScheme, .light), ".build/starting-light.png")
    save(Overlay(session: startup).environment(\.colorScheme, .dark), ".build/starting-dark.png")
    startup.returnPending = true
    save(Overlay(session: startup).environment(\.colorScheme, .dark), ".build/connect-dark.png")
    startup.returnPending = false
    startup.phase = .listening
    startup.returnArmed = true
    save(Overlay(session: startup).environment(\.colorScheme, .light), ".build/send-light.png")
    startup.returnArmed = false
    save(Overlay(session: startup).environment(\.colorScheme, .light), ".build/listening-light.png")
    save(Overlay(session: startup).environment(\.colorScheme, .dark), ".build/listening-dark.png")
  }

  func testModeRouting() {
    // Use an isolated coordinator, no windows, model warmup or device access.
    let coordinator = App()
    let voice = coordinator.session
    voice.prepared = false
    coordinator.connectCompanion()
    precondition(!coordinator.live.consent && !coordinator.live.demo)
    coordinator.companion.onToggleMode?()
    precondition(voice.liveMode && coordinator.window == nil && coordinator.navigation.page == .home)
    precondition(!coordinator.live.active && !coordinator.live.sharing && !coordinator.live.consent)
    for phase in [Phase.preparing, .listening] {
      coordinator.continuous = true
      voice.phase = phase
      if phase == .listening { voice.editingBegan() }
      voice.discardRecording()
      precondition(!coordinator.continuous && !coordinator.live.listening && voice.phase == .ready)
      precondition(!coordinator.live.active && voice.preview.isEmpty)
    }
    for phase in [Phase.preparing, .listening, .finishing, .retry] {
      voice.phase = phase
      voice.preview = "Uncommitted"
      precondition(!coordinator.selectMode(false))
      precondition(voice.liveMode && voice.preview == "Uncommitted")
    }
    voice.cancel()
    coordinator.companion.onToggleMode?()
    precondition(!voice.liveMode && coordinator.window == nil && coordinator.navigation.page == .home)
    precondition(!coordinator.live.active && !coordinator.live.sharing)
    for state in ["Idle", "Paused"] {
      precondition(!CompanionController.showsControls(state: state, hovering: false))
      precondition(CompanionController.showsControls(state: state, hovering: true))
    }
    for width: CGFloat in [32, 56, 132] {
      let small = BubbleLayout(edge: width, small: true)
      let full = BubbleLayout(edge: width, small: false)
      precondition(small.size.height <= 38 && small.size.width < full.size.width / 2)
      precondition(full.size.width >= 350 && full.size.width <= 525)
    }
    precondition(BubbleLayout(edge: 32, small: true).size.width < BubbleLayout(edge: 132, small: true).size.width)
    let instant = #"instant: open "Safari" (ok)"#
    precondition(LiveController.completionReply(answer: "", note: instant, acted: false).isEmpty)
    precondition(LiveController.completionReply(answer: "", note: "Opened Safari", acted: true).isEmpty)
    precondition(LiveController.completionReply(answer: "Two tabs", note: instant, acted: true) == "Two tabs")
    precondition(LiveController.completionReply(answer: "", note: "Two tabs", acted: false) == "Two tabs")
    precondition(LiveController.hint(.open(target: "Spotify")) == "Opening Spotify")
    precondition(LiveController.hint(.open(target: "/private/example")) == "Opening…")
    precondition(LiveController.hint(.press(keys: ["cmd", "l"])) == "Focusing URL bar")
    precondition(LiveController.hint(.type(text: "private draft")) == "Typing…")
    precondition(LiveController.hint(.click(x: 1, y: 2, button: .right, count: 1)) == "Right-clicking")
    precondition(LiveAction.openApp("safari").feedback == "Opening Safari")
    precondition(LiveAction.focusField("search").feedback == "Focusing Search")
    precondition(LiveAction.click("next page").feedback == "Clicking Next")
    for action: LiveAction in [.click("private"), .conversation("private"), .insert("private"),
                               .openApp("/private"), .webSearch("private"), .rename("private")] {
      precondition(!action.feedback.lowercased().contains("private"))
    }
    for p in [CGPoint(x: -160, y: 235), CGPoint(x: 0, y: 0), CGPoint(x: 252.5, y: -46.5)] {
      let pulse = CompanionController.pingFrame(at: p)
      precondition(pulse.midX == p.x && pulse.midY == p.y && pulse.width == pulse.height)
    }
    voice.liveMode = true
    voice.phase = .listening
    precondition(voice.smallLive && voice.inlineLiveControls)
    coordinator.refreshCompanion()
    precondition(coordinator.companion.inlineLiveControls && voice.onPauseLive != nil)
    let testPanel = RecorderPanel(session: voice, live: coordinator.live)
    for width: CGFloat in [32, 56, 132] {
      testPanel.configure(edge: width)
      precondition(testPanel.frame.size == BubbleLayout(edge: width, small: true).size)
    }
    voice.expandedLive = true
    testPanel.configure(edge: 56)
    precondition(!voice.smallLive && voice.inlineLiveControls && testPanel.frame.width == 414)
    voice.cancel()
    voice.liveMode = false
    precondition(!voice.expandedLive && !voice.smallLive && !voice.inlineLiveControls)
    voice.phase = .ready
    coordinator.live.showAction("Checking projects")
    testPanel.configure(edge: 56)
    precondition(testPanel.standaloneLive && testPanel.compactLive && testPanel.ignoresMouseEvents)
    precondition(OwnWindows.snapshot().clickThrough.contains(testPanel.windowNumber))
    precondition(!coordinator.live.speak && !coordinator.live.listening && !voice.liveMode)
    coordinator.live.finishAction()
    precondition(!coordinator.live.actionHint.isEmpty)
    coordinator.live.showAction("Clicking Next")
    precondition(coordinator.live.quickFeedback == nil && coordinator.live.actionHint == "Clicking Next")
    coordinator.live.stop()
    testPanel.configure(edge: 56)
    precondition(coordinator.live.actionHint.isEmpty && !testPanel.standaloneLive && !testPanel.ignoresMouseEvents)
    precondition(!OwnWindows.snapshot().clickThrough.contains(testPanel.windowNumber))
    print("Silent Live labels, private text filtering, click-through status and multi-display ping centers passed")
    print("Compact Live, expanded transcript, action labels and character scaling passed")
    let menu = coordinator.companion.characterMenu()
    precondition(menu.items.filter { !$0.isSeparatorItem }.map(\.title) == ["Settings…", "Orb", "Pip"])
    precondition(menu.items.filter { $0.state == .on }.count == 1)
    precondition(!CompanionController.showsControls(state: "Listening", hovering: true, live: true))
    precondition(!CompanionController.showsControls(state: "Listening", hovering: true))
    precondition(CompanionController.showsControls(state: "Working", hovering: false))
    for edge in [32, 56, 132] {
      let frame = CGRect(x: 20, y: 30, width: edge, height: edge)
      for x in [frame.minX, frame.maxX] {
        for y in [frame.minY, frame.maxY] {
          precondition(CompanionController.hitsResizeGrip(CGPoint(x: x, y: y), in: frame)
            == (x == frame.maxX && y == frame.maxY))
        }
      }
    }
    let fade = (0...14).map { CompanionController.fadeOpacity(CGFloat($0) / 14) }
    precondition(fade.first == 1 && fade.last == 0 && zip(fade, fade.dropFirst()).allSatisfy { $0 > $1 })
    for dark in [true, false] {
      let themes = CompanionTheme.allCases
      let colors = themes.map { $0.modeColor(live: true, dark: dark) }
      precondition(Set(colors).count == themes.count)
      for theme in themes {
        precondition(theme.modeColor(live: true, dark: dark) != theme.modeColor(live: false, dark: dark))
      }
    }
    print("Mode routing, idle fade, theme colors, upper-right grip and draft preservation passed")
  }

  func testMenu() {
    precondition(!Self.showsMenu(.leftMouseUp, modifiers: []))
    precondition(Self.showsMenu(.rightMouseUp, modifiers: []))
    precondition(Self.showsMenu(.leftMouseUp, modifiers: .control))
    precondition(Self.dashboardCloses(visible: true, onActiveSpace: true, miniaturized: false, inFront: true))
    precondition(!Self.dashboardCloses(visible: true, onActiveSpace: true, miniaturized: false, inFront: false))
    precondition(!Self.dashboardCloses(visible: false, onActiveSpace: true, miniaturized: false, inFront: true))
    precondition(!Self.dashboardCloses(visible: true, onActiveSpace: true, miniaturized: true, inFront: true))
    for enabled in [true, false] {
      let rows = statusMenu(canCheck: enabled).items.filter { !$0.isSeparatorItem }
      precondition(rows.map(\.title) == ["Settings…", "Check for Updates…", "Report an Issue…", "Beta Diagnostics…", "Quit Sidekick"])
      precondition(
        rows.map(\.action) == [#selector(App.settings), #selector(check), #selector(reportIssue), #selector(openDiagnostics), #selector(quit)])
      precondition(rows[1].isEnabled == enabled && rows.allSatisfy { $0.target === self })
    }
    // Exercise the second click without activating the app or showing a dashboard.
    let fixture = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 4, height: 4),
      styleMask: .borderless, backing: .buffered, defer: false)
    fixture.isReleasedWhenClosed = false
    fixture.alphaValue = 0
    fixture.ignoresMouseEvents = true
    window = fixture
    let inFront = windowInFront
    windowInFront = { _ in true }
    defer { windowInFront = inFront }
    for _ in 0..<2 {
      fixture.orderFrontRegardless()
      precondition(fixture.isVisible && fixture.isOnActiveSpace)
      toggleDashboard()
      precondition(!fixture.isVisible && window === fixture)
    }
    window = nil
    print("Repeated menu bar window dismissal passed")
    var motion = MeterMotion()
    let now = ContinuousClock.now
    precondition(motion.update(level: 0.6, at: now + .milliseconds(70)))
    precondition(motion.frame == MenuIcon.steps)
    for i in 2...4 { _ = motion.update(level: 0, at: now + .milliseconds(70 * i)) }
    precondition(motion.frame == 0)
    let id = UUID().uuidString
    let prefs = UserDefaults(suiteName: id)!
    let status = NSStatusBar.system.statusItem(withLength: 0)
    status.isVisible = false
    defer {
      NSStatusBar.system.removeStatusItem(status)
      prefs.removePersistentDomain(forName: id)
    }
    let button = status.button!
    let animator = MenuAnimator(button: button, defaults: prefs)
    for state in MenuActivity.allCases {
      animator.set(state.rawValue, recording: state == .listening)
      precondition(button.title == (state == .listening ? " •" : ""))
      let orb = button.image!
      precondition(orb.isTemplate && orb.size.width == 22)
      prefs.set("Pip", forKey: "sidekickCharacter")
      RunLoop.main.run(until: Date().addingTimeInterval(0.08))
      precondition(button.image !== orb && button.image?.isTemplate == true)
      precondition(button.accessibilityLabel()?.contains("Pip") == true)
      prefs.set("Orb", forKey: "sidekickCharacter")
      RunLoop.main.run(until: Date().addingTimeInterval(0.08))
      precondition(button.accessibilityLabel()?.contains("Orb") == true)
      precondition(state.frame(at: 0, reduced: true) == state.frame(at: 3.81, meter: 6, reduced: true))
    }
    print("Orb and Pip menu switching passed for all four states")
    print("Status clicks, menu commands, update availability and microphone meter passed")
  }

  func testGestures() {
    let suite = UUID().uuidString
    let settings = UserDefaults(suiteName: suite)!
    defer { settings.removePersistentDomain(forName: suite) }
    let choices = DictationShortcut.allCases
    precondition(DictationShortcut.saved(in: settings) == .optionSpace)
    precondition(Set(choices.map(\.eventID)).count == choices.count)
    precondition(Set(choices.map(\.carbonModifiers)).count == choices.count)
    for choice in choices {
      precondition(!(2...4).contains(choice.eventID))
      precondition(choice.carbonModifiers & UInt32(optionKey) != 0)
      settings.set(choice.rawValue, forKey: DictationShortcut.defaultsKey)
      precondition(DictationShortcut.saved(in: settings) == choice)
    }
    settings.set("unrecognized", forKey: DictationShortcut.defaultsKey)
    precondition(DictationShortcut.saved(in: settings) == .optionSpace)
    print("Shortcut choices, event identifiers and preferences passed")
    var key = GestureState()
    func edge(
      _ pressed: Bool, _ phase: Phase, _ mode: GestureState.Mode, _ ms: Int,
      _ expected: GestureState.Action, line: Int = #line
    ) {
      let action = key.handle(down: pressed, phase: phase, mode: mode, at: Double(ms) / 1000)
      precondition(action == expected, "Shortcut edge failed at line \(line)")
    }
    edge(true, .ready, .toggle, 0, .start)
    edge(true, .listening, .toggle, 5, .none)
    edge(false, .listening, .toggle, 10, .none)
    edge(true, .listening, .toggle, 15, .none)
    edge(false, .listening, .toggle, 18, .none)
    edge(true, .listening, .toggle, 120, .finish)
    edge(false, .finishing, .toggle, 130, .none)
    edge(true, .ready, .hold, 220, .start)
    edge(false, .listening, .hold, 230, .finish)
    // Auto: tap, then tap to send. Longer presses send on release.
    edge(true, .ready, .auto, 340, .start)
    edge(false, .listening, .auto, 580, .none)
    edge(true, .listening, .auto, 680, .finish)
    edge(false, .finishing, .auto, 770, .none)
    edge(true, .ready, .auto, 900, .start)
    edge(false, .listening, .auto, 1350, .finish)
    // The previous result is still being inserted.
    edge(true, .finishing, .toggle, 1500, .none)
    edge(false, .finishing, .toggle, 1600, .none)
    precondition(key.pending && key.resume(at: 1.62))
    edge(true, .listening, .toggle, 2000, .finish)
    edge(false, .finishing, .toggle, 2050, .none)
    edge(true, .finishing, .toggle, 2100, .none)
    edge(false, .finishing, .toggle, 2150, .none)
    edge(true, .finishing, .toggle, 2200, .none)
    edge(false, .finishing, .toggle, 2250, .none)
    precondition(!key.resume(at: 2.3))
    edge(true, .finishing, .hold, 2400, .none)
    edge(false, .finishing, .hold, 2700, .none)
    precondition(!key.resume(at: 2.8))
    edge(true, .finishing, .hold, 2800, .none)
    precondition(key.resume(at: 2.9))
    edge(false, .listening, .hold, 3050, .finish)
    edge(true, .finishing, .toggle, 3250, .none)
    edge(false, .finishing, .toggle, 3450, .none)
    precondition(!key.resume(at: 7.0))
    edge(true, .finishing, .auto, 7200, .none)
    key.reset()
    precondition(!key.resume(at: 7.4))
    edge(false, .ready, .auto, 7500, .none)
    edge(true, .ready, .hold, 7950, .start)
    key.reset(releaseKey: true)
    edge(true, .ready, .hold, 8050, .start)
    edge(false, .preparing, .hold, 8150, .finish)
    for (ms, expected) in [(563, GestureState.Action.none), (564, .finish), (565, .finish)] {
      key.reset(releaseKey: true)
      edge(true, .ready, .auto, 264, .start)
      edge(false, .listening, .auto, ms, expected)
    }
    // Subtracting these timestamps rounds the exact Auto boundary down.
    edge(true, .ready, .auto, 32000, .start)
    edge(false, .listening, .auto, 32300, .finish)
    edge(true, .finishing, .auto, 64000, .none)
    edge(false, .finishing, .auto, 64300, .none)
    precondition(!key.pending && !key.resume(at: 64.4))
    print("Toggle, hold, auto, pending presses, timeout and cancellation passed")
  }

  func testAudio() async throws {
    try testHistory()
    testModeRouting()
    testMenu()
    testGestures()
    testInsertionFeedback()
    try testLiveEdits()
    try AudioChecks.run()
    try await checkVoiceRoutes()
    let originalClipboard = NSPasteboard.general.changeCount
    let result = try await Insertion.shared.deliver("Um, I, I said café.")
    precondition(result == .unavailable)
    precondition(NSPasteboard.general.changeCount == originalClipboard)
    print("Gesture and no-target clipboard checks passed")
    let capture = Capture()
    let file = try AVAudioFile(forReading: URL(fileURLWithPath: CommandLine.arguments.last!))
    let results = AsyncStream<Bool>.makeStream()
    let reader = Task {
      try await LivePreview().transcribe(capture.pipe.stream) { _, final in
        results.continuation.yield(final)
      }
    }
    let b = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 2048)!
    while file.framePosition < file.length {
      try file.read(into: b, frameCount: 2048)
      try capture.append(b)
    }
    capture.stop()
    let audio = try capture.audio()
    precondition(audio.count > 16000)
    let text = try await reader.value
    results.continuation.finish()
    let live = await results.stream.contains(false)
    print("Apple Speech emitted live results", live)
    let words = text.lowercased()
    guard words.contains("tuesday"), live,
      words.components(separatedBy: "laptop").count == 2,
      words.components(separatedBy: "thank you").count == 2
    else { throw NoSpeech() }
    try await AudioChecks.replay(audio)
  }
}

extension App {
  func testInsertionFeedback() {
    let session = Session()
    session.prepared = false
    let text = "A sample dictation."
    var phases: [Phase] = []
    session.changed = { [unowned session] in phases.append(session.phase) }
    session.preview = text
    session.phase = .finishing
    session.completeInsertion(.inserted, text: text)
    precondition(phases == [.finishing, .ready])
    precondition(session.preview.isEmpty && session.notice.isEmpty)
    precondition(Insertion.Outcome.inserted.message.isEmpty)

    for outcome in [Insertion.Outcome.uncertain, .noCaret, .focusChanged, .secure] {
      phases.removeAll()
      session.phase = .finishing
      session.completeInsertion(outcome, text: text)
      precondition(session.phase == .retry && session.preview == text)
      precondition(!session.notice.isEmpty && session.notice == outcome.message)
      session.phase = .finishing
      session.completeInsertion(.inserted, text: text)
      precondition(phases == [.finishing, .retry, .finishing, .ready])
      precondition(session.preview.isEmpty && session.notice.isEmpty)
    }
    // The accessibility tree outlives a failed insertion, so Retry can find a web composer.
    let insertion = Insertion.shared
    let ask = insertion.askForTree
    var asked = 0
    insertion.askForTree = { asked += 1 }
    defer { insertion.askForTree = ask }
    insertion.requestEditorTree()
    session.phase = .finishing
    session.completeInsertion(.focusChanged, text: text)
    precondition(asked == 1 && insertion.treeRequest.held && session.phase == .retry)
    session.cancel()
    precondition(!insertion.treeRequest.held && asked == 1)
    print("Immediate dismissal after insertion and visible recovery on failure passed")
  }

  private func testHistoryDeletion() throws {
    let files = FileManager.default
    let now = Date()
    var failures = [String]()
    for action in ["clear", "remove", "expire", "import", "off"] {
      for route in ["retry", "restart", "stale"] {
        let id = UUID().uuidString
        let defaults = UserDefaults(suiteName: id)!
        let dir = URL.temporaryDirectory.appending(path: id)
        let file = dir.appending(path: "transcripts.json")
        let sentinel = file.appending(path: "sentinel")
        try files.createDirectory(at: dir, withIntermediateDirectories: false)
        defer {
          defaults.removePersistentDomain(forName: id)
          try? files.removeItem(at: dir)
        }
        let due = now.addingTimeInterval(3600)
        let imported = action == "import"
        if imported { defaults.set(Retention.forever.rawValue, forKey: "retention") }
        let target = Entry(id: UUID(), date: due.addingTimeInterval(-86400), text: "target",
                           sourceExpiry: imported ? due : nil)
        let keep = Entry(id: UUID(), date: now, text: "keep")
        let original = [keep, target]
        try JSONEncoder().encode(original).write(to: file)
        let store = History(directory: dir, defaults: defaults)
        let stale = History(directory: dir, defaults: defaults)
        var pruned = false
        store.didPrune = { rows in pruned = !rows.contains { $0.id == target.id } }
        let newer = Entry(id: UUID(), date: now, text: "newer", sourceExpiry: due.addingTimeInterval(60))
        let partial = ["remove", "expire", "import"].contains(action)
        if route != "stale" {
          try files.removeItem(at: file)
          try files.createDirectory(at: file, withIntermediateDirectories: false)
          try Data([1]).write(to: sentinel)
        } else if partial {
          try JSONEncoder().encode([newer] + original).write(to: file, options: .atomic)
        }
        switch action {
        case "clear": store.clear()
        case "remove": store.remove(target.id)
        case "off": store.set(.off)
        default: store.expire(due)
        }
        if route == "stale" {
          stale.add("late")
          stale.flush()
        } else {
          precondition(store.problem != nil && files.fileExists(atPath: sentinel.path))
          try files.removeItem(at: file)
          let expired = Entry(id: UUID(), date: now, text: "old import", sourceExpiry: now.addingTimeInterval(-1))
          let old = Entry(id: UUID(), date: now.addingTimeInterval(-172800), text: "old local")
          let additions = [newer, expired] + (imported ? [] : [old])
          try JSONEncoder().encode(additions + original).write(to: file)
        }
        let next = route == "retry" ? store : History(directory: dir, defaults: defaults)
        next.set(.forever)
        next.add("fresh")
        next.flush()
        let result = History(directory: dir, defaults: defaults)
        let newerSurvives = partial || (route != "stale" && action != "off")
        let expected = ["fresh"] + (newerSurvives ? ["newer"] : []) + (partial ? ["keep"] : [])
        let rows = result.entries.map(\.text)
        if !pruned || rows != expected || result.problem != nil
          || (newerSurvives && result.entries.first { $0.id == newer.id }?.sourceExpiry != newer.sourceExpiry)
        {
          failures.append(action + " " + route)
        }
      }
    }
    if !failures.isEmpty {
      print("History deletion failures", failures)
      throw NSError(domain: "HistoryDeletionChecks", code: 1)
    }
    print("15 blocked deletion, imported expiry, stale store and retry checks passed")
  }

  private func testInterruptedDictation() throws {
    let id = UUID().uuidString
    let dir = URL.temporaryDirectory.appending(path: id)
    let defaults = UserDefaults(suiteName: id)!
    let files = FileManager.default
    try files.createDirectory(at: dir, withIntermediateDirectories: false)
    defer {
      defaults.removePersistentDomain(forName: id)
      try? files.removeItem(at: dir)
    }
    let file = dir.appending(path: "transcripts.json")
    let sentinel = file.appending(path: "sentinel")
    let store = History(directory: dir, defaults: defaults)
    let recorder = Session()
    recorder.prepared = false
    recorder.history = store
    var failures = [String]()
    for option in Retention.allCases where option != .off {
      store.clear()
      store.set(.forever)
      store.add("revoked")
      store.add("also revoked")
      store.flush()
      try files.removeItem(at: file)
      try files.createDirectory(at: file, withIntermediateDirectories: false)
      try Data([1]).write(to: sentinel)
      store.set(.off)
      store.set(option)
      let blocked = store.problem != nil && store.entries.isEmpty && store.retention == .off
        && store.recordingPermit == nil && defaults.integer(forKey: "retention") == Retention.off.rawValue
      precondition(files.fileExists(atPath: sentinel.path))
      try files.removeItem(at: file)
      if store.retention == .off { store.set(option) }
      store.add("fresh")
      store.flush()
      let restarted = History(directory: dir, defaults: defaults)
      if !blocked || restarted.entries.map(\.text) != ["fresh"] || restarted.retention != option {
        failures.append("failed cleanup " + option.label)
      }
    }
    let events = ["complete", "clear", "offOn", "sleep", "quit", "discard", "preview", "saved", "live"]
    for start in Retention.allCases {
      for event in events {
        store.clear()
        store.set(start)
        recorder.liveMode = event == "live"
        recorder.beginHistory()
        recorder.phase = .finishing
        recorder.preview = "partial"
        if start == .off { store.set(.day) }
        if event != "preview" { recorder.stageFinal("finished 🌱") }
        switch event {
        case "clear": store.clear()
        case "offOn":
          store.set(.off)
          store.set(.day)
        case "discard": recorder.cancel()
        case "saved": recorder.saveFinal()
        default: break
        }
        if ["complete", "clear", "offOn", "live"].contains(event) { recorder.saveFinal() }
        recorder.flushForInterruption()
        if event == "sleep" { recorder.flushForInterruption() }
        recorder.cancel()
        recorder.saveFinal() // Late delivery completion must be inert.
        store.flush()
        let restarted = History(directory: dir, defaults: defaults)
        let keep = start != .off && ["complete", "sleep", "quit", "saved"].contains(event)
        if restarted.entries.map(\.text) != (keep ? ["finished 🌱"] : []) || restarted.problem != nil {
          failures.append(event + " " + start.label)
        }
      }
    }
    store.clear()
    store.set(.forever)
    recorder.liveMode = false
    recorder.phase = .retry
    recorder.preview = "pending"
    recorder.flushForInterruption()
    precondition(recorder.phase == .retry && recorder.preview == "pending" && store.entries.isEmpty)
    recorder.cancel()
    let now = Date()
    let due = now.addingTimeInterval(3600)
    let imported = Entry(id: UUID(), date: now, text: "import", sourceExpiry: due)
    let local = Entry(id: UUID(), date: now.addingTimeInterval(-86400), text: "local")
    try JSONEncoder().encode([imported, local]).write(to: file)
    let mixed = History(directory: dir, defaults: defaults)
    mixed.expire(due.addingTimeInterval(-1))
    precondition(mixed.entries.count == 2)
    mixed.expire(due)
    precondition(mixed.entries.map(\.id) == [local.id])
    if !failures.isEmpty {
      print("Dictation history failures", failures)
      throw NSError(domain: "DictationHistoryChecks", code: 1)
    }
    print("4 blocked cleanups, 45 dictation transitions and imported expiry passed")
  }

  func testHistory() throws {
    let id = UUID().uuidString
    let dir = URL.temporaryDirectory.appending(path: id)
    let defaults = UserDefaults(suiteName: id)!
    defer {
      defaults.removePersistentDomain(forName: id)
      try? FileManager.default.removeItem(at: dir)
    }
    let store = History(directory: dir, defaults: defaults)
    let now = Date()
    precondition(store.retention == .day)
    for option in [Retention.day, .two, .week] {
      store.set(option)
      store.add("test", at: now)
      let end = now.addingTimeInterval(Double(option.rawValue) * 86400)
      store.expire(end.addingTimeInterval(-1))
      precondition(store.entries.count == 1)
      store.expire(end)
      precondition(store.entries.isEmpty)
    }
    store.set(.forever)
    store.add("before", at: now.addingTimeInterval(-9 * 86400))
    store.add("after")
    store.expire(.distantFuture)
    precondition(store.entries.count == 2)
    store.flush()
    let reloaded = History(directory: dir, defaults: defaults)
    precondition(reloaded.entries.count == 2 && reloaded.retention == .forever)
    reloaded.set(.week)
    precondition(reloaded.entries.map(\.text) == ["after"])
    reloaded.clear()
    let files = try FileManager.default.contentsOfDirectory(atPath: dir.path)
    precondition(files.isEmpty && reloaded.entries.isEmpty)
    reloaded.set(.off)
    reloaded.add("ignored")
    precondition(reloaded.entries.isEmpty)
    reloaded.set(.forever)
    for index in 0..<100 { reloaded.add("Pending \(index)") }
    reloaded.clear()
    reloaded.flush()
    let pendingSession = Session()
    pendingSession.history = reloaded
    pendingSession.stageSample()
    precondition(pendingSession.phase == .ready)
    pendingSession.inputReady = true
    pendingSession.stageSample()
    precondition(pendingSession.phase == .retry && pendingSession.preview == "Hello from Sidekick.")
    precondition(pendingSession.retryTitle == "Insert" && reloaded.entries.isEmpty)
    pendingSession.cancel()
    let staged = reloaded.add("Pending insert")
    pendingSession.stageForInsertion("Pending insert", entryID: staged)
    pendingSession.stageSample()
    precondition(pendingSession.phase == .retry && pendingSession.preview == "Pending insert")
    reloaded.clear()
    precondition(pendingSession.phase == .ready && pendingSession.preview.isEmpty)
    let afterClear = History(directory: dir, defaults: defaults)
    precondition(afterClear.entries.isEmpty && afterClear.problem == nil)
    reloaded.add("Remove when turned off")
    reloaded.set(.off)
    reloaded.flush()
    let afterOff = try FileManager.default.contentsOfDirectory(atPath: dir.path)
    precondition(afterOff.isEmpty)
    let file = dir.appending(path: "transcripts.json")
    let damaged = Data("{Bad JSON}".utf8)
    defaults.set(0, forKey: "retention")
    try damaged.write(to: file)
    let unreadable = History(directory: dir, defaults: defaults)
    precondition(unreadable.problem != nil)
    unreadable.add("Must not replace an unreadable file")
    unreadable.flush()
    let preserved = try Data(contentsOf: file)
    precondition(preserved == damaged)
    unreadable.clear()
    precondition(unreadable.problem == nil && !FileManager.default.fileExists(atPath: file.path))

    // An unexpected folder is not our history file. Neither Delete All nor
    // startup with retention off should remove anything inside it.
    try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
    let fixture = file.appending(path: "unrelated.txt")
    try Data("keep".utf8).write(to: fixture)
    let unexpected = History(directory: dir, defaults: defaults)
    unexpected.clear()
    precondition(unexpected.problem != nil && FileManager.default.fileExists(atPath: fixture.path))
    defaults.set(Retention.off.rawValue, forKey: "retention")
    let disabled = History(directory: dir, defaults: defaults)
    precondition(disabled.problem != nil && FileManager.default.fileExists(atPath: fixture.path))
    print("Retention, restart, unreadable history and concurrent deletion checks passed")
  }
}

extension App {
  // Inject time and an in-process IMK client into the production polling loop.
  // No input source selection, UI activation, real sleep or keyboard events.
  func testDeliveryPolling() async throws {
    await DirectInsertion.checkKeyConfirmations()
    try await testFallbackOwnership()
    try await testHandoffDeadline()
    typealias Step = Insertion.ConnectionStep
    let plans = Step.plan(for: "test.editor") + Step.plan(for: "com.apple.Safari")
      + Step.plan(for: "com.apple.Safari", manualRetry: true)
    var checked = 0
    for budget in Set(plans.map { $0.waitMS }).sorted() {
      // Ordinary polls start immediately and stop before the deadline.
      let slots = (budget + 5) / 6
      try await testLastActivation(budget: budget, slots: slots)
      for delay in 0...slots {
        for expected in [Insertion.Outcome.inserted, .uncertain, .focusChanged, .noCaret, .composing] {
          let client = ChangingClient()
          client.target = ""
          client.emptyField(then: NSRange(location: 4, length: 0))
          client.echo = expected == .uncertain ? "oops" : "text"
          if expected == .noCaret { client.carets = [NSRange(location: NSNotFound, length: 0)] }
          if expected == .composing { client.marks = [NSRange(location: 0, length: 1)] }
          var clock = ContinuousClock.now
          var probes = 0
          let result = try await Insertion.pollDelivery(
            waitMS: budget, now: { clock }, pause: { clock = clock.advanced(by: $0) }
          ) { _ in
            precondition(probes < slots && client.commits == 0)
            if probes == delay { client.target = "test.editor" }
            probes += 1
            let delivery = YapInsert(client, "test.editor", "text") { expected != .focusChanged }
            return Insertion.deliveryOutcome(delivery, blocked: .focusChanged)
          }
          precondition(result == (delay < slots ? expected : nil))
          precondition(probes == min(delay + 1, slots))
          let attempted = delay < slots && (expected == .inserted || expected == .uncertain)
          precondition(client.commits == (attempted ? 1 : 0))
          checked += 1
        }
      }
      var probes = 0
      do {
        _ = try await Insertion.pollDelivery(waitMS: budget, pause: { _ in throw CancellationError() }) { _ in
          probes += 1
          return nil
        }
        preconditionFailure("Cancellation lost")
      } catch is CancellationError { precondition(probes == 1) }
    }
    print("\(checked) delayed identity and delivery cases passed, including timeout boundaries")
  }

  // Revoke the request before fallback, inside the permission query, or
  // inside restoration. Neither cancellation nor a new ticket may be ignored.
  private func testFallbackOwnership() async throws {
    enum Phase: CaseIterable { case stable, before, permission, restore }
    for phase in Phase.allCases {
      for cancel in [false, true] {
        for allowed in [false, true] {
          for success in [false, true] {
            let task = Task { @MainActor in
              var current = true, checks = 0, restores = 0
              func revoke(_ at: Phase) {
                guard phase == at else { return }
                if cancel { withUnsafeCurrentTask { $0?.cancel() } } else { current = false }
              }
              let shouldRestore = allowed && (phase == .stable || phase == .restore)
              let revoked = phase != .stable && (phase != .restore || allowed)
              revoke(.before)
              do {
                let fallback = try Insertion.restoreForFallback(current: { current }, eligible: {
                  checks += 1
                  revoke(.permission)
                  return allowed
                }, restore: {
                  restores += 1
                  revoke(.restore)
                  return success
                })
                precondition(!revoked && fallback == (allowed && success))
              } catch is CancellationError { precondition(revoked) }
              precondition(checks == (phase == .before ? 0 : 1) && restores == (shouldRestore ? 1 : 0))
            }
            try await task.value
          }
        }
      }
    }
  }

  private func testHandoffDeadline() async throws {
    let plan = Insertion.ConnectionStep.plan(for: "test.editor")
    let budget = plan.first { $0.step == .handoff }!.waitMS
    let start = ContinuousClock.now
    let marker = YapController.Publication(at: start)
    let last = ((budget - 1) / 6) * 6
    for release in last...(budget + 1) {
      for late in [false, true] {
        var clock = start, probes = 0, splits = 0
        let outcome = try await Insertion.pollDelivery(
          waitMS: budget, now: { clock }, pause: { delay in
            if delay < .milliseconds(6) && clock == start + .milliseconds(last) {
              splits += 1
              if late { clock = clock + .milliseconds(1) }
            }
            clock = clock + delay
            precondition(clock <= start + .milliseconds(last + 6))
          }, publication: { marker }, waitingForPanel: { clock < start + .milliseconds(release) }
        ) { observed in
          guard clock >= start + .milliseconds(release) else { return nil }
          precondition(observed === marker && clock < start + .milliseconds(budget))
          probes += 1
          return .uncertain
        }
        let eligible = release == last || (!late && release < budget)
        precondition(probes == (eligible ? 1 : 0) && outcome == (eligible ? .uncertain : nil))
        precondition(splits == (release == last ? 0 : 1))
      }
    }
    print("Keyboard restoration ownership and handoff deadlines passed")
  }

  // Drive the final polling interval separately from ordinary identity
  // delays. Only a newly published client inside the budget can qualify.
  private func testLastActivation(budget: Int, slots: Int) async throws {
    typealias Marker = YapController.Publication
    enum Arrival: CaseIterable {
      case fromNil, fresh, deadline, late, stale, earlierSlot, unchanged, deactivated
    }
    let start = ContinuousClock.now
    let limit = start + .milliseconds(budget)
    let outcomes: [Insertion.Outcome?] = [
      .inserted, .uncertain, .secure, .focusChanged, .noCaret, .composing, .unavailable, nil,
    ]
    for arrival in Arrival.allCases {
      for grace in [0, 6, 7] {
        for terminal in outcomes {
          var clock = start
          var marker: Marker? = arrival == .fromNil ? nil : Marker(at: start)
          let client = ChangingClient()
          client.emptyField(then: NSRange(location: 4, length: 0))
          client.echo = terminal == .uncertain ? "oops" : "text"
          var sleeps = 0
          var probes = 0
          let result = try await Insertion.pollDelivery(
            waitMS: budget, now: { clock },
            pause: { duration in
              sleeps += 1
              precondition(sleeps <= slots)
              clock = clock.advanced(by: duration)
              if sleeps == slots {
                clock = limit + .milliseconds(grace)
                switch arrival {
                case .fromNil, .fresh: marker = Marker(at: limit.advanced(by: .nanoseconds(-1)))
                case .deadline: marker = Marker(at: limit)
                case .late: marker = Marker(at: limit + .nanoseconds(1))
                case .stale: marker = Marker(at: start.advanced(by: .nanoseconds(-1)))
                case .earlierSlot: marker = Marker(at: start)
                case .unchanged: break
                case .deactivated: marker = nil
                }
              }
            }, publication: { marker }
          ) { observed in
            probes += 1
            precondition(observed === marker && client.commits == 0)
            guard probes > slots else { return nil }
            guard terminal == .inserted || terminal == .uncertain else { return terminal }
            let delivery = YapInsert(client, "test.editor", "text") { true }
            return Insertion.deliveryOutcome(delivery, blocked: .focusChanged)
          }
          let eligible = (arrival == .fresh || arrival == .fromNil) && grace <= 6
          let wrote = eligible && (terminal == .inserted || terminal == .uncertain)
          precondition(client.commits == (wrote ? 1 : 0))
          precondition(probes == slots + (eligible ? 1 : 0) && sleeps == slots)
          precondition(result == (eligible ? terminal : nil))
        }
      }
    }
    // Cancel in the last sleep even when a fresh callback arrives and the
    // injected sleep returns normally. Do not cancel the parent test task.
    let cancelled = Task { @MainActor in
      var clock = start
      var marker: Marker?
      var probes = 0
      do {
        _ = try await Insertion.pollDelivery(
          waitMS: budget, now: { clock }, pause: { _ in
            clock = limit
            marker = Marker(at: limit.advanced(by: .nanoseconds(-1)))
            withUnsafeCurrentTask { $0?.cancel() }
          }, publication: { marker }
        ) { _ in
          probes += 1
          return nil
        }
        preconditionFailure("Cancelled final probe ran")
      } catch is CancellationError { precondition(probes == 1) }
    }
    try await cancelled.value
    print("Final activation checks passed at \(budget) ms, including cancellation")
  }

  func testInput() {
    do {
      try testHistoryDeletion()
      try testInterruptedDictation()
    } catch {
      print("Dictation history fixture failed", error)
      exit(1)
    }
    func verify(_ ok: Bool, line: Int = #line) {
      guard ok else {
        print("Input validation failed at line", line)
        exit(4)
      }
    }
    guard let server = YapStartServer(), NSClassFromString("SidekickController") != nil else {
      print("IMKServer failed to initialize")
      exit(1)
    }
    if CommandLine.arguments.contains("--check-source") {
      guard let source = Insertion.source(),
        let prior = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue()
      else {
        print("Enable the installed input source before checking keyboard switching.")
        exit(4)
      }
      let selected = TISSelectInputSource(source) == noErr && Insertion.selected
      verify(TISSelectInputSource(prior) == noErr)
      verify(selected)
      print("Input source selection and restoration passed")
    }
    verify(!YapHasComposition(NSRange(location: NSNotFound, length: NSNotFound)))
    verify(!YapHasComposition(NSRange(location: 12, length: 0)))
    verify(YapHasComposition(NSRange(location: 0, length: 3)))
    let installed = Date(timeIntervalSince1970: 1000)
    let old = installed.addingTimeInterval(-1)
    let noClient = Insertion.Outcome.disconnected(
      name: "ChatGPT", launch: old, installation: installed)
    verify(noClient == .noConnection(app: "ChatGPT", predatesInstall: true))
    verify(noClient.message.contains("Refocus ChatGPT"))
    verify(
      Insertion.Outcome.disconnected(name: "ChatGPT", launch: installed, installation: old)
        == .noConnection(app: "ChatGPT", predatesInstall: false))
    verify(
      Insertion.Outcome.disconnected(name: nil, launch: nil, installation: nil)
        == .noConnection(app: "the app", predatesInstall: false))
    let staleSafari = Insertion.Outcome.disconnected(
      name: "Safari", launch: old, installation: installed)
    verify(staleSafari.message.contains("⌘V"))
    for id in ["com.apple.Safari", "com.apple.SafariTechnologyPreview"] {
      let automatic = Insertion.ConnectionStep.plan(for: id)
      verify(automatic.first?.step == .direct && automatic.count > 2)
      verify(automatic.dropFirst().allSatisfy { $0.step == .register })
      verify(automatic.reduce(0) { $0 + $1.waitMS + 90 } < 2000)
      verify(Insertion.ConnectionStep.plan(for: id, manualRetry: true).map { $0.step }
        == [.direct, .register, .handoff])
    }
    verify(Insertion.ConnectionStep.plan(for: "test.editor").map { $0.step }
      == [.direct, .handoff, .register, .cycleInPanel])
    let suite = UUID().uuidString
    let settings = UserDefaults(suiteName: suite)!
    defer { settings.removePersistentDomain(forName: suite) }
    let path = URL(fileURLWithPath: "/Library/Input Methods/Sidekick.app")
    var calls = 0
    func register(
      _ build: String, _ date: Date, force: Bool = false, ok: Bool = true,
      url: URL? = nil
    ) -> Bool {
      SourceRegistration(url: url ?? path, build: build, created: date)
        .refresh(force: force, defaults: settings) { candidate in
          verify(candidate == path)
          calls += 1
          return ok
        }
    }
    verify(!register("11", old, url: URL(fileURLWithPath: "/Applications/Sidekick.app")))
    verify(calls == 0)
    verify(register("11", old) && register("11", old) && calls == 1)
    verify(!register("12", old, ok: false) && calls == 2)
    verify(register("12", old) && calls == 3)
    verify(register("12", installed) && calls == 4)
    verify(register("12", installed, force: true) && calls == 5)
    DirectInsertion.check()
    print("Input registration, update, reinstall and failed refresh recovery passed")
    // The final remote echo can itself change the owner, caret or marked text.
    var staleEchoes = 0
    for identifier in ["test.editor", "com.apple.Safari", "com.apple.SafariTechnologyPreview"] {
      for phrase in ["word", "é", "🌐", "字", "e\u{301}"] {
        for fault in 0...3 {
          let client = ChangingClient(), empty = NSRange(location: 0, length: 0)
          client.target = identifier
          client.emptyField(then: NSRange(location: phrase.utf16.count, length: 0))
          client.echo = phrase
          client.afterEcho = { [unowned client] in
            switch fault {
            case 1: client.target = "other.editor"
            case 2: client.carets = [empty]
            case 3: client.marks = [NSRange(location: 0, length: 1)]
            default: break
            }
          }
          let result = YapInsert(client, identifier, phrase) { true }
          if result != (fault == 0 ? .sent : .uncertain) || client.commits != 1 { staleEchoes += 1 }
        }
      }
    }
    print("Post-echo changes: \(staleEchoes) failures in 60 cases")
    verify(staleEchoes == 0)
    let unstable = ChangingClient()
    let empty = NSRange(location: 0, length: 0)
    let missing = NSRange(location: NSNotFound, length: NSNotFound)
    let some = NSRange(location: 0, length: 2)
    unstable.carets = [missing]
    verify(YapInsert(unstable, "test.editor", "text") { true } == .noCaret)
    unstable.carets = [empty, some]
    verify(YapInsert(unstable, "test.editor", "text") { true } == .blocked)
    unstable.carets = [empty]
    unstable.marks = [missing, some]
    verify(YapInsert(unstable, "test.editor", "text") { true } == .composing)
    verify(unstable.commits == 0)
    unstable.marks = [missing]
    verify(YapInsert(unstable, "test.editor", "text") { true } == .uncertain)
    verify(unstable.commits == 1)
    verify(!YapCanReceiveReturn(nil, "test.editor"))
    verify(!YapCanReceiveReturn(unstable, "wrong.app"))
    verify(YapCanReceiveReturn(unstable, "test.editor"))
    unstable.marks = [some]
    verify(!YapCanReceiveReturn(unstable, "test.editor"))
    unstable.marks = [missing]
    unstable.carets = [missing]
    verify(!YapCanReceiveReturn(unstable, "test.editor"))
    let accepted = NSRange(location: 4, length: 0)
    for echo: String? in [nil, "ot", "oops", "text"] {
      unstable.emptyField(then: accepted)
      unstable.echo = echo
      let before = unstable.commits
      let result = YapInsertForReturn(unstable, "test.editor", "text") { true }
      verify(result == (echo == "text" ? .sent : .uncertain))
      verify(unstable.commits == before + 1)
    }
    unstable.emptyField(then: accepted)
    unstable.carets.append(empty)
    verify(YapInsertForReturn(unstable, "test.editor", "text") { true } == .uncertain)
    unstable.emptyField(then: accepted)
    unstable.marks = [missing, missing, missing, some]
    verify(YapInsertForReturn(unstable, "test.editor", "text") { true } == .uncertain)
    print("Return rejected for missing, mismatched, clipped, moved and marked text")
    let safari = ChangingClient()
    safari.target = "com.apple.Safari"
    let word = "Hi 🌳"
    safari.echo = word
    let expected = NSRange(location: word.utf16.count, length: 0)
    let jumped = NSRange(location: expected.location + 12, length: 0)
    for after in [empty, NSRange(location: 2, length: 0), jumped, missing, some] {
      safari.emptyField(then: after)
      let calls = safari.commits
      verify(YapInsert(safari, safari.target, word) { true } == .uncertain)
      verify(safari.commits == calls + 1)
    }
    safari.emptyField(then: expected)
    verify(YapInsert(safari, safari.target, word) { true } == .sent)
    safari.selectedPrefix = "xy"
    safari.carets = [some, some, some, expected]
    verify(YapInsert(safari, safari.target, word) { true } == .sent)
    safari.emptyField(then: expected)
    safari.selectedPrefix = nil
    let beforeWrite = safari.commits
    let outcome = YapInsert(safari, safari.target, word) { safari.commits == beforeWrite }
    verify(outcome == .uncertain && safari.commits == beforeWrite + 1 && safari.commits == 8)
    verify(YapIsSafari("com.apple.SafariTechnologyPreview"))
    verify(!YapIsSafari("com.apple.Safari.WebApp"))
    print("Safari accepted, clipped, rejected and unconfirmed edits sent at most once")
    print("Disconnected app, missing caret and changing selection/composition checks passed")
    let recovery = Session()
    ReturnKey.checkDeferredStop(recovery)
    let local = NSPasteboard.withUniqueName()
    defer { local.releaseGlobally() }
    let clipboard = NSPasteboard.general.changeCount
    recovery.completeInsertion(staleSafari, text: word)
    verify(recovery.phase == .retry && recovery.preview == word)
    recovery.copyTranscript(to: local)
    verify(local.string(forType: .string) == word && recovery.phase == .ready)
    verify(NSPasteboard.general.changeCount == clipboard)
    print("Safari recovery keeps focus and copies only on request")
    let editor = NSTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 100))
    let proxy = YapTestClient(editor)
    defer { withExtendedLifetime(proxy) {} }
    guard let controller = YapController(server: server, delegate: nil, client: proxy) else {
      exit(2)
    }
    controller.activateServer(proxy)
    verify(YapController.active === controller)
    verify(controller.recognizedEvents(proxy) == 0)
    verify(controller.acceptsReturn(in: "test.editor"))
    verify(!controller.acceptsReturn(in: "wrong.app"))
    // Force stale callbacks during the ownership check itself, including
    // reactivation of the same object. No system input source is selected.
    for result in [YapDelivery.sent, .unavailable, .connecting, .uncertain] {
      for currentTicket in [false, true] {
        for change in 0..<3 {
          YapController.active = controller
          let observed = controller.publication!
          var remembered = false
          controller.finishProbe(result, observed: observed, current: {
            if change == 1 { controller.activateServer(proxy) }
            if change == 2 { YapController.active = nil }
            return currentTicket
          }) { remembered = true }
          let owner = currentTicket && change == 0
          verify(remembered == (owner && result == .sent))
          if result == .sent || result == .unavailable {
            verify((YapController.active === controller) == (change != 2 && !(owner && result == .unavailable)))
          } else {
            verify(YapController.active === controller)
          }
        }
      }
    }
    YapController.active = controller
    editor.string = ""
    verify(controller.insert("stale", into: "test.editor") {
      controller.activateServer(proxy)
      return true
    } == .blocked)
    verify(editor.string.isEmpty && YapController.active === controller)
    verify(controller.insert("fresh", into: "test.editor") == .sent && editor.string == "fresh")
    print("24 cache ownership cases and reentrant same-controller recovery passed")
    let otherEditor = NSTextView(frame: editor.frame)
    let otherProxy = YapTestClient(otherEditor)
    guard let other = YapController(server: server, delegate: nil, client: otherProxy) else { exit(2) }
    for nested in [controller, other] {
      let old = controller.publication!
      verify(controller.owns(old))
      controller.receiveActivation(proxy) {
        verify(!controller.owns(old) && YapController.active == nil)
        nested.activateServer(nested === controller ? proxy : otherProxy)
      }
      verify(YapController.active === nested && !controller.owns(old))
      let active = nested.publication!
      verify(nested.owns(active) && !controller.owns(old))
      controller.activateServer(proxy)
      verify(!nested.owns(active) && controller.owns(controller.publication!))
    }
    verify(otherEditor.string.isEmpty && editor.string == "fresh")
    print("Nested activations revoke prior Return and warm-cache identity")
    let before = NSPasteboard.general.changeCount
    editor.string = "Hello"
    editor.setSelectedRange(NSRange(location: 5, length: 0))
    verify(YapInsertForReturn(proxy, "test.editor", "🌍") { true } == .sent)
    verify(editor.string == "Hello 🌍")
    editor.string = "Hello world"
    editor.setSelectedRange(NSRange(location: 6, length: 0))
    verify(controller.insert("dear ", into: "test.editor") == .sent)
    verify(editor.string == "Hello dear world")
    editor.setSelectedRange(NSRange(location: 6, length: 4))
    verify(controller.insert("🌍", into: "test.editor") == .sent)
    verify(editor.string == "Hello 🌍 world")
    verify(controller.insert("oops", into: "wrong.app") == .unavailable)
    verify(editor.string == "Hello 🌍 world")
    verify(controller.insert("no", into: "test.editor", whileCurrent: { false }) == .blocked)
    verify(controller.insert("", into: "test.editor") == .unavailable)
    verify(editor.string == "Hello 🌍 world")
    editor.string = ""
    for phrase in ["The blue bicycle is outside.", "The green train arrives at noon."] {
      verify(controller.insert(phrase, into: "test.editor") == .sent)
    }
    verify(editor.string == "The blue bicycle is outside. The green train arrives at noon.")
    for (left, phrase, expected) in [
      ("Hello", "world", "Hello world"), ("Hello ", "world", "Hello world"),
      ("Hello", " world", "Hello world"), ("Hi!", "Next", "Hi! Next"),
      ("Hi\n", "Next", "Hi\nNext"), ("Hi\t", "Next", "Hi\tNext"),
      ("Hi\u{a0}", "Next", "Hi\u{a0}Next"), ("Hello", ", yes", "Hello, yes"),
      ("(", "hello", "(hello"), ("well-", "known", "well-known"),
      ("Café.", "Encore", "Café. Encore"), ("🌍", "Hello", "🌍 Hello"),
      ("A\u{202f}", "B", "A\u{202f}B"), ("Ready.\r\n", "Okay", "Ready.\r\nOkay"),
      ("Title", "…", "Title…"), ("“", "Welcome", "“Welcome"), ("@", "Sidekick", "@Sidekick"),
      ("e\u{301}", "clair", "e\u{301} clair"), ("One", "🌱", "One 🌱"),
    ] {
      editor.string = left
      editor.setSelectedRange(NSRange(location: left.utf16.count, length: 0))
      verify(controller.insert(phrase, into: "test.editor") == .sent)
      verify(editor.string == expected)
    }
    for (prefix, suffix, phrase, expected) in [
      ("Hello ", "friend", "my", "Hello my friend"),
      ("Hello", " friend", "my", "Hello my friend"),
      ("Hello ", " friend", "my", "Hello my friend"),
      ("First.\n", "line", "New", "First.\nNew line"),
      ("", "world", "Hello", "Hello world"),
      ("", " world", "Hello", "Hello world"),
      ("", "! Yes", "Hello", "Hello! Yes"),
      ("Hello ", ", world", "there", "Hello there, world"),
      ("Hello ", "🌈", "bright", "Hello bright 🌈"),
      ("Hello ", "world", "my ", "Hello my world"),
      ("Hello ", "world", "my\n", "Hello my\nworld"),
      ("don’", "", "t", "don’t"),
      ("She said ‘okay’", "", "again", "She said ‘okay’ again"),
      ("🌱 ", "Émile", "Hello", "🌱 Hello Émile"),
      ("Contact ", "alex", "@", "Contact @alex"),
      ("Hello ", "there", "well-", "Hello well-there"),
    ] {
      editor.string = prefix + suffix
      editor.setSelectedRange(NSRange(location: prefix.utf16.count, length: 0))
      verify(controller.insert(phrase, into: "test.editor") == .sent)
      verify(editor.string == expected)
    }
    print("Mid-sentence dictation, line starts, punctuation and adjacent Unicode passed")
    print("Consecutive dictation, whitespace and punctuation checks passed")
    for i in 0..<100 {
      let phrase = "Um, I, I said line \(i) — café"
      editor.string = "a b"
      editor.setSelectedRange(NSRange(location: 1, length: 1))
      verify(controller.insert(phrase, into: "test.editor") == .sent)
      verify(editor.string == "a" + phrase + "b")
    }
    editor.setMarkedText(
      "ongoing", selectedRange: NSRange(location: 0, length: 1),
      replacementRange: NSRange(location: 0, length: 1))
    verify(controller.insert("oops", into: "test.editor") == .composing)
    verify(NSPasteboard.general.changeCount == before)
    controller.deactivateServer(proxy)
    verify(YapController.active == nil)
    verify(controller.recognizedEvents(proxy) == 0)
    verify(controller.insert("oops", into: "test.editor") == .unavailable)
    print("IMK server, controller, caret, replacement, Unicode, target and clipboard checks passed")
  }
}

// A synthetic candidate exercises both sides of the gate without model weights.
private actor VoiceFixture: SpeechCandidate {
  let peakMB = 3700.0
  var calls = 0
  func prepare() async throws {}
  func decode(_ samples: [Float]) async throws -> String {
    guard !samples.isEmpty else { throw VoiceError.audio }
    defer { calls += 1 }
    return VoiceCheck.sentences[max(0, calls - 1)]
  }
}

extension App {
  func checkVoiceRoutes() async throws {
    precondition(SetupStep.model.pages == [.model, .voice, .access, .finish])
    precondition(SetupStep.dictation.pages == [.dictation, .done])
    precondition(SetupStep.done.next == nil && SetupStep.dictation.next == .done)
    precondition(!LiveModel.moe.files.hasAudio && LiveModel.small.files.hasAudio && LiveModel.medium.files.hasAudio)
    precondition(!VoiceCheck.matches("Can you send the notes.", reference: "Can you send the notes?"))
    precondition(!VoiceCheck.matches("I sent the notes.", reference: "Can you send the notes?"))
    precondition(!VoiceCheck.fits(peakMB: 6500, modelBytes: 5_000_000_000, budget: 10_000_000_000))
    let candidate = VoiceFixture()
    let failure = try await VoiceCheck.assess(candidate, files: .gemmaE2B, budget: 16_000_000_000)
    if let failure { throw NSError(domain: "sidekick.voice", code: 1, userInfo: [NSLocalizedDescriptionKey: failure]) }
    let calls = await candidate.calls
    precondition(calls == 4)
    let route = VoiceRouter()
    let local = Session()
    route.dictationOnly(session: local)
    precondition(!route.usesModel && !route.checking && route.evaluated && local.voiceWorker == nil)
    precondition(local.prepared == (SecondPass.localModels != nil))
    print("Model-first and Dictation-only routes, speech fixtures, streaming preview and qualification passed")
  }
}
