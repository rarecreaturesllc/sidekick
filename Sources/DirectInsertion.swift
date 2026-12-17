import AppKit
import ApplicationServices
import Carbon.HIToolbox

import FreefallCore
import FreefallClient

/// Keep one delivery route per request. Never replay after an uncertain write.

@MainActor enum DirectInsertion {
  private static func terminal(_ id: String) -> Bool {
    let bundle = id.lowercased()
    return ["terminal", "iterm2", "ghostty", "alacritty", "wezterm", "warp-terminal",
            "net.kovidgoyal.kitty", "co.zeit.hyper", "termius", "tabby", "dev.warp"]
      .contains { bundle.contains($0) }
  }

  private static func attribute(_ field: AXUIElement, _ key: String) -> CFTypeRef? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(field, key as CFString, &value) == .success else { return nil }
    return value
  }

  private static func focused(_ root: AXUIElement, pid: pid_t) -> AXUIElement? {
    guard let value = attribute(root, kAXFocusedUIElementAttribute),
      CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
    let field = value as! AXUIElement
    var owner: pid_t = 0
    guard AXUIElementGetPid(field, &owner) == .success, owner == pid else { return nil }
    return field
  }

  private static func caret(_ field: AXUIElement) -> Int? {
    guard let value = attribute(field, kAXSelectedTextRangeAttribute),
      CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
    let range = value as! AXValue
    var selection = CFRange()
    guard AXValueGetType(range) == .cfRange, AXValueGetValue(range, .cfRange, &selection),
      selection.location >= 0, selection.location != NSNotFound, selection.length == 0 else { return nil }
    return selection.location
  }

  private static func validate(_ field: AXUIElement, chat: Bool) -> Insertion.Outcome? {
    guard let role = attribute(field, kAXRoleAttribute) as? String,
      ["AXTextField", "AXTextArea", "AXComboBox"].contains(role) else { return .noCaret }
    var subrole: CFTypeRef?
    switch AXUIElementCopyAttributeValue(field, kAXSubroleAttribute as CFString, &subrole) {
    case .success:
      guard let name = subrole as? String, !name.localizedCaseInsensitiveContains("secure"),
        !name.localizedCaseInsensitiveContains("password") else { return .secure }
    case .attributeUnsupported, .noValue: break
    default: return .unavailable
    }
    guard attribute(field, kAXEnabledAttribute) as? Bool == true else { return .noCaret }
    // Chromium contenteditable can advertise AXSelectedText while ignoring writes.
    if chat && role == "AXTextArea" { return nil }
    var writable = DarwinBoolean(false)
    guard AXUIElementIsAttributeSettable(field, kAXSelectedTextAttribute as CFString, &writable) == .success,
      writable.boolValue else { return .noCaret }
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

  // Capture the identity and empty selection of the original editor before decoding.
  static func capture(_ app: NSRunningApplication) -> Target? {
    guard AXIsProcessTrusted(), active(app), app != .current, let id = app.bundleIdentifier,
      !terminal(id), ReturnKey.supports(id), CGPreflightPostEventAccess() else { return nil }
    let root = AXUIElementCreateApplication(app.processIdentifier)
    AXUIElementSetMessagingTimeout(root, 0.25)
    guard let field = focused(root, pid: app.processIdentifier) else { return nil }
    AXUIElementSetMessagingTimeout(field, 0.25)
    let chat = chatEditor(id)
    guard validate(field, chat: chat) == nil, let start = caret(field) else { return nil }
    return Target(app: app, root: root, field: field, start: start, chat: chat)
  }

  static func deliver(_ text: String, to app: NSRunningApplication, submit: Target? = nil) async -> Insertion.Outcome {
    guard !text.isEmpty, AXIsProcessTrusted(), let id = app.bundleIdentifier,
      !terminal(id), app != .current else { return .unavailable }
    guard !IsSecureEventInputEnabled() else { return .secure }
    guard active(app) else { return .focusChanged }
    let target: Target
    if let submit {
      guard submit.app == app else { return .focusChanged }
      target = submit
    } else {
      let root = AXUIElementCreateApplication(app.processIdentifier)
      AXUIElementSetMessagingTimeout(root, 0.25)
      guard let field = focused(root, pid: app.processIdentifier) else { return .noCaret }
      AXUIElementSetMessagingTimeout(field, 0.25)
      let chat = chatEditor(id)
      if let blocked = validate(field, chat: chat) { return blocked }
      guard let start = caret(field) else { return .noCaret }
      target = Target(app: app, root: root, field: field, start: start, chat: chat)
    }

    guard current(target), caret(target.field) == target.start else { return .focusChanged }
    let count = text.utf16.count
    guard target.start <= Int.max - count else { return .noCaret }
    let end = target.start + count
    if target.chat {
      guard CGPreflightPostEventAccess(), let source = CGEventSource(stateID: .privateState) else { return .unavailable }
      InjectedInput.shared.begin()
      defer { InjectedInput.shared.end() }
      var expected = target.start
      for batch in batches(text) {
        guard current(target), caret(target.field) == expected else {
          return expected == target.start ? .focusChanged : .uncertain
        }
        // Chromium can truncate multi-character Unicode events. Use one scalar
        // per key and wait for each bounded batch to reach the expected caret.
        for scalar in batch.unicodeScalars {
          guard active(app), post(source, to: app.processIdentifier, text: String(scalar)) else { return .uncertain }
        }
        expected += batch.utf16.count
        guard await confirmed(target, end: expected) else { return .uncertain }
      }
    } else {
      guard active(app), AXUIElementSetAttributeValue(target.field, kAXSelectedTextAttribute as CFString,
        text as CFString) == .success, await confirmed(target, end: end) else { return .uncertain }
    }

    if submit != nil {
      guard UserDefaults.standard.bool(forKey: ReturnKey.setting), current(target),
        matches(text, in: target), caret(target.field) == end, current(target),
        CGPreflightPostEventAccess(), let source = CGEventSource(stateID: .privateState)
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

  private static func batches(_ text: String) -> [String] {
    var result: [String] = [], batch = ""
    for character in text {
      batch.append(character)
      if batch.utf16.count >= 24 { result.append(batch); batch = "" }
    }
    if !batch.isEmpty { result.append(batch) }
    return result
  }

  private static func confirmed(_ target: Target, end: Int) async -> Bool {
    for delay in [0, 8, 16, 32, 64, 128, 192] {
      if delay > 0 { try? await Task.sleep(for: .milliseconds(delay)) }
      guard current(target) else { return false }
      if let position = caret(target.field) {
        if position == end { return true }
        if position > end { return false }
      }
    }
    return false
  }

  // Verify only the newly inserted range, never log the editor's contents.
  private static func matches(_ text: String, in target: Target) -> Bool {
    var range = CFRange(location: target.start, length: text.utf16.count)
    var value: CFTypeRef?
    if let parameter = AXValueCreate(.cfRange, &range),
       AXUIElementCopyParameterizedAttributeValue(target.field, kAXStringForRangeParameterizedAttribute as CFString,
        parameter, &value) == .success, let actual = value as? String {
      return actual == text
    }
    // Electron can provide AXValue but omit AXStringForRange.
    guard let value = attribute(target.field, kAXValueAttribute) as? NSString else { return false }
    return contains(text, at: range.location, in: value)
  }

  private static func contains(_ text: String, at index: Int, in value: NSString) -> Bool {
    let length = text.utf16.count
    return index >= 0 && index <= value.length && length <= value.length - index &&
      value.substring(with: NSRange(location: index, length: length)) == text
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
    for event in [down, up] {
      event.flags = []
      event.setIntegerValueField(.eventSourceUserData, value: Freefall.eventTag)
      if let text {
        Array(text.utf16).withUnsafeBufferPointer {
          event.keyboardSetUnicodeString(stringLength: $0.count, unicodeString: $0.baseAddress)
        }
      }
    }
    return [down, up]
  }

  static func check() {
    precondition(terminal("com.apple.Terminal") && terminal("com.googlecode.iterm2"))
    precondition(!terminal("com.apple.TextEdit"))
    precondition(chatEditor("com.openai.codex") && chatEditor("com.openai.chat"))
    precondition(!chatEditor("com.openai.chat.other"))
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
    for character in ["b", "Ω", "🌍", " ", "漢", "é"] {
      let events = keyPair(source, text: character)!
      precondition(events.map(\.type) == [.keyDown, .keyUp])
      for event in events {
        var units = [UniChar](repeating: 0, count: 8)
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
