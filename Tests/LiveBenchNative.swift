import Foundation

// A test-only adapter from typed Swift actions to independent closed-book labels.
// The real plan parser is linked, but cannot resolve apps or start an executor.
// LivePlanBuilder.build requires this type. This benchmark stops before build.
struct LiveNative {
  struct App { let id: String }
  var apps: Self { preconditionFailure("Unexpected app lookup") }
  func application(_ name: String) async -> App? { preconditionFailure("Unexpected app lookup") }
  func defaultBrowser(for url: URL) async -> App? { preconditionFailure("Unexpected browser lookup") }
}
private struct Input: Decodable {
  let sha: String
  let texts: [String]
  let passes: Int
}

private struct Output: Encodable {
  let first: UInt64
  let corpus: String
  let rows: [Prediction]
  let lookup: LiveBenchContext?
  let stop: [UInt64]?
  let tiered: [UInt64]?
}

private struct Prediction: Encodable {
  let actions: [String]
  let kind: String
  var entry: String?
  var latency: [UInt64] = []

  init(_ result: LiveRoute, text: String = "") {
    switch result {
    case .actions(let list):
      actions = list.flatMap { action -> [String] in
        // A single scroll of 6 notches can cover two normal scrolls. A page
        // is graded by direction only because pixel lengths vary by screen.
        if case .scroll(let n, false) = action, !text.lowercased().contains("page") {
          guard (-30...30).contains(n), n != 0, n % 3 == 0 else { return ["nonstandardScroll"] }
          return Array(repeating: Self.token(action), count: abs(n) / 3)
        }
        return [Self.token(action)]
      }
      kind = "actions"
    case .clarify:
      actions = []
      kind = "clarify"
    case .planner, .lookup:
      actions = []
      kind = "planner"
    case .control(let command):
      kind = "control"
      switch command {
      case .stop, .cancel, .stopListening: actions = ["stop"]
      case .resume: actions = ["resume"]
      case .pause: actions = ["pause"]
      case .wait(let seconds): actions = [seconds.map { "wait:\($0)" } ?? "wait"]
      }
    }
  }

  static func token(_ action: LiveAction) -> String {
    switch action {
    case .openApp(let name): return "app:" + name
    case .openFolder(let name): return "folder:" + name
    case .settings(let name): return "settings:" + name
    case .window(let w):
      switch w {
      case .fullScreen: return "enterFull"
      case .exitFullScreen: return "exitFull"
      case .tile: return "tilePair"
      default: return w.rawValue
      }
    case .browser(let b):
      switch b {
      case .resetZoom: return "zoomReset"
      case .find: return "findBar"
      default: return b.rawValue
      }
    case .url(let url): return "url:" + url.absoluteString
    case .webSearch(let query): return "search:" + query
    case .findOnPage(let query): return "find:" + query
    case .scroll(let n, _): return n > 0 ? "scrollDown" : n < 0 ? "scrollUp" : "zeroScroll"
    case .edit(let e):
      switch e {
      case .beginning: return "startDoc"
      case .end: return "endDoc"
      case .selectAll: return "all"
      case .newLine: return "newline"
      default: return e.rawValue
      }
    case .insert(let text): return "type:" + text
    case .replaceSelection(let text): return "replace:" + text
    case .media(let m):
      switch m {
      case .play: return "mediaPlay"
      case .pause: return "mediaPause"
      case .next: return "mediaNext"
      case .previous: return "mediaPrevious"
      case .louder: return "volumeUp"
      case .quieter: return "volumeDown"
      case .brighter: return "brightnessUp"
      case .dimmer: return "brightnessDown"
      case .mute, .unmute: return m.rawValue
      }
    case .volume(let value): return "volume:\(value)"
    case .screenshot: return "screenShot"
    case .finder(let f):
      switch f {
      case .info: return "getInfo"
      case .preview: return "quickLook"
      default: return f.rawValue
      }
    case .newFolder(let text): return "newFolder:" + text
    case .rename(let text): return "rename:" + text
    case .findFile(let query): return "fileSearch:" + query
    case .revealFile(let path): return "reveal:" + path
    default: return "other:" + action.descriptor.id
    }
  }
}

@main struct LiveBenchNative {
  /// Model the first handoff in LiveController.send, routeLive and runObjective
  /// with consent, local Drive, and no app audio. No task starts or grants.
  @MainActor static func entry(_ value: String) -> String {
    let route = LiveRouter.route(value)
    if case .control = route { return "control" }
    let selected = LiveObjectiveRequest.parse(value)
    if let request = selected ?? LivePlanBuilder.detect(value, route: route) {
      switch request {
      case .plan(let text), .timed(let text, _), .until(let text, _):
        guard text.utf8.count <= 30_000, LiveFiles.reviewable(text, multiline: true) else { return "rejectedPlan" }
        return LivePlanBuilder.parseList(text) == nil ? "localPlan" : "directPlan"
      case .file, .named, .report, .probe, .check, .recovery:
        return "objectiveReview"
      }
    }
    switch route {
    case .control: return "control"
    case .actions(let actions): return actions.contains { $0.descriptor.isContextual } ? "contextual" : "native"
    case .clarify: return LivePlanBuilder.localQuestion(value) ? "localAnswer" : "clarification"
    case .lookup: return "installedLookup"
    case .planner: return LivePlanBuilder.localQuestion(value) ? "localAnswer" : "screenPlanner"
    }
  }

  @MainActor static func main() throws {
    let inputURL = URL(fileURLWithPath: CommandLine.arguments[1])
    let outputURL = URL(fileURLWithPath: CommandLine.arguments[2])
    let input = try JSONDecoder().decode(Input.self, from: Data(contentsOf: inputURL))
    let start = DispatchTime.now().uptimeNanoseconds
    let firstResult = LiveRouter.route("Open Safari.")
    let first = DispatchTime.now().uptimeNanoseconds - start
    precondition(Prediction(firstResult).actions.first?.lowercased() == "app:safari", "Cold fixture was not recognized")
    let warmup = ["Open Spotify.", "Go to the URL bar", "Type \"Hello World\"", "Stop",
                  "How do I close this window?", "Set volume to 30%", "Open Safari and go to github.com."]
    for text in warmup { _ = LiveRouter.route(text) }
    var rows: [Prediction] = []
    for pass in 0..<input.passes {
      for (index, text) in input.texts.enumerated() {
        autoreleasepool {
          let a = DispatchTime.now().uptimeNanoseconds
          let plan = LiveRouter.route(text)
          let b = DispatchTime.now().uptimeNanoseconds
          let prediction = Prediction(plan, text: text)
          if pass == 0 { rows.append(prediction) }
          precondition(rows[index].kind == prediction.kind && rows[index].actions == prediction.actions,
            "Unstable prediction at row \(index)")
          rows[index].latency.append(b - a)
        }
      }
    }
    // Separate, untimed pass. Keep legacy router timing directly comparable.
    for (example, expected) in [
      ("What does this mean?", "localAnswer"), ("Read the text.", "localAnswer"),
      ("What just changed?", "localAnswer"), ("What does this button say?", "localAnswer"),
      ("How do I open Safari?", "localAnswer"), ("Don't open Safari", "clarification"),
      ("Plan: open Safari", "directPlan"), ("Plan: compare these designs", "localPlan"),
      ("Show Live report", "objectiveReview"), ("Stop", "control"),
      ("Open Safari", "native"), ("Go to the URL bar", "contextual")
    ] {
      precondition(entry(example) == expected, "Unexpected Live handoff for \(example)")
    }
    for (i, text) in input.texts.enumerated() {
      let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
      rows[i].entry = entry(value)
    }
    if CommandLine.arguments.contains("--no-context") {
      let output = Output(first: first, corpus: input.sha, rows: rows, lookup: nil, stop: nil, tiered: nil)
      try JSONEncoder().encode(output).write(to: outputURL, options: .atomic)
      return
    }
    let lookup = LiveBenchContext()
    var stop: [UInt64] = []
    var tiered: [UInt64] = []
    var contexts = 0
    let controls = ["Stop", "Cancel", "Stop listening"]
    for i in 0..<600 {
      autoreleasepool {
        let text = controls[i % controls.count]
        let t = DispatchTime.now().uptimeNanoseconds
        let result = LiveRouter.route(text)
        stop.append(DispatchTime.now().uptimeNanoseconds - t)
        if case .control = result {} else { preconditionFailure("Missing control: \(text)") }
        let request = ["Open Safari.", "Go to the URL bar", "Open Spotify.", "Scroll down"][i % 4]
        let a = DispatchTime.now().uptimeNanoseconds
        let route = LiveRouter.route(request)
        if case .actions(let actions) = route {
          for action in actions {
            let descriptor = action.descriptor
            if descriptor.isContextual {
              if LiveBenchContext.hasFrontmost { contexts += 1 }
            } else if case .openApp(let app) = action {
              if LiveBenchContext.resolveFixture(app) { contexts += 1 }
            }
          }
        }
        tiered.append(DispatchTime.now().uptimeNanoseconds - a)
      }
    }
    let output = Output(first: first, corpus: input.sha, rows: rows, lookup: lookup, stop: stop, tiered: tiered)
    try JSONEncoder().encode(output).write(to: outputURL, options: .atomic)
    print("Passive route + metadata hits \(contexts)/\(tiered.count)")
  }
}
