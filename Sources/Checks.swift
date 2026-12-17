import AVFoundation
import Carbon.HIToolbox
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
  @objc func attributedSubstringFromRange(_ range: NSRange) -> NSAttributedString? {
    guard let echo, range.location == 0, range.length == echo.utf16.count else { return nil }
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
      if page == .live || page == .diagnostics { continue } // ImageRenderer cannot render AppKit scroll views.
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
    session.meter.levels = (0..<28).map { abs(sin(Double($0) * 0.75) * cos(Double($0) * 0.24)) }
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
    for page in [Page.home, .settings] {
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
    let menu = coordinator.companion.characterMenu()
    precondition(menu.items.filter { !$0.isSeparatorItem }.map(\.title) == ["Settings…", "Orb", "Pip"])
    precondition(menu.items.filter { $0.state == .on }.count == 1)
    precondition(CompanionController.showsControls(state: "Listening", hovering: true, live: true))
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
    print("Immediate dismissal after insertion and visible recovery on failure passed")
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
  func testInput() {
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
    verify(YapInsert(unstable, "test.editor", "text") { true } == .sent)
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
      unstable.carets = [empty, empty, accepted]
      unstable.echo = echo
      let before = unstable.commits
      let result = YapInsertForReturn(unstable, "test.editor", "text") { true }
      verify(result == (echo == "text" ? .sent : .uncertain))
      verify(unstable.commits == before + 1)
    }
    unstable.carets = [empty, empty, accepted, empty]
    verify(YapInsertForReturn(unstable, "test.editor", "text") { true } == .uncertain)
    unstable.carets = [empty, empty, accepted]
    unstable.marks = [missing, missing, some]
    verify(YapInsertForReturn(unstable, "test.editor", "text") { true } == .uncertain)
    print("Return rejected for missing, mismatched, clipped, moved and marked text")
    let safari = ChangingClient()
    safari.target = "com.apple.Safari"
    let word = "Hi 🌳"
    let expected = NSRange(location: word.utf16.count, length: 0)
    let jumped = NSRange(location: expected.location + 12, length: 0)
    for after in [empty, NSRange(location: 2, length: 0), jumped, missing, some] {
      safari.carets = [empty, empty, after]
      let calls = safari.commits
      verify(YapInsert(safari, safari.target, word) { true } == .uncertain)
      verify(safari.commits == calls + 1)
    }
    safari.carets = [empty, empty, expected]
    verify(YapInsert(safari, safari.target, word) { true } == .sent)
    safari.carets = [some, some, expected]
    verify(YapInsert(safari, safari.target, word) { true } == .sent)
    safari.carets = [empty, empty, expected]
    var stillFocused = true
    let outcome = YapInsert(safari, safari.target, word) {
      defer { stillFocused = false }
      return stillFocused
    }
    verify(outcome == .uncertain && safari.commits == 8)
    verify(YapIsSafari("com.apple.SafariTechnologyPreview"))
    verify(!YapIsSafari("com.apple.Safari.WebApp"))
    print("Safari accepted, clipped, rejected and unconfirmed edits sent at most once")
    print("Disconnected app, missing caret and changing selection/composition checks passed")
    let recovery = Session()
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
