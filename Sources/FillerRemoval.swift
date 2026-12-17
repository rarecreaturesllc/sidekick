import Foundation

/// Only clean complete ASR results. Quoted speech, parts of compounds ("uh-oh"),
/// and explicit user edits are literal. Avoid broad stop lists such as "like".
enum FillerRemoval {
  private static let token = try! NSRegularExpression(
    pattern: #""[^"]*(?:"|$)|“[^”]*(?:”|$)|(?<!\w)['‘][^’']*(?:[’']|$)|(?<![\w'’@./-])(?i:(u+(?:m+|h+)))(?![\w'’/-]|\.\w)"#
  )

  static func clean(_ text: String, preserving edits: IndexSet = []) -> String {
    let original = text as NSString
    let matches = token.matches(in: text, range: NSRange(location: 0, length: original.length))
    let result = NSMutableString(string: text)
    for match in matches.reversed() {
      let range = match.range
      guard match.range(at: 1).location != NSNotFound,
        !edits.intersects(integersIn: range.location..<NSMaxRange(range))
      else { continue }
      var start = range.location
      var end = NSMaxRange(range)
      func isOneOf(_ chars: String, at i: Int) -> Bool {
        i >= 0 && i < result.length && chars.utf16.contains(result.character(at: i))
      }
      // Strip only the punctuation bordering this hesitation. Keep real
      // sentence boundaries and newlines from other parts of the utterance.
      if isOneOf(",;:", at: end) { end += 1 }
      let leading = start == 0 || isOneOf("\n", at: start - 1)
      if leading { while isOneOf(".!?…", at: end) { end += 1 } }
      while isOneOf(" \t", at: end) { end += 1 }
      if end == result.length || isOneOf(".!?…,;:", at: end) || isOneOf(",", at: start - 2) {
        while isOneOf(" \t", at: start - 1) { start -= 1 }
        if isOneOf(",", at: start - 1) { start -= 1 }
        if end < result.length && !isOneOf(".!?…,;:", at: end) && start > 0 {
          result.replaceCharacters(in: NSRange(location: start, length: end - start), with: " ")
          continue
        }
      }
      result.deleteCharacters(in: NSRange(location: start, length: end - start))
    }
    let clean = (result as String).trimmingCharacters(in: .whitespacesAndNewlines)
    if edits.isEmpty, result.length < original.length,
      clean.allSatisfy({ $0.isPunctuation || $0.isWhitespace }) { return "" }
    return clean
  }
}
