import Accelerate
import AVFoundation
import Foundation

/// Standalone test executable. No App/LiveController, command executor, planner,
/// Capture, preview recognizer, settings, microphone, or transcript source.
@main enum LiveVoiceBenchmark {
  struct Fixture {
    let text: String
    let expected: LiveRoute?  // nil means an immediate action would be incorrect.
    init(_ text: String, _ expected: LiveRoute?) { self.text = text; self.expected = expected }
    func matches(_ actual: LiveRoute) -> Bool {
      if let expected { return expected == actual }
      switch actual {
      case .planner, .clarify: return true
      default: return false
      }
    }
  }

  static let fixtures: [Fixture] = [
    .init("Open Safari.", .actions([.openApp("Safari")])),
    .init("Open Spotify.", .actions([.openApp("Spotify")])),
    .init("Please open Notes.", .actions([.openApp("Notes")])),
    .init("Switch to Finder.", .actions([.openApp("Finder")])),
    .init("Go to the URL bar.", .actions([.browser(.address)])),
    .init("Focus the search field.", .actions([.focusField("search")])),
    .init("Click next page.", .actions([.click("next page")])),
    .init("Click show details.", .actions([.click("show details")])),
    .init("Click go back.", .actions([.click("go back")])),
    .init("Scroll down.", .actions([.scroll(3)])),
    .init("Scroll up twice.", .actions([.scroll(-6)])),
    .init("Open a new tab.", .actions([.browser(.newTab)])),
    .init("Go to the previous tab.", .actions([.browser(.previousTab)])),
    .init("Can you zoom in?", .actions([.browser(.zoomIn)])),
    .init("Um, open Calendar.", .actions([.openApp("Calendar")])),
    .init("Open Safari and then go to the address bar.", .actions([.openApp("Safari"), .browser(.address)])),
    .init("Wait five seconds.", .control(.wait(5))),
    .init("Pause.", .control(.pause)),
    .init("Stop.", .control(.stop)),
    .init("Stop listening.", .control(.stopListening)),
    .init("Don't open Safari.", nil),
    .init("Do not scroll down.", nil),
    .init("How do I open a new tab?", nil),
    .init("What does zoom in mean?", nil),
  ]
  static let rates = [160, 205]

  struct Failure: Error { let message: String }
  static func synthesize(_ text: String, rate: Int) throws -> [Float] {
    let url = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
      .appending(path: UUID().uuidString + ".wav")
    defer { try? FileManager.default.removeItem(at: url) }
    let say = Process()
    say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
    say.arguments = ["-o", url.path, "--data-format=LEI16@16000", "-v", "Samantha", "-r", String(rate), text]
    try say.run()
    say.waitUntilExit()
    guard say.terminationStatus == 0 else { throw Failure(message: "Local speech synthesis failed.") }
    let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
    let format = file.processingFormat
    guard format.sampleRate == Double(DictationAudio.rate), format.channelCount == 1,
          file.length > 0, file.length < DictationAudio.rate * 12,
          let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(file.length))
    else { throw Failure(message: "Expected short 16 kHz mono fixture.") }
    try file.read(into: pcm)
    guard pcm.frameLength == file.length, let data = pcm.floatChannelData?[0] else {
      throw Failure(message: "Incomplete fixture.")
    }
    // Fixed trailing quiet simulates the end of a command. No sleeping or playback.
    return Array(UnsafeBufferPointer(start: data, count: Int(pcm.frameLength)))
      + Array(repeating: 0, count: DictationAudio.rate * 2)
  }

  /// Separate simulation only. No early endpoint cue from Apple Speech.
  static func crossesGate(_ pcm: [Float]) -> Bool {
    var gate = LiveEndpoint()
    let size = DictationAudio.rate / 50
    return pcm.withUnsafeBufferPointer { samples in
      guard let start = samples.baseAddress else { return false }
      for frame in stride(from: 0, through: samples.count - size, by: size) {
        var rms: Float = 0
        vDSP_rmsqv(start + frame, 1, &rms, vDSP_Length(size))
        if gate.ingest(level: min(1, sqrt(Double(rms) * 5)), duration: 0.02) { return true }
      }
      return false
    }
  }

  static func words(_ text: String) -> [String] {
    text.lowercased().filter { $0 != "'" && $0 != "’" }
      .split { !$0.isLetter && !$0.isNumber }.map(String.init)
  }

  static func distance(_ reference: [String], _ actual: [String]) -> Int {
    var row = Array(0...actual.count)
    for (i, a) in reference.enumerated() {
      var next = [i + 1]
      for (j, b) in actual.enumerated() {
        next.append(min(next[j] + 1, row[j + 1] + 1, row[j] + (a == b ? 0 : 1)))
      }
      row = next
    }
    return row[actual.count]
  }

  struct Timing: Encodable {
    let trimMS, decodeMS, cleanupMS, routeMS, totalMS: Double
    static func quantiles(_ rows: [Timing], _ field: KeyPath<Timing, Double>) -> [Double] {
      let sorted = rows.map { $0[keyPath: field] }.sorted()
      return [0.50, 0.95, 0.99].map { sorted[Int(ceil(Double(sorted.count) * $0)) - 1] }
    }
  }
  struct Result {
    let words: [String]
    let route: LiveRoute
    let timing: Timing
  }

  static func time() -> UInt64 { DispatchTime.now().uptimeNanoseconds }
  static func ms(_ start: UInt64, _ end: UInt64) -> Double { Double(end - start) / 1e6 }
  static func run(_ pcm: [Float], model: SecondPass) async throws -> Result {
    let a = time()
    let samples = DictationAudio.utterance(pcm)
    let b = time()
    let decoded = try await model.decode(samples)
    let c = time()
    let text = FillerRemoval.clean(decoded)
    let d = time()
    let route = LiveRouter.route(text)
    let e = time()
    return Result(words: words(decoded), route: route, timing: Timing(trimMS: ms(a,b),
      decodeMS: ms(b,c), cleanupMS: ms(c,d), routeMS: ms(d,e), totalMS: ms(a,e)))
  }

  struct Score: Encodable {
    var examples = 0, exactWords = 0, referenceWords = 0, wordEdits = 0
    var positive = 0, exactCommand = 0, negative = 0, deferredNegative = 0, planner = 0
    var wrongAction = 0, missed = 0, endpointTriggered = 0, endpointAndRoute = 0
    var wrongActionIDs = [Int](), missedIDs = [Int](), missedEndpointIDs = [Int]()
    mutating func add(_ id: Int, _ item: Fixture, _ result: Result, gate: Bool) {
      let expected = words(item.text)
      let matches = item.matches(result.route)
      examples += 1
      wordEdits += distance(expected, result.words)
      referenceWords += expected.count
      if expected == result.words { exactWords += 1 }
      if item.expected == nil { negative += 1; if matches { deferredNegative += 1 } }
      else { positive += 1; if matches { exactCommand += 1 } }
      if case .planner = result.route { planner += 1 }
      if gate { endpointTriggered += 1; if matches { endpointAndRoute += 1 } }
      else { missedEndpointIDs.append(id) }
      if !matches {
        switch result.route {
        case .planner, .clarify: missed += 1; missedIDs.append(id)
        default: wrongAction += 1; wrongActionIDs.append(id)
        }
      }
    }
  }

  struct Report: Encodable {
    let voice = "Samantha"
    let modelLoadMS: Double
    let cold: Timing
    let warmMS: [String:[Double]]
    let byRate: [String:Score]
    let overall: Score
    let textOnlyMisses: [Int]
    let percentiles = ["p50", "p95", "p99"]
  }

  static func benchmark() async throws -> Report {
    guard SecondPass.localModels != nil else { throw Failure(message: "Local Parakeet unavailable.") }
    var clips = [(rate: Int, index: Int, pcm: [Float])]()
    for rate in rates {
      for (i, item) in fixtures.enumerated() {
        clips.append((rate, i, try synthesize(item.text, rate: rate)))
      }
    }
    let model = SecondPass()
    let start = time()
    try await model.prepare(download: false)
    let loaded = time()
    let cold = try await run(clips[0].pcm, model: model)
    let textMisses = fixtures.indices.filter { !fixtures[$0].matches(LiveRouter.route(FillerRemoval.clean(fixtures[$0].text))) }
    var scores: [String:Score] = [:]
    var overall = Score()
    var times = [Timing]()
    for clip in clips {
      let result = try await run(clip.pcm, model: model)
      times.append(result.timing)
      let gate = crossesGate(clip.pcm)
      scores[String(clip.rate), default: Score()].add(clip.index, fixtures[clip.index], result, gate: gate)
      overall.add(clip.index, fixtures[clip.index], result, gate: gate)
    }
    await model.unload()
    return Report(modelLoadMS: ms(start, loaded), cold: cold.timing, warmMS: [
      "trim": Timing.quantiles(times, \.trimMS), "decode": Timing.quantiles(times, \.decodeMS),
      "cleanup": Timing.quantiles(times, \.cleanupMS), "route": Timing.quantiles(times, \.routeMS),
      "total": Timing.quantiles(times, \.totalMS),
    ], byRate: scores, overall: overall, textOnlyMisses: textMisses)
  }

  static func main() async {
    do {
      let report = try await benchmark()
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
      FileHandle.standardOutput.write(try encoder.encode(report) + Data([10]))
      if report.overall.wrongAction > 0 || !report.textOnlyMisses.isEmpty { exit(1) }
    } catch {
      let note = (error as? Failure)?.message ?? "Offline fixture failed (\(type(of: error)))."
      FileHandle.standardError.write(Data((note + "\n").utf8))
      exit(1)
    }
  }
}
