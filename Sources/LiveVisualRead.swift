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

  /// Only replace the whole image for a single explicit corner. Keep enough
  /// surrounding content to make a cropped control intelligible.
  static func corner(_ question: String, width: Int, height: Int) -> CGRect? {
    guard width >= 320, height >= 200,
          question.range(of: #"\b(?:compare|between|and|versus|whole|entire|all|both|other|outside)\b"#,
                         options: .regularExpression) == nil else { return nil }
    let words = question.split(whereSeparator: { !$0.isLetter })
    let positions = zip(words, words.dropFirst()).filter {
      ["top", "upper", "bottom", "lower"].contains($0) && ["left", "right"].contains($1)
    }
    guard positions.count == 1, let (vertical, horizontal) = positions.first else { return nil }
    let w = (width * 3 + 4) / 5, h = (height * 3 + 4) / 5
    return CGRect(x: horizontal == "left" ? 0 : width - w,
                  y: ["top", "upper"].contains(vertical) ? 0 : height - h, width: w, height: h)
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
    guard kind == .text || question.contains("left") || question.contains("right"),
          let source = CGImageSourceCreateWithData(image as CFData, nil),
          let frame = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return Result() }
    if kind == .text { return Result(answer: read(frame)) }
    guard let rect = corner(question, width: frame.width, height: frame.height),
          let crop = frame.cropping(to: rect) else { return Result() }
    if question.range(of: #"^read (?:the )?(?:text (?:at|in|on) (?:the )?)?(?:upper|top|bottom|lower)[ -](?:left|right)(?: corner)?$"#,
                      options: .regularExpression) != nil, let answer = read(crop) {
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
