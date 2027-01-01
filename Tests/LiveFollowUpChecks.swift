import Foundation

/// Offline: where words heard during a task go, and what the session remembers.
@main enum LiveFollowUpChecks {
  static func main() {
    func check(_ text: String, _ want: LiveFollowUp) {
      let got = LiveFollowUp.read(text)
      precondition(got == want, "“\(text)” read as \(got), expected \(want)")
    }
    for text in ["make it red", "Make that bigger.", "no, the second one", "No, the blue one.", "the third one",
                 "actually make it blue", "actually in Spanish", "also add the date", "add a title", "use the other tab",
                 "don't send it", "do not save it", "but keep it short", "and make it longer", "oh, call it Budget",
                 "wait, I meant the left column", "also mention the meeting", "skip the intro"] { check(text, .add) }
    check("after that, play some jazz", .then("play some jazz"))
    check("then open Safari", .then("open Safari"))
    check("When you're done, email Bob the summary", .then("email Bob the summary"))
    check("and then close the window", .then("close the window"))
    check("also open Safari", .then("open Safari"))
    for text in ["open Safari", "stop", "cancel", "actually open Notes instead", "no, open Notes", "play music",
                 "what's on my screen", "Actually, write a poem instead", "draft an email to Bob", "", "  ",
                 "scroll down", "no"] { check(text, .separate) }

    var memory = LiveMemory()
    precondition(memory.context(now: 0).isEmpty)
    for i in 0..<20 { memory.add("request \(i)", outcome: "Done", now: Double(i)) }
    let text = memory.context(now: 20)
    precondition(!text.contains("request 7 ") && text.contains("request 8 ") && text.hasSuffix("- Asked: request 19 Result: Done"))
    precondition(memory.context(now: 20 + LiveMemory.lifetime).isEmpty)
    memory.add(String(repeating: "long ", count: 400), outcome: "a\nb", now: 21)
    precondition(memory.context(now: 21).split(separator: "\n").last!.hasSuffix("… Result: a b"))
    precondition(memory.context(now: 21, limit: 60).isEmpty && memory.context(now: 21).unicodeScalars.count <= 1_900)
    memory.clear()
    precondition(memory.context(now: 21).isEmpty)
    print("Live follow-ups and session memory passed")
  }
}
