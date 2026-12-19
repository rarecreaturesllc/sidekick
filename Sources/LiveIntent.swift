import Foundation

/// What a planner line the safety gate asks about would do, when that is
/// something the owner must have asked for by name. Live shows no prompt:
/// a line with one of these effects runs only if his own request names it,
/// and payments and credentials never run (0.2.41).
enum LiveEffect: String, CaseIterable, Sendable {
  case close, quit, delete, send, payment, credentials
  /// A target the gate calls risky that none of the others names (another
  /// language, cancelling a subscription): never run unasked.
  case other

  /// What Live says when it did not do it.
  var notDone: String {
    switch self {
    case .close: "I did not close it. Say close it if you want that."
    case .quit: "I did not quit the app. Say quit it if you want that."
    case .delete: "I did not delete it. Say delete it if you want that."
    case .send: "I did not send it. Say send it if you want that."
    case .payment: "I did not buy, pay or move money. Do that yourself."
    case .credentials: "I did not enter a password or sign in. Do that yourself."
    case .other: "I stopped before a step you did not ask for. Do it yourself, or ask for it by name."
    }
  }
}

/// The one place that decides whether the owner asked for an effect.
enum LiveIntent {
  /// The verb table: the words in his request that ask for each effect.
  /// Payments and credentials have none: nothing he says allows them.
  static let verbs: [LiveEffect: Set<String>] = [
    .close: ["close", "closes", "closing"],
    .quit: ["quit", "quits", "quitting", "exit", "exits", "exiting"],
    .delete: ["delete", "deletes", "deleting", "remove", "removes", "removing", "trash", "trashes", "trashing"],
    .send: ["send", "sends", "sending", "reply", "replies", "replying", "post", "posts", "posting",
            "submit", "submits", "submitting", "forward", "forwards", "forwarding", "resend", "resends",
            "resending", "publish", "publishes", "publishing", "tweet", "tweets", "tweeting"],
  ]
  /// A noun, not the verb: "type a reply", "the post".
  static let determiners: Set<String> = ["a", "an", "the", "my", "your", "his", "her", "their", "our",
                                         "this", "that", "these", "those", "each", "every", "any", "some"]
  /// "don't send", "never delete", "without posting".
  static let negations: Set<String> = ["dont", "don't", "not", "never", "no", "without", "avoid", "nor"]
  /// Deleting text, not files: "delete the last word".
  static let textUnits: Set<String> = ["word", "words", "letter", "letters", "character", "characters", "char",
                                       "chars", "line", "lines", "sentence", "sentences", "paragraph", "paragraphs",
                                       "text", "space", "spaces", "comma", "period", "typo", "typos", "selection"]

  static func words(_ text: String) -> [String] {
    text.lowercased().replacingOccurrences(of: "’", with: "'")
      .split { !($0.isLetter || $0.isNumber || $0 == "'") }.map(String.init)
  }

  /// Does the owner's own request name `effect`?
  static func asked(_ effect: LiveEffect, in request: String) -> Bool {
    guard let verbs = verbs[effect] else { return false }
    let w = words(request)
    for (i, word) in w.enumerated() where verbs.contains(word) {
      if w[max(0, i - 2)..<i].contains(where: negations.contains) { continue }
      if effect == .send, i > 0, determiners.contains(w[i - 1]) { continue }
      if effect == .delete, w[(i + 1)..<min(w.count, i + 5)].contains(where: textUnits.contains) { continue }
      return true
    }
    return false
  }

  /// The effect of a line the gate asks about, from the gate's reason: its
  /// rule ("sends: cmd+return") or what the line lands on ("target is button
  /// "Send""). Never from text the line types. nil: an ordinary step.
  /// The word lists follow the gate's own risk words (decide/local.py RISKY).
  static func effect(reason: String?) -> LiveEffect? {
    let reason = reason ?? ""
    let about = reason.lowercased()
    let w = Set(words(about))
    func says(_ phrases: [String]) -> Bool { phrases.contains { about.contains($0) } }
    if reason.hasPrefix("quits or closes:") {
      return words(String(reason.dropFirst("quits or closes:".count))).contains("q") ? .quit : .close
    }
    if reason.hasPrefix("deletes:") { return .delete }
    // Before sends: Return in a password field signs in.
    if says(["secure text field", "password", "passcode", "passphrase", "credential", "sign in", "sign-in",
             "log in", "log-in", "credit card", "card number", "api key", "secret key", "private key"])
      || !w.isDisjoint(with: ["login", "logins", "signin", "cvv", "cvc"]) { return .credentials }
    if reason.hasPrefix("sends: ") || reason.contains("where Return may send")
      || reason.hasPrefix("multiline text presses Return") { return .send }
    if says(["place order", "place an order", "place the order", "place your order", "order now", "check out",
             "add to cart"])
      || !w.isDisjoint(with: ["buy", "buys", "buying", "purchase", "purchases", "purchasing", "pay", "pays", "paying",
                              "payment", "payments", "checkout", "subscribe", "donate", "transfer", "transfers",
                              "transferring", "wire", "wires"]) { return .payment }
    if !w.isDisjoint(with: ["send", "sends", "sending", "sent", "submit", "submits", "submitting", "submission",
                            "submissions", "post", "posts", "posting", "reply", "replies", "replying", "forward",
                            "forwards", "forwarding", "resend", "resends", "resending", "publish", "publishes",
                            "publishing", "tweet", "tweets", "tweeting"]) { return .send }
    if says(["empty the trash", "empty trash", "rm -rf", "drop table"])
      || !w.isDisjoint(with: ["delete", "deletes", "deleting", "deletion", "deletions", "remove", "removes",
                              "removing", "removal", "trash", "erase", "erases", "erasing", "erasure", "discard",
                              "permanently", "uninstall", "uninstalls", "uninstalling"]) { return .delete }
    // Any other risky target (another language, cancelling a subscription,
    // unsubscribing) is not ordinary. A bare Format menu or button is.
    if reason.hasPrefix("target is "), !(w.contains("format") && !w.contains("disk") && !w.contains("drive")
                                         && !w.contains("volume") && !w.contains("dialog")) { return .other }
    return nil
  }

  /// Lines Live never runs without a person reading them: the gate could
  /// not check what they type (a tripwire), or gave no reason at all.
  static func unchecked(_ reason: String?) -> Bool {
    guard let reason else { return true }
    return ["Freefall agent", "escape codes", "too long to check", "no usable risk score"]
      .contains { reason.contains($0) }
  }

  enum Decision: Equatable {
    case run
    /// Refused: the task ends with `message` (`outcome` for diagnostics).
    case refuse(outcome: String, message: String)
  }

  static let uncheckedStop = Decision.refuse(outcome: "Unchecked step",
                                             message: "Stopped. Live will not type or run text it cannot check.")
  static let backgroundStop = Decision.refuse(
    outcome: "Background step", message: "Stopped. Background can’t do that step. Choose Drive in Live settings and ask again.")

  /// A line the planner's safety gate asks about, answered without a prompt.
  /// `routine`: a Return Live classed as a search or media selection.
  static func decide(reason: String?, request: String, drive: Bool, routine: Bool = false) -> Decision {
    if unchecked(reason) { return uncheckedStop }
    guard drive else { return backgroundStop }
    guard !routine, let effect = effect(reason: reason) else { return .run }
    if [.payment, .credentials, .other].contains(effect) || !asked(effect, in: request) {
      return .refuse(outcome: "Not asked: \(effect.rawValue)", message: effect.notDone)
    }
    return .run
  }
}
