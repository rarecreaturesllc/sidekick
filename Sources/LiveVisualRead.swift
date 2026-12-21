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
    let text = question.lowercased().replacingOccurrences(of: "’", with: "'")
      .split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
      .trimmingCharacters(in: CharacterSet(charactersIn: ".!?"))
    for prefix in ["please ", "can you ", "could you "] where text.hasPrefix(prefix) {
      return String(text.dropFirst(prefix.count))
    }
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

    static func parse(_ question: String) -> Region? {
      let text = question.replacingOccurrences(of: "-", with: " ")
      guard let match = text.range(
        of: #"\b(?:(?:top|upper|lower|bottom) (?:left|right)(?: corner)?|(?:top|bottom|left|right) (?:half|side|third|edge)|(?:top|bottom) bar|(?:left|right) sidebar|(?:center|centre|middle)(?: third)?)(?: of (?:my |the |this )?(?:screen|display|window))?$"#,
        options: .regularExpression) else { return nil }
      let prefix = String(text[..<match.lowerBound]).trimmingCharacters(in: .whitespaces)
      guard prefix.range(of: #"\b(?:compare|between|and|or|versus|whole|entire|all|both|other|outside|except|upper|lower|top|bottom|left|right|center|centre|middle)\b"#,
                         options: .regularExpression) == nil else { return nil }
      let position = String(text[match]).components(separatedBy: " of ")[0]
      // A bare "center" in a name such as Notification Center is not a region.
      if ["center", "centre", "middle"].contains(position),
         !["in the", "at the", "on the", "read the"].contains(where: { prefix == $0 || prefix.hasSuffix(" " + $0) }) {
        return nil
      }
      return Region(prefix: prefix, position: position)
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

  private static func read(_ image: CGImage) -> String? {
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = .fast
    request.usesLanguageCorrection = false
    do { try VNImageRequestHandler(cgImage: image).perform([request]) } catch { return nil }
    guard let lines = request.results, (1...20).contains(lines.count) else { return nil }
    var text = [String]()
    for line in lines {
      guard let best = line.topCandidates(1).first, best.confidence >= 0.5 else { return nil }
      text.append(best.string)
    }
    let answer = text.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    return (1...1200).contains(answer.utf8.count) ? answer : nil
  }

  private static func process(_ question: String, image: Data, pid: pid_t?) -> Result {
    let kind = intent(question)
    if kind == .app || kind == .button {
      return Result(answer: pid.flatMap { focusedAnswer(kind, pid: $0) })
    }
    let region = kind == .text ? nil : Region.parse(question)
    guard kind == .text || region != nil,
          let source = CGImageSourceCreateWithData(image as CFData, nil),
          let frame = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return Result() }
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

  static func inspect(_ question: String, image: Data, pid: pid_t?) async -> Result {
    guard !Task.isCancelled, !image.isEmpty, question.utf8.count <= 512 else { return Result() }
    let result = await Task.detached(priority: .userInitiated) {
      autoreleasepool { process(normalized(question), image: image, pid: pid) }
    }.value
    return Task.isCancelled ? Result() : result
  }
}
