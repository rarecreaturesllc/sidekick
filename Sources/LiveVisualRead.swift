import AppKit
import Carbon.HIToolbox
import Vision
import UniformTypeIdentifiers

/// Read-only shortcuts for a single, already authorized and masked observation.
/// No OCR results enter a prompt, an action, or the diagnostic log here.
enum LiveVisualRead {
  struct Result: Sendable {
    var answer: String?
    var detail: Data?
  }

  enum Intent: Equatable {
    case app, button, text, model
  }

  static func normalized(_ question: String) -> String {
    let edges = CharacterSet(charactersIn: ".!?, ")
    var text = question.lowercased().replacingOccurrences(of: "’", with: "'")
      .split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
      .trimmingCharacters(in: edges)
    while let prefix = ["please", "can you", "could you"].first(where: { text.hasPrefix($0 + " ") || text.hasPrefix($0 + ", ") }) {
      text = text.dropFirst(prefix.count).trimmingCharacters(in: edges)
    }
    if text.hasSuffix(" please") { text = text.dropLast(7).trimmingCharacters(in: edges) }
    return text
  }

  static func intent(_ question: String) -> Intent {
    switch question {
    case "what app am i using", "what application am i using", "which app am i in",
         "what app am i in", "what app is in front", "what app is active", "what app is this":
      return .app
    case "what does the focused button say", "which button is focused", "what button is focused",
         "read the focused button", "what does this button say":
      return .button
    case "read the screen", "read my screen", "read the text", "read this text", "read the visible text",
         "read the text on my screen", "read the text on the screen", "read this window",
         "read the text in this window", "transcribe this screen", "transcribe this text",
         "what text is on my screen", "what text is visible":
      return .text
    default: return .model
    }
  }

  /// Select a single named region of the current masked frame. Never capture
  /// again or consult a prior frame. Ambiguous comparisons need the full view.
  private struct Region {
    let prefix: String
    let position: String
    let ofWindow: Bool

    static func parse(_ question: String) -> Region? {
      let text = question.replacingOccurrences(of: "-", with: " ")
      guard let match = text.range(
        of: #"\b(?:(?:top|upper|lower|bottom) (?:left|right)(?: corner)?|(?:top|bottom|left|right) (?:half|side|third|edge)|(?:top|bottom) bar|(?:left|right) sidebar|(?:center|centre|middle)(?: third)?)(?: of (?:my |the |this )?(?:screen|display|window))?$"#,
        options: .regularExpression) else { return nil }
      let prefix = String(text[..<match.lowerBound]).trimmingCharacters(in: .whitespaces)
      guard prefix.range(of: #"\b(?:compare|between|and|or|versus|whole|entire|all|both|other|outside|except|how|to|into|not|without|besides|than|move|put|snap|drag|resize|upper|lower|top|bottom|left|right|center|centre|middle)\b"#,
                         options: .regularExpression) == nil else { return nil }
      let place = String(text[match]).components(separatedBy: " of ")
      let position = place[0]
      // A bare "center" in a name such as Notification Center is not a region.
      if ["center", "centre", "middle"].contains(position),
         !["in the", "at the", "on the", "read the"].contains(where: { prefix == $0 || prefix.hasSuffix(" " + $0) }) {
        return nil
      }
      return Region(prefix: prefix, position: position, ofWindow: place.count > 1 && place[1].hasSuffix("window"))
    }

    var wantsText: Bool {
      prefix.range(of: #"^read(?: the)?(?: text (?:at|in|on|from)(?: the)?)?$"#,
                   options: .regularExpression) != nil
    }

    func rect(width: Int, height: Int) -> CGRect? {
      guard (320...25_000).contains(width), (200...25_000).contains(height),
            width * height <= 25_000_000 else { return nil }
      let words = position.split(separator: " ")
      let left = words.contains("left"), right = words.contains("right")
      let top = words.contains("top") || words.contains("upper")
      let bottom = words.contains("lower") || words.contains("bottom")
      let w: Int, h: Int
      if (left || right) && (top || bottom) {
        // Include a margin past the midpoint for controls spanning a quadrant.
        w = (width * 3 + 4) / 5
        h = (height * 3 + 4) / 5
      } else {
        let divisor = words.contains("third") || words.contains("sidebar") ? 3 :
          words.contains("edge") || words.contains("bar") ? 5 : 2
        w = top || bottom ? width : (width + divisor - 1) / divisor
        h = left || right ? height : (height + divisor - 1) / divisor
      }
      return CGRect(x: left ? 0 : right ? width - w : (width - w) / 2,
                    y: top ? 0 : bottom ? height - h : (height - h) / 2, width: w, height: h)
    }
  }

  static func region(_ question: String, width: Int, height: Int) -> CGRect? {
    Region.parse(question)?.rect(width: width, height: height)
  }

  /// The caller supplies a verified front-app identity for the current
  /// observation only. Never search arbitrary controls or read a field value.
  private static func focusedAnswer(_ intent: Intent, pid: pid_t) -> String? {
    guard pid > 0, pid != getpid(), !IsSecureEventInputEnabled(),
          let app = NSRunningApplication(processIdentifier: pid), app.isActive, !app.isTerminated,
          let bundle = app.bundleIdentifier, !LiveAppCatalog.protectedApps.contains(bundle) else { return nil }
    if intent == .app { return app.localizedName }
    guard intent == .button, AXIsProcessTrusted() else { return nil }
    let root = AXUIElementCreateApplication(pid)
    func focus() -> AXUIElement? {
      var value: CFTypeRef?
      guard AXUIElementCopyAttributeValue(root, kAXFocusedUIElementAttribute as CFString, &value) == .success,
            let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
      return (value as! AXUIElement)
    }
    var owner: pid_t = 0
    var values: CFArray?
    let names = [kAXRoleAttribute, kAXFocusedAttribute, kAXTitleAttribute] as CFArray
    guard AXUIElementSetMessagingTimeout(root, 0.05) == .success, let button = focus(),
          AXUIElementGetPid(button, &owner) == .success, owner == pid,
          AXUIElementSetMessagingTimeout(button, 0.05) == .success,
          AXUIElementCopyMultipleAttributeValues(button, names, [], &values) == .success,
          let attributes = values as? [Any], attributes.count == 3,
          attributes[0] as? String == kAXButtonRole, attributes[1] as? Bool == true,
          let title = attributes[2] as? String, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
          title.utf8.count <= 256, let current = focus(), CFEqual(current, button),
          app.isActive, !app.isTerminated, !IsSecureEventInputEnabled() else { return nil }
    return "Focused button “\(title)”"
  }

  /// The front window of `pid` in the pixels of an image that shows `area`
  /// (global points, top-left origin).
  private static func frontWindow(_ pid: pid_t, in area: CGRect, width: Int, height: Int) -> CGRect? {
    let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
    guard let window = list?.first(where: {
      $0[kCGWindowOwnerPID as String] as? pid_t == pid && $0[kCGWindowLayer as String] as? Int == 0
    }), let bounds = window[kCGWindowBounds as String] as? NSDictionary,
      let frame = CGRect(dictionaryRepresentation: bounds) else { return nil }
    return pixels(frame, in: area, width: width, height: height)
  }

  static func pixels(_ frame: CGRect, in area: CGRect, width: Int, height: Int) -> CGRect? {
    let shown = frame.intersection(area)
    guard area.width > 0, area.height > 0, shown.width >= 32, shown.height >= 32 else { return nil }
    let x = CGFloat(width) / area.width, y = CGFloat(height) / area.height
    return CGRect(x: (shown.minX - area.minX) * x, y: (shown.minY - area.minY) * y,
                  width: shown.width * x, height: shown.height * y).integral
      .intersection(CGRect(x: 0, y: 0, width: width, height: height))
  }

  struct Line: Sendable { let string: String; let confidence: Float }

  /// The first accurate read of a process can wait many seconds for macOS to
  /// load its model. One at a time: a stalled read never piles up more.
  private static let accurateQueue = DispatchQueue(label: "Sidekick.LiveVisualRead", qos: .userInitiated)
  /// How long a question waits for the accurate read. Checks raise it.
  nonisolated(unsafe) static var patience = 1.2

  private static let warming = Task.detached(priority: .utility) {
    await withCheckedContinuation { done in
      accurateQueue.async {
        // Generated text, never a capture: recognition loads only for text.
        if let canvas = CGContext(data: nil, width: 480, height: 120, bitsPerComponent: 8, bytesPerRow: 0,
             space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) {
          canvas.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
          canvas.fill(CGRect(x: 0, y: 0, width: 480, height: 120))
          canvas.textPosition = CGPoint(x: 40, y: 40)
          CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: "Ready 123",
            attributes: [.font: NSFont.systemFont(ofSize: 48)])), canvas)
          if let image = canvas.makeImage() { _ = lines(image, .accurate) }
        }
        done.resume()
      }
    }
  }

  /// Loads the accurate reader once per process, off the main thread.
  static func warm() async { await warming.value }

  /// The accurate reading, or the fast one when that is late or empty. The
  /// fast read starts halfway through the wait. Neither: nothing.
  static func recognize(within limit: Double, accurate: @escaping @Sendable () -> [Line],
                        fast: @escaping @Sendable () -> [Line]) -> (lines: [Line], quick: Bool) {
    final class Found: @unchecked Sendable {
      let lock = NSCondition()
      var accurate: [Line]?, fast: [Line]?, closed = false
      func wait(until end: Date, _ ready: () -> Bool) { while !ready(), lock.wait(until: end) {} }
    }
    let found = Found(), start = Date()
    accurateQueue.async {
      guard found.lock.withLock({ !found.closed }) else { return }
      let lines = accurate()
      found.lock.withLock { found.accurate = lines; found.lock.broadcast() }
    }
    return found.lock.withLock {
      found.wait(until: start + limit / 2) { found.accurate != nil }
      if let lines = found.accurate, !lines.isEmpty { return (lines, false) }
      DispatchQueue.global(qos: .userInitiated).async {
        let lines = fast()
        found.lock.withLock { found.fast = lines; found.lock.broadcast() }
      }
      let usable = { found.accurate?.isEmpty == false }
      found.wait(until: start + limit) { usable() || (found.accurate != nil && found.fast != nil) }
      if !usable() { found.wait(until: start + limit * 2) { usable() || found.fast != nil } }
      found.closed = true
      if usable(), let lines = found.accurate { return (lines, false) }
      return (found.fast ?? [], true)
    }
  }

  private static func lines(_ image: CGImage, _ level: VNRequestTextRecognitionLevel) -> [Line] {
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = level
    request.usesLanguageCorrection = false
    do { try VNImageRequestHandler(cgImage: image).perform([request]) } catch { return [] }
    return (request.results ?? []).compactMap { $0.topCandidates(1).first }
      .map { Line(string: $0.string, confidence: $0.confidence) }
  }

  private static func read(_ image: CGImage) -> String? {
    // The fast level swaps look-alikes (0 and O) at full confidence. The
    // accurate level can find nothing on some dense pages.
    let (found, quick) = recognize(within: patience, accurate: { lines(image, .accurate) }, fast: { lines(image, .fast) })
    // An icon misread as a letter must not discard a screen of clear text.
    let clear = found.filter { $0.confidence >= 0.5 }.map(\.string)
    let unclear = found.count - clear.count
    guard !clear.isEmpty, unclear * 4 <= found.count else { return nil }
    var answer = "", used = 0
    for line in clear {
      if answer.count + line.count > 2000 { break }
      answer += (used == 0 ? "" : "\n") + line
      used += 1
    }
    guard !answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
    // Never pass a shortened reading off as everything on the screen.
    if used < clear.count { answer += "\n… and \(clear.count - used) more lines." }
    if found.contains(where: { $0.confidence < 0.5 && $0.string.count > 2 }) { answer += "\n(Some text was unclear.)" }
    if quick { answer += "\n(Quick read. Some characters may be wrong.)" }
    return answer
  }

  private static func process(_ question: String, image: Data, pid: pid_t?, area: CGRect?) -> Result {
    let kind = intent(question)
    if kind == .app || kind == .button {
      return Result(answer: pid.flatMap { focusedAnswer(kind, pid: $0) })
    }
    let region = kind == .text ? nil : Region.parse(question)
    guard kind == .text || region != nil,
          let source = CGImageSourceCreateWithData(image as CFData, nil),
          var frame = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return Result() }
    if region?.ofWindow ?? question.hasSuffix(" window") {
      if let pid, let area {
        guard let rect = frontWindow(pid, in: area, width: frame.width, height: frame.height),
              let window = frame.cropping(to: rect) else { return Result() }
        frame = window
      } else if region != nil { return Result() } // the display's corner is not the window's
    }
    if kind == .text { return Result(answer: read(frame)) }
    guard let region, let rect = region.rect(width: frame.width, height: frame.height),
          let crop = frame.cropping(to: rect) else { return Result() }
    if region.wantsText, let answer = read(crop) {
      return Result(answer: answer)
    }
    let bytes = NSMutableData()
    guard let output = CGImageDestinationCreateWithData(bytes, UTType.jpeg.identifier as CFString, 1, nil)
    else { return Result() }
    CGImageDestinationAddImage(output, crop, [kCGImageDestinationLossyCompressionQuality: 0.95] as CFDictionary)
    return Result(detail: CGImageDestinationFinalize(output) ? bytes as Data : nil)
  }

  /// `area`: the global rectangle, in points, that the image shows. With it a
  /// question about "this window" reads only the front window of `pid`.
  static func inspect(_ question: String, image: Data, pid: pid_t?, area: CGRect? = nil) async -> Result {
    guard !Task.isCancelled, !image.isEmpty, question.utf8.count <= 512 else { return Result() }
    let result = await Task.detached(priority: .userInitiated) {
      autoreleasepool { process(normalized(question), image: image, pid: pid, area: area) }
    }.value
    return Task.isCancelled ? Result() : result
  }
}
