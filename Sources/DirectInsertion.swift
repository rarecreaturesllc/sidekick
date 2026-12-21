import AppKit
import ApplicationServices
import Carbon.HIToolbox

import FreefallCore
import FreefallClient

extension AXNode {
  // A missing range reply differs from an empty one. Only the caller can
  // decide whether it still owns the field and may use a fallback.
  func textSpan(at index: Int, length: Int) -> String? {
    var range = CFRange(location: index, length: length)
    var value: CFTypeRef?
    guard let argument = AXValueCreate(.cfRange, &range),
      AXUIElementCopyParameterizedAttributeValue(element, kAXStringForRangeParameterizedAttribute as CFString,
        argument, &value) == .success else { return nil }
    return value as? String
  }
}

/// Keep one delivery route per request. Never replay after an uncertain write.
@MainActor enum DirectInsertion {
  private static func terminal(_ id: String) -> Bool {
    let bundle = id.lowercased()
    return ["terminal", "iterm2", "ghostty", "alacritty", "wezterm", "warp-terminal",
            "net.kovidgoyal.kitty", "co.zeit.hyper", "termius", "tabby", "dev.warp"]
      .contains { bundle.contains($0) }
  }

  private static func focused(_ root: AXUIElement, pid: pid_t) -> AXUIElement? {
    guard let field = AXNode(root).focused?.element else { return nil }
    var owner: pid_t = 0
    guard AXUIElementGetPid(field, &owner) == .success, owner == pid else { return nil }
    return field
  }

  private static func caret(_ field: AXUIElement) -> Int? {
    guard let selection = LiveNative.selection(AXNode(field)), selection.length == 0 else { return nil }
    return selection.location
  }

  // NSTextView may omit AXEnabled entirely. Accept that *specific* omission
  // only for a text area that independently confirms it can replace selected
  // text. An explicit false, an IPC error or an unknown control always fails.
  static func allowsEditing(_ status: AXError, value: Bool?, role: String,
                            canReplace: @autoclosure () -> Bool) -> Bool {
    switch status {
    case .success: return value == true
    case .attributeUnsupported, .noValue: return role == "AXTextArea" && canReplace()
    default: return false
    }
  }

  static func isEnabled(_ field: AXUIElement, role: String) -> Bool {
    var enabled: CFTypeRef?
    let status = AXUIElementCopyAttributeValue(field, kAXEnabledAttribute as CFString, &enabled)
    return allowsEditing(status, value: enabled as? Bool, role: role,
                         canReplace: AXNode(field).isSettable(kAXSelectedTextAttribute))
  }

  private static func validate(_ field: AXUIElement, chat: Bool) -> Insertion.Outcome? {
    guard let role = AXNode(field).attr(kAXRoleAttribute) as? String,
      ["AXTextField", "AXTextArea", "AXComboBox"].contains(role) else { return .noCaret }
    var subrole: CFTypeRef?
    switch AXUIElementCopyAttributeValue(field, kAXSubroleAttribute as CFString, &subrole) {
    case .success:
      guard let name = subrole as? String, !name.localizedCaseInsensitiveContains("secure"),
        !name.localizedCaseInsensitiveContains("password") else { return .secure }
    case .attributeUnsupported, .noValue: break
    default: return .unavailable
    }
    guard isEnabled(field, role: role) else { return .noCaret }
    // Chromium contenteditable can advertise AXSelectedText while ignoring writes.
    if chat && role == "AXTextArea" { return nil }
    guard AXNode(field).isSettable(kAXSelectedTextAttribute) else { return .noCaret }
    return nil
  }

  struct Target {
    fileprivate let app: NSRunningApplication
    fileprivate let root: AXUIElement
    fileprivate let field: AXUIElement
    fileprivate let start: Int
    fileprivate let chat: Bool
  }

  static func chatEditor(_ id: String) -> Bool {
    ["com.openai.chat", "com.openai.codex"].contains(id.lowercased())
  }

  /// Web composers that ignore AX text writes: dictation types them key by
  /// key, as for the chat editors, so the app registers the text and Return
  /// sends it. Claude desktop is Electron. Dictation only: Live's
  /// conversation drafting still covers `chatEditor` alone.
  static func typedEditor(_ id: String) -> Bool {
    chatEditor(id) || id.lowercased() == "com.anthropic.claudefordesktop"
  }

  private static func active(_ app: NSRunningApplication) -> Bool {
    !Task.isCancelled && !app.isTerminated && app.isActive &&
      NSWorkspace.shared.frontmostApplication == app && !IsSecureEventInputEnabled()
  }

  private static func current(_ target: Target) -> Bool {
    guard active(target.app),
      let field = focused(target.root, pid: target.app.processIdentifier),
      CFEqual(field, target.field), validate(field, chat: target.chat) == nil
    else { return false }
    return active(target.app)
  }

  // ReturnKey alone supplies a submission target. An ordinary AX insert needs no event access.
  static func capture(_ app: NSRunningApplication) -> Target? {
    guard let id = app.bundleIdentifier, ReturnKey.supports(id), CGPreflightPostEventAccess() else { return nil }
    return captureForInsertion(app)
  }

  private static func focusedEditor(in app: NSRunningApplication) -> (AXUIElement, AXUIElement)? {
    let root = AXUIElementCreateApplication(app.processIdentifier)
    AXUIElementSetMessagingTimeout(root, 0.25)
    guard let field = focused(root, pid: app.processIdentifier) else { return nil }
    AXUIElementSetMessagingTimeout(field, 0.25)
    return (root, field)
  }

  /// Whether the app reports a focused text control, asked off the main thread
  /// with a short timeout. A hint only: capture still verifies the field.
  nonisolated static func editorAnswers(pid: pid_t) async -> Bool {
    await Task.detached(priority: .userInitiated) {
      let root = AXUIElementCreateApplication(pid)
      AXUIElementSetMessagingTimeout(root, 0.05)
      var value: CFTypeRef?
      guard AXUIElementCopyAttributeValue(root, kAXFocusedUIElementAttribute as CFString, &value) == .success,
        let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return false }
      let field = value as! AXUIElement
      AXUIElementSetMessagingTimeout(field, 0.05)
      var role: CFTypeRef?
      guard AXUIElementCopyAttributeValue(field, kAXRoleAttribute as CFString, &role) == .success,
        let role = role as? String else { return false }
      return ["AXTextField", "AXTextArea", "AXComboBox"].contains(role)
    }.value
  }

  static func captureForInsertion(_ app: NSRunningApplication) -> Target? {
    guard AXIsProcessTrusted(), active(app), app != .current, let id = app.bundleIdentifier,
      !terminal(id) else { return nil }
    guard let (root, field) = focusedEditor(in: app) else { return nil }
    let chat = typedEditor(id)
    guard validate(field, chat: chat) == nil, let start = caret(field) else { return nil }
    return Target(app: app, root: root, field: field, start: start, chat: chat)
  }

  // A field pin and permission to submit are distinct. Only Live can use the boundField path.
  enum Request<Field> {
    case insert(Field), submit(Field)

    var field: Field {
      switch self { case .insert(let field), .submit(let field): return field }
    }
    var submits: Bool {
      if case .submit = self { return true }
      return false
    }

    static func resolve(insert: Field?, submit: Field?) -> Self? {
      if let submit { return .submit(submit) }
      return insert.map { .insert($0) }
    }
  }

  static func deliver(_ text: String, to app: NSRunningApplication, request: Request<Target>? = nil,
                      boundField: AXUIElement? = nil, insertionCaret: Int? = nil,
                      emptyLineMarker: String? = nil, permit: () -> Bool = { true }) async -> Insertion.Outcome {
    guard !text.isEmpty, AXIsProcessTrusted(), let id = app.bundleIdentifier,
      !terminal(id), app != .current else { return .unavailable }
    guard !IsSecureEventInputEnabled() else { return .secure }
    guard active(app) else { return .focusChanged }
    let target: Target
    if let request {
      guard boundField == nil, request.field.app == app else { return .focusChanged }
      target = request.field
    } else {
      guard boundField != nil, let (root, field) = focusedEditor(in: app) else { return .noCaret }
      let chat = chatEditor(id)
      if let blocked = validate(field, chat: chat) { return blocked }
      guard let start = caret(field) else { return .noCaret }
      target = Target(app: app, root: root, field: field, start: start, chat: chat)
    }

    guard permit(), current(target), caret(target.field) == target.start else { return .focusChanged }
    if let boundField {
      // An approved conversation starts in an empty field. Do not append to a
      // draft created after the driver verified the scene, even at caret zero.
      guard CFEqual(target.field, boundField) else { return .focusChanged }
      if let insertionCaret {
        // Explicit Live insert at the user's cursor. This route never submits.
        guard insertionCaret >= 0, target.start == insertionCaret else { return .focusChanged }
      } else {
        guard target.start == 0, let before = LiveWindowReader.value(AXNode(boundField)) else { return .focusChanged }
        if let marker = emptyLineMarker {
          guard target.chat, LiveConversationScene.presentationOnly(marker), before == marker,
                caret(boundField) == 0 else { return .focusChanged }
        } else if !before.isEmpty { return .focusChanged }
      }
    } else if insertionCaret != nil { return .focusChanged }
    let count = text.utf16.count
    guard target.start <= Int.max - count else { return .noCaret }
    let end = target.start + count
    if target.chat {
      guard CGPreflightPostEventAccess(), let source = CGEventSource(stateID: .privateState) else { return .unavailable }
      InjectedInput.shared.begin()
      defer { InjectedInput.shared.end() }
      // Reject controls and malformed joins before the first event. Keep the
      // original transcript intact for explicit recovery, never simulate Return.
      guard text.allSatisfy(printableWebKey) else { return .unavailable }
      var expected = target.start
      var prefix = ""
      for batch in batches(text) {
        let limit = ContinuousClock.now + .milliseconds(1400)
        guard permit(), chatInputFree, current(target), caret(target.field) == expected else {
          return expected == target.start ? .focusChanged : .uncertain
        }
        for key in chatKeys(batch) {
          let prior = expected
          let preflight = min(limit, ContinuousClock.now + .milliseconds(500))
          let failure = postIfCurrent(key, previouslySent: prior != target.start, expected: prior,
            position: { caret(target.field) }, focused: {
              guard let field = focused(target.root, pid: app.processIdentifier) else { return false }
              return CFEqual(field, target.field)
            }, permitted: {
              permit() && active(app) && AXIsProcessTrusted() && CGPreflightPostEventAccess()
                && chatInputFree && ContinuousClock.now < preflight
            }, send: { post(source, to: app.processIdentifier, text: String($0)) })
          if let failure { return failure }
          expected += String(key).utf16.count
          guard await confirmedKey(prior: prior, end: expected, limit: limit, read: {
            guard permit(), current(target) else { return nil }
            return caret(target.field)
          }, allowed: { permit() && active(app) && chatInputFree }) else { return .uncertain }
        }
        if boundField != nil { await Task.yield() }
        prefix.append(batch)
        guard permit(), current(target), ContinuousClock.now < limit,
          matches(prefix, in: target, permit: permit), current(target), caret(target.field) == expected,
          permit(), active(app), chatInputFree, ContinuousClock.now < limit else { return .uncertain }
      }
    } else {
      guard permit(), current(target), caret(target.field) == target.start,
            let field = focused(target.root, pid: app.processIdentifier), CFEqual(field, target.field),
            permit(), active(app), AXIsProcessTrusted() else { return .focusChanged }
      guard AXNode(target.field).set(kAXSelectedTextAttribute, text as CFString),
        await confirmed(target, end: end, permit: permit) else { return .uncertain }
    }

    if request?.submits == true, UserDefaults.standard.bool(forKey: ReturnKey.setting) {
      guard permit(), current(target), matches(text, in: target, permit: permit), caret(target.field) == end,
        current(target), permit() else { return .uncertain }
      guard CGPreflightPostEventAccess(), let source = CGEventSource(stateID: .privateState),
        UserDefaults.standard.bool(forKey: ReturnKey.setting), permit(), active(app), !target.chat || chatInputFree
      else {
        Diagnostics.shared.event("Direct Return withheld", "Field, content or permission changed", suspected: true)
        return .inserted
      }
      InjectedInput.shared.begin()
      defer { InjectedInput.shared.end() }
      let sent = post(source, to: app.processIdentifier, text: nil)
      Diagnostics.shared.event(sent ? "Direct Return posted" : "Direct Return unavailable",
        "Verified editor and inserted text", suspected: !sent)
    }
    return .inserted
  }

  private static func exactDraft(_ expected: String, value: String?, end: Int?) -> Bool {
    !expected.isEmpty && expected.utf16.count <= 6000 && end == expected.utf16.count &&
      value?.utf16.elementsEqual(expected.utf16) == true &&
      !expected.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) ||
        CharacterSet.newlines.contains($0) }
  }

  static func confirmsLiveDraft(_ exact: String, field: AXUIElement) -> Bool {
    exactDraft(exact, value: LiveWindowReader.value(AXNode(field)), end: caret(field))
  }

  /// Only for an explicitly authorized Live submission to a verified Send
  /// control without AXPress. Does not type, clear or select any text.
  static func submitChatReturn(_ exact: String, to app: NSRunningApplication, window: AXUIElement,
                               field: AXUIElement, authorized: () -> Bool) throws {
    typealias Failure = LiveInteractionFailure
    guard authorized(), AXIsProcessTrusted(), active(app), app != .current, app.processIdentifier > 0,
          let id = app.bundleIdentifier, chatEditor(id), CGPreflightPostEventAccess(),
          let source = CGEventSource(stateID: .privateState) else { throw Failure.unauthorized }
    let root = AXUIElementCreateApplication(app.processIdentifier)
    AXUIElementSetMessagingTimeout(root, 0.12)
    let input = AXNode(field)
    guard input.role == "AXTextArea", !input.isSecure, validate(field, chat: true) == nil,
          let focus = focused(root, pid: app.processIdentifier), CFEqual(focus, field)
      else { throw Failure.editorFocus }
    guard confirmsLiveDraft(exact, field: field)
      else { throw Failure.editorChanged }
    guard let currentWindow = AXNode(root).attr(kAXFocusedWindowAttribute), CFEqual(currentWindow, window),
          let currentField = focused(root, pid: app.processIdentifier), CFEqual(currentField, field)
      else { throw Failure.lostFocus }
    guard authorized(), active(app), NSEvent.pressedMouseButtons == 0,
          NSEvent.modifierFlags.intersection(.deviceIndependentFlagsMask).isEmpty
      else { throw Failure.unauthorized }
    InjectedInput.shared.begin()
    defer { InjectedInput.shared.end() }
    guard post(source, to: app.processIdentifier, text: nil) else { throw Failure.delivery }
  }

  // Chromium can truncate multi-character events. A valid joined emoji
  // must travel together, never as an invisible joiner event on its own.
  nonisolated static func chatKeys(_ text: String) -> [Character] {
    guard text.unicodeScalars.contains("\u{200D}") else { return text.unicodeScalars.map(Character.init) }
    return text.flatMap { glyph in
      glyph.unicodeScalars.contains("\u{200D}") ? [glyph] : glyph.unicodeScalars.map(Character.init)
    }
  }

  private static func postIfCurrent(_ key: Character, previouslySent: Bool, expected: Int,
      position: () -> Int?, focused: () -> Bool, permitted: () -> Bool,
      send: (Character) -> Bool) -> Insertion.Outcome? {
    guard position() == expected, focused(), permitted() else {
      return previouslySent ? .uncertain : .focusChanged
    }
    return send(key) ? nil : .uncertain
  }

  private static func batches(_ text: String) -> [String] {
    var result: [String] = [], batch = ""
    for character in text {
      let glyph = String(character)
      if !batch.isEmpty && batch.utf16.count + glyph.utf16.count > 24 {
        result.append(batch)
        batch = ""
      }
      if glyph.utf16.count <= 24 {
        batch.append(character)
      } else {
        // An unbounded combining sequence cannot fit in one batch. Never split a surrogate pair.
        for scalar in glyph.unicodeScalars {
          if batch.utf16.count + (scalar.value > 0xFFFF ? 2 : 1) > 24 {
            result.append(batch)
            batch = ""
          }
          batch.unicodeScalars.append(scalar)
        }
      }
    }
    if !batch.isEmpty { result.append(batch) }
    return result
  }

  static var chatInputFree: Bool {
    NSEvent.pressedMouseButtons == 0 &&
      NSEvent.modifierFlags.intersection([.command, .control, .option, .shift, .function]).isEmpty
  }

  // Use absolute probe times so slow AX reads don't accumulate extra sleeps.
  // A late success does not restore ownership after the batch budget expires.
  private static func confirmedKey(
    prior: Int, end: Int, limit: ContinuousClock.Instant,
    now: () -> ContinuousClock.Instant = { .now },
    sleep: @MainActor (ContinuousClock.Instant) async throws -> Void = {
      try await Task.sleep(until: $0, clock: .continuous)
    }, read: () -> Int?, allowed: () -> Bool
  ) async -> Bool {
    let start = now()
    let deadline = min(limit, start + .milliseconds(500))
    for us in [0, 500, 2000, 4000, 8000, 24000, 40000, 56000, 120000, 248000, 440000] {
      let wake = start + .microseconds(us)
      if wake >= deadline || Task.isCancelled { return false }
      if us > 0 {
        if wake <= now() { continue }
        do { try await sleep(wake) } catch { return false }
      }
      guard !Task.isCancelled, now() < deadline, allowed(), let position = read(),
        position == prior || position == end, !Task.isCancelled, allowed(), now() < deadline else { return false }
      if position == end { return true }
    }
    return false
  }

  private static func confirmed(_ target: Target, end: Int, permit: () -> Bool) async -> Bool {
    for delay in [0, 8, 16, 32, 64, 128, 192] {
      if delay > 0 { try? await Task.sleep(for: .milliseconds(delay)) }
      guard permit(), current(target) else { return false }
      if let position = caret(target.field) {
        if position == end { return permit() && active(target.app) }
        if position > end { return false }
      }
    }
    return false
  }

  // Verify only the newly inserted range, never log the editor's contents.
  private static func matches(_ text: String, in target: Target, permit: () -> Bool) -> Bool {
    let length = text.utf16.count
    if let actual = AXNode(target.field).textSpan(at: target.start, length: length) {
      return actual.utf16.elementsEqual(text.utf16)
    }
    // Electron can provide AXValue but omit AXStringForRange.
    guard permit(), current(target), caret(target.field) == target.start + length,
      permit(), let value = AXNode(target.field).attr(kAXValueAttribute) as? NSString else { return false }
    return contains(text, at: target.start, in: value)
  }

  private static func contains(_ text: String, at index: Int, in value: NSString) -> Bool {
    let length = text.utf16.count
    return index >= 0 && index <= value.length && length <= value.length - index &&
      value.substring(with: NSRange(location: index, length: length)).utf16.elementsEqual(text.utf16)
  }

  // Joiners are formatting controls. Permit one only inside a single,
  // bounded emoji grapheme whose individual components are pictographs.
  nonisolated static func printableWebKey(_ key: Character) -> Bool {
    let scalars = key.unicodeScalars
    if !scalars.contains("\u{200D}") {
      return !scalars.contains { CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) }
    }
    guard String(key).utf16.count <= 20 else { return false }
    return scalars.split(separator: "\u{200D}", omittingEmptySubsequences: false).allSatisfy { part in
      guard let base = part.first, !base.isASCII, base.properties.isEmoji, !base.properties.isEmojiModifier
      else { return false }
      let suffix = part.dropFirst()
      return suffix.isEmpty || (suffix.count == 1 &&
        (suffix.first == "\u{FE0F}" || suffix.first?.properties.isEmojiModifier == true))
    }
  }

  /// A web key must be printable. It can never represent a shortcut or Return.
  static func postPrintable(_ key: Character, from source: CGEventSource, to pid: pid_t) -> Bool {
    guard pid > 0, printableWebKey(key) else { return false }
    return post(source, to: pid, text: String(key))
  }

  private static func post(_ source: CGEventSource, to pid: pid_t, text: String?) -> Bool {
    guard let events = keyPair(source, text: text) else { return false }
    for event in events { event.postToPid(pid) }
    return true
  }

  private static func keyPair(_ source: CGEventSource, text: String?) -> [CGEvent]? {
    let code = text == nil ? CGKeyCode(kVK_Return) : 0
    guard let down = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true),
      let up = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false) else { return nil }
    let units = text.map { Array($0.utf16) }
    for event in [down, up] {
      event.flags = []
      event.setIntegerValueField(.eventSourceUserData, value: Freefall.eventTag)
      units?.withUnsafeBufferPointer {
        event.keyboardSetUnicodeString(stringLength: $0.count, unicodeString: $0.baseAddress)
      }
    }
    return [down, up]
  }

  static func checkKeyConfirmations() async {
    let start = ContinuousClock.now
    // A correct answer arriving as the clock expires or input changes cannot renew ownership.
    for budget in [25, 500, 1400] {
      let deadline = start + .milliseconds(min(500, budget))
      for delta in -1...1 {
        for held in [true, false] {
          var now = start, free = true
          let accepted = await confirmedKey(prior: 1, end: 3, limit: start + .milliseconds(budget),
            now: { now }, sleep: { _ in preconditionFailure("Must stop after a terminal read") },
            read: { now = deadline + .microseconds(delta); free = !held; return 3 },
            allowed: { free })
          precondition(accepted == (delta < 0 && !held))
        }
      }
    }
    // A renderer responding at 40 ms per key fits the batch, including 3 ms timer jitter.
    let limit = start + .milliseconds(1400)
    var now = start
    for i in 0..<24 {
      let ready = now + .milliseconds(40)
      let accepted = await confirmedKey(prior: i, end: i + 1, limit: limit,
        now: { now }, sleep: { now = $0 + .milliseconds(3) },
        read: { now >= ready ? i + 1 : i }, allowed: { true })
      precondition(accepted && now >= ready && now < limit)
    }
    print("18 key ownership boundaries and 24 delayed acknowledgements passed")
  }

  private static func checkFieldBinding() {
    for pin: Int? in [nil, 1] {
      for submit: Int? in [nil, 2] {
        let request = Request<Int>.resolve(insert: pin, submit: submit)
        precondition(request?.field == (submit ?? pin))
        precondition((request?.submits == true) == (submit != nil))
      }
    }
    var escaped = 0, oversized = 0
    for text in ["ab", "🌍e\u{301}👩🏾‍💻", String(repeating: "a", count: 23) + "🌍",
                 "x" + String(repeating: "\u{301}", count: 100)] {
      let parts = batches(text)
      precondition(parts.joined().utf16.elementsEqual(text.utf16))
      oversized += parts.filter { $0.utf16.count > 24 }.count
      for part in parts {
        let keys = chatKeys(part)
        precondition(String(keys).utf16.elementsEqual(part.utf16) && !keys.contains("\u{200D}"))
        for prior in [false, true] {
          for drift in 0...keys.count {
            for change in 0...2 {
              var written: [Character] = []
              var failure: Insertion.Outcome?
              for key in keys {
                let here = written.count
                failure = postIfCurrent(key, previouslySent: prior || here > 0, expected: here,
                  position: { change == 0 && here == drift ? 99 : here },
                  focused: { change != 1 || here < drift }, permitted: { change != 2 || here < drift },
                  send: { written.append($0); return true })
                if failure != nil { break }
              }
              let expected: Insertion.Outcome? = drift == keys.count ? nil :
                (prior || drift > 0 ? .uncertain : .focusChanged)
              if failure != expected || !written.elementsEqual(keys.prefix(drift)) { escaped += 1 }
            }
          }
        }
      }
    }
    precondition(chatKeys("👩🏽‍💻👨‍👩‍👧‍👦") == ["👩🏽‍💻", "👨‍👩‍👧‍👦"])
    for raw in ["a\nb", "a\rb", "a\u{1b}b", "a\u{200d}b"] { precondition(!raw.allSatisfy(printableWebKey)) }
    let wrongEcho = contains("\u{212B}", at: 0, in: "\u{00C5}")
    precondition(escaped == 0 && oversized == 0 && !wrongEcho,
      "Direct field failures: \(escaped) stale prefixes, \(oversized) oversized batches, wrong echo \(wrongEcho)")
  }

  static func check() {
    checkFieldBinding()
    precondition(terminal("com.apple.Terminal") && terminal("com.googlecode.iterm2"))
    precondition(!terminal("com.apple.TextEdit"))
    precondition(chatEditor("com.openai.codex") && chatEditor("com.openai.chat"))
    precondition(!chatEditor("com.openai.chat.other"))
    precondition(typedEditor("com.anthropic.claudefordesktop") && typedEditor("com.openai.chat"))
    precondition(!chatEditor("com.anthropic.claudefordesktop") && !typedEditor("com.anthropic.claude.other"))
    precondition(exactDraft("A🌍", value: "A🌍", end: 3))
    precondition(!exactDraft("A🌍", value: "A🌍", end: 2))
    precondition(!exactDraft("A", value: "A", end: nil))
    precondition(!exactDraft("A", value: "A\n", end: 1))
    precondition(!exactDraft("A\n", value: "A\n", end: 2))
    precondition(!exactDraft("é", value: "e\u{301}", end: 1))
    precondition(!exactDraft("", value: "", end: 0))
    let sample = String(repeating: "🌍 é 👩🏾‍💻 hello world!", count: 45)
    let pieces = batches(sample)
    precondition(pieces.count > 20 && pieces.joined().utf16.elementsEqual(sample.utf16))
    precondition(pieces.flatMap { Array($0) } == Array(sample))
    precondition(contains("🌍a", at: 2, in: "😃🌍ab"))
    precondition(!contains("🌍a", at: 1, in: "😃🌍ab"))
    precondition(!contains("xyz", at: 1, in: "ab"))
    precondition(!contains("xy", at: 1, in: "abc"))
    precondition(!contains("x", at: Int.max, in: "abc"))
    let source = CGEventSource(stateID: .privateState)!
    for character in ["b", "Ω", "🌍", " ", "漢", "é", "👩🏽‍💻", "👨‍👩‍👧‍👦", "👩🏾‍❤️‍💋‍👨🏼"] {
      let events = keyPair(source, text: character)!
      precondition(events.map(\.type) == [.keyDown, .keyUp])
      for event in events {
        var units = [UniChar](repeating: 0, count: 20)
        var length = 0
        event.keyboardGetUnicodeString(maxStringLength: units.count, actualStringLength: &length, unicodeString: &units)
        precondition(units.prefix(length).elementsEqual(character.utf16))
        precondition(event.getIntegerValueField(.keyboardEventKeycode) != kVK_Return)
        precondition(event.flags.isEmpty && InjectedInput.isOurs(event))
      }
    }
    precondition(keyPair(source, text: nil)!.allSatisfy {
      $0.getIntegerValueField(.keyboardEventKeycode) == kVK_Return
    })
    print("Direct editor routing, verified text, Unicode events and batching passed")
  }
}


#if DEBUG
extension DirectInsertion {
  /// Read-only validation on a fresh, empty test editor. Never request text,
  /// window titles, clipboard contents or a permission prompt. No input events.
  static func probeEditor(_ args: [String]) -> Int32 {
    let trusted = AXIsProcessTrusted()
    if args == ["trust"] {
      print("AX trusted=\(trusted) postAccess=\(CGPreflightPostEventAccess())")
      return trusted ? 0 : 77
    }
    guard args.count == 1, let id = args.first,
          id == "com.apple.TextEdit" || chatEditor(id) else { return 64 }
    let marker = "Sidekick fixture 7409"
    guard LiveRouter.route("Type “\(marker)”") == .actions([.insert(marker)]) else { return 70 }
    guard let app = NSWorkspace.shared.frontmostApplication, app.bundleIdentifier == id,
          active(app) else { print("BLOCKED target not foreground or secure input"); return 69 }
    print("Synthetic route=insert foreground=\(id)")
    guard trusted else { print("BLOCKED Accessibility unavailable"); return 77 }
    guard let target = capture(app), target.start == 0,
          AXNode(target.field).attr(kAXRoleAttribute) as? String == kAXTextAreaRole,
          (AXNode(target.field).attr(kAXNumberOfCharactersAttribute) as? NSNumber)?.intValue == 0,
          current(target), caret(target.field) == 0
    else { print("BLOCKED cannot verify empty focused editor"); return 65 }
    print("PASS stable empty text area, no text read or written")
    return 0
  }
}
#endif
