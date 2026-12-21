import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

/// Read-only follow-up context never enters the planner or action parser.
struct LiveExchange {
  let epoch: UUID
  let time: TimeInterval
  private let context: String

  init(epoch: UUID, time: TimeInterval, question: String, answer: String) {
    self.epoch = epoch
    self.time = time
    context = "Previous question: " + question.utf8Prefix(512) + "\nPrevious answer: " + answer.utf8Prefix(1024)
  }

  func prompt(_ question: String, epoch: UUID, now: TimeInterval) -> String {
    guard self.epoch == epoch, now >= time, now - time < 60, question.utf8.count < 28_000 else { return question }
    return context + "\nCurrent question: " + question
  }

  enum View { case current, previous, comparison }
  static func view(_ question: String) -> View {
    let text = question.lowercased()
    func has(_ pattern: String) -> Bool { text.range(of: pattern, options: .regularExpression) != nil }
    // "What changed in version 2" and "compare this to the previous quarter"
    // ask about the content of one screen, not about two moments.
    if has(#"\bwhat (?:has )?just (?:changed|appeared|popped up|disappeared)\b"#) ||
       has(#"\bwhat(?: has|.s)? changed(?: (?:here|(?:just )?now|on (?:my|the|this) (?:screen|display|page|window)))?\W*$"#) ||
       has(#"\bcompare (?:this |it )?(?:to|with) (?:the )?(?:last|previous)(?: (?:one|screen|frame|view))?\W*$"#) ||
       has(#"\bbefore and after\b.*\bscreen\b|\bscreen\b.*\bbefore and after\b"#) { return .comparison }
    if has(#"\b(?:a (?:moment|second|few seconds) ago|what was that (?:error|message|popup|dialog))\b"#) ||
       has(#"\bjust before(?: (?:this|that|now))?\W*$"#) ||
       (has(#"\bprevious (?:screen|frame)\b"#) && !has(#"\b(?:how|go|get|back|return)\b"#)) { return .previous }
    return .current
  }

  /// The worker expects one image. Preserve both instants in a single input,
  /// stacking wide displays and placing tall ones side by side.
  static func compare(_ before: Data, _ after: Data) throws -> (Data, String) {
    func decode(_ data: Data) throws -> CGImage {
      guard let source = CGImageSourceCreateWithData(data as CFData, nil),
            let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw failure }
      return image
    }
    let failure = LiveFailure("I couldn't compare those screen images.")
    let a = try decode(before), b = try decode(after)
    guard a.width == b.width, a.height == b.height else { throw failure }
    let stack = a.width > a.height
    let scale = min(1, Double(stack ? 1280 : 640) / Double(a.width), Double(stack ? 480 : 960) / Double(a.height))
    let w = max(1, Int(Double(a.width) * scale)), h = max(1, Int(Double(a.height) * scale))
    guard let canvas = CGContext(data: nil, width: stack ? w : w * 2, height: stack ? h * 2 : h,
        bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { throw failure }
    canvas.interpolationQuality = .high
    canvas.draw(a, in: CGRect(x: 0, y: stack ? h : 0, width: w, height: h))
    canvas.draw(b, in: CGRect(x: stack ? 0 : w, y: 0, width: w, height: h))
    let bytes = NSMutableData()
    guard let image = canvas.makeImage(),
          let dest = CGImageDestinationCreateWithData(bytes, UTType.jpeg.identifier as CFString, 1, nil) else { throw failure }
    CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
    guard CGImageDestinationFinalize(dest) else { throw failure }
    return (bytes as Data, stack ? "earlier above, current below" : "earlier on left, current on right")
  }

  static func check() {
    let id = UUID()
    let turn = Self(epoch: id, time: 1, question: "Q", answer: "A")
    precondition(turn.prompt("More?", epoch: id, now: 60).contains("Previous answer: A"))
    precondition(turn.prompt("More?", epoch: id, now: 61) == "More?")
    precondition(turn.prompt("More?", epoch: UUID(), now: 2) == "More?")
    precondition(view("What does this mean?") == .current)
    precondition(view("What just changed?") == .comparison)
    precondition(view("What was that error a second ago?") == .previous)
    for text in ["What changed?", "What’s changed on my screen?", "What has just popped up?",
                 "Compare this with the previous screen."] { precondition(view(text) == .comparison, text) }
    for text in ["What changed in version 3.1?", "Compare this to the previous quarter", "Explain the before and after photos",
                 "How do I go back to the previous screen?", "What does it say just before the price?"] {
      precondition(view(text) == .current, text)
    }
    precondition(view("What was on the previous screen?") == .previous)
  }
}

private extension String {
  func utf8Prefix(_ limit: Int) -> String {
    String(decoding: utf8.prefix(limit), as: UTF8.self)
  }
}
