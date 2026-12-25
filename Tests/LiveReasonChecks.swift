import Darwin
import Foundation
import ImageIO

@main struct LiveReasonChecks {
  struct Failure: Error { let description: String }
  static func require(_ test: Bool, _ description: String) throws {
    if !test { throw Failure(description: description) }
  }

  static func main() async {
    do { try await verify() }
    catch { print("Failed:", error); exit(1) }
  }

  @MainActor static func verify() async throws {
    let runner = LiveReason()
    defer { runner.stop() }
    guard let root = Bundle.main.resourceURL else { throw Failure(description: "Missing fixtures") }
    let args = CommandLine.arguments
    if args[1] == "--model" {
      let model = URL(fileURLWithPath: args[2])
      try await reason(runner, model: model, fixtures: root)
      try await interrupt(runner, model: model, prompt: "Count from 1 to 1000.")
      return
    }
    func call(_ text: String) async throws -> String {
      try await runner.generate(directory: root, system: "", prompt: text)
    }
    try checkFitted()
    try checkPipes(root)
    try await checkBrain(root)
    runner.prepare(directory: root)
    let first = try await call("ping")
    var previews: [String] = []
    let streamed = try await runner.generate(directory: root, system: "", prompt: "preview", keepWarm: true) { text in
      previews.append(text)
      if text == "First." {
        _ = FileManager.default.createFile(atPath: root.appending(path: "preview.ack").path, contents: nil)
      }
    }
    try require(previews.first == "First." && previews.last == streamed && streamed == "First. 🌍!" &&
      runner.lastSample?.firstMS == 1, "Streaming preview, UTF-8 or final stats missing")
    let large = try await runner.generate(directory: root, system: "", prompt: "large",
      image: Data(repeating: 0xA5, count: 1_048_576))
    try require(large == first, "Large request did not survive partial writes")
    for _ in 0..<30 {
      try require(try await call("again") == first, "Model process was not reused")
    }
    for prompt in ["mismatch", "excess"] {
      do {
        _ = try await runner.generate(directory: root, system: "", prompt: prompt) { _ in }
        throw Failure(description: "Accepted invalid stream")
      } catch LiveReason.Failure.inference {}
    }
    // The part already on screen survives the token limit, and so does the worker.
    let kept = try await call("ping")
    let cut = try await runner.generate(directory: root, system: "", prompt: "truncated") { _ in }
    try require(cut == "First. …" && runner.lastSample == nil, "A cut answer was lost")
    try require(try await call("ping") == kept, "A cut answer restarted the model")
    do {
      _ = try await runner.generate(directory: root, system: "", prompt: "cancel") { _ in runner.stop() }
      throw Failure(description: "Stream survived stop")
    } catch is CancellationError {}
    print("Early preview, multibyte deltas, warm reuse, malformed streams and stop passed.")
    for text in ["", "abort", "malformed", "truncated", "overflow"] {
      do {
        _ = try await call(text)
        throw Failure(description: "Accepted malformed input or response")
      } catch let error as LiveReason.Failure {
        switch (text, error) {
        case ("", .invalid), ("abort", .unavailable), ("abort", .inference),
             ("malformed", .inference), ("overflow", .inference), ("truncated", .truncated): break
        default: throw error
        }
      }
    }
    for _ in 0..<4 {
      _ = try await call("ping")
      try await interrupt(runner, model: root, prompt: "stall")
      let file = root.appending(path: "helper.pid")
      let helper = pid_t(try String(contentsOf: file, encoding: .utf8))!
      try FileManager.default.removeItem(at: file)
      for _ in 0..<30 where kill(helper, 0) == 0 { try await Task.sleep(for: .milliseconds(20)) }
      try require(kill(helper, 0) != 0 && errno == ESRCH, "Orphaned worker helper")
    }
    let pid = try await call("ping")
    if args[1] == "--idle" {
      try await Task.sleep(for: .seconds(62))
    } else {
      runner.stop()
    }
    guard let child = pid_t(pid), child > 1 else { throw Failure(description: "Invalid fixture pid") }
    for _ in 0..<50 where kill(child, 0) == 0 { try await Task.sleep(for: .milliseconds(10)) }
    try require(kill(child, 0) != 0 && errno == ESRCH, "Model was not released")
    try require(try await call("ping") != pid, "Model process was not restarted")
    print("Worker reuse, response guards, interruption, shutdown and restart passed.", args[1])
  }

  /// The planner brain answers first; the worker only after the brain has
  /// let its model go. Never both: an idle worker goes before the brain is
  /// asked, and nothing else starts while the brain answers.
  @MainActor static func checkBrain(_ root: URL) async throws {
    final class Log { var events: [String] = [] }
    let log = Log()
    let runner = LiveReason()
    defer { runner.stop() }
    runner.releaseBrain = { log.events.append("released") }
    // An idle worker from an earlier question.
    let worker = pid_t(try await runner.generate(directory: root, system: "", prompt: "ping"))!
    runner.brain = { question in
      for _ in 0..<50 where kill(worker, 0) == 0 { try await Task.sleep(for: .milliseconds(10)) }
      log.events.append(kill(worker, 0) == 0 ? "two models" : "asked")
      try require(question.prompt == "brain" && question.maxTokens == 64 && question.directory == root
        && question.image == Data([1, 2]) && question.system == "Be brief.", "Question changed on the way")
      question.partial?("From the")
      for _ in 0..<100 where log.events.last != "From the" { try await Task.sleep(for: .milliseconds(5)) }
      try require(log.events.last == "From the", "The preview was not visible before completion")
      question.partial?("From the brain.")
      return ("From the brain.", LiveReason.Sample(inputTokens: nil, outputTokens: nil, peakMiB: nil, queueMS: 4,
                                                   firstMS: 30, totalMS: 90))
    }
    let answer = try await runner.generate(directory: root, system: "Be brief.", prompt: "brain",
                                           image: Data([1, 2]), maxTokens: 64) { log.events.append($0) }
    try require(answer == "From the brain." && runner.answeredByBrain && runner.lastSample?.queueMS == 4
      && runner.lastSample?.inputTokens == nil && log.events == ["asked", "From the", "From the brain."], "The brain did not answer alone")

    // No brain for this model, or no connection: the brain stops, then the worker answers.
    log.events = []
    runner.brain = { _ in log.events.append("asked"); throw LiveReason.Failure.unavailable }
    let fallback = try await runner.generate(directory: root, system: "", prompt: "ping")
    try require(pid_t(fallback) != nil && !runner.answeredByBrain && runner.lastSample?.queueMS == nil
      && log.events == ["asked", "released"], "No worker fallback after the brain was released")

    // Other refusals are the question's answer, not a reason to load a second model.
    for failure in [LiveReason.Failure.invalid, .truncated, .inference, .timeout] {
      log.events = []
      runner.brain = { _ in throw failure }
      do {
        _ = try await runner.generate(directory: root, system: "", prompt: "ping")
        throw Failure(description: "Accepted a refused answer")
      } catch let error as LiveReason.Failure where error == failure {}
      try require(log.events.isEmpty, "Released the brain for a refusal")
    }

    // What the brain already wrote survives its token limit.
    runner.brain = { question in question.partial?("Half an"); throw LiveReason.Failure.truncated }
    let cut = try await runner.generate(directory: root, system: "", prompt: "ping") { _ in }
    try require(cut == "Half an …" && runner.answeredByBrain, "A cut brain answer was lost")

    // While the brain answers, nothing else starts; stop() (a planner
    // request, Stop, an interruption) cancels the answer, closing its socket.
    final class Socket { var closed = false }
    let socket = Socket()
    runner.brain = { _ in
      try await withTaskCancellationHandler {
        try await Task.sleep(for: .seconds(30))
        return ("late", LiveReason.Sample(inputTokens: 1, outputTokens: 1, peakMiB: 1, firstMS: 1, totalMS: 1))
      } onCancel: { Task { @MainActor in socket.closed = true } }
    }
    let task = Task { try await runner.generate(directory: root, system: "", prompt: "slow") }
    try await Task.sleep(for: .milliseconds(50))
    do {
      _ = try await LiveReason().generate(directory: root, system: "", prompt: "Busy")
      throw Failure(description: "A second question ran beside the brain")
    } catch LiveReason.Failure.busy {}
    let start = ContinuousClock.now
    runner.stop()
    do {
      _ = try await task.value
      throw Failure(description: "Stopping lost the answer's cancellation")
    } catch is CancellationError {}
    try await Task.sleep(for: .milliseconds(20))
    try require(socket.closed && start.duration(to: .now) < .seconds(1), "The answer's socket stayed open")

    // Cancelling the question's task cancels the answer the same way.
    socket.closed = false
    let cancelled = Task { try await runner.generate(directory: root, system: "", prompt: "slow") }
    try await Task.sleep(for: .milliseconds(50))
    cancelled.cancel()
    do {
      _ = try await cancelled.value
      throw Failure(description: "Cancellation lost")
    } catch is CancellationError {}
    try await Task.sleep(for: .milliseconds(20))
    try require(socket.closed, "Cancellation left the answer's socket open")
    runner.brain = nil
    runner.releaseBrain = nil
    print("Brain answers, worker fallback, one model at a time and answer cancellation passed.")
  }

  static func checkFitted() throws {
    func picture(_ w: Int, _ h: Int) throws -> Data {
      let canvas = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
      canvas.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
      canvas.fill(CGRect(x: 0, y: h / 2, width: w, height: h - h / 2))
      let bytes = NSMutableData()
      let output = CGImageDestinationCreateWithData(bytes, "public.jpeg" as CFString, 1, nil)!
      CGImageDestinationAddImage(output, canvas.makeImage()!, nil)
      try require(CGImageDestinationFinalize(output), "No fixture")
      return bytes as Data
    }
    for (w, h, width, height) in [(1920, 1080, 1280, 720), (1920, 1440, 1280, 960), (960, 1080, 853, 960),
                                  (1000, 2000, 480, 960), (1281, 961, 1279, 960)] {
      let small = LiveReason.fitted(try picture(w, h))
      let image = CGImageSourceCreateImageAtIndex(CGImageSourceCreateWithData(small as CFData, nil)!, 0, nil)!
      try require(image.width <= 1280 && image.height <= 960 && abs(image.width - width) <= 1
        && abs(image.height - height) <= 1, "\(w)x\(h) became \(image.width)x\(image.height)")
    }
    for same in [try picture(1280, 960), try picture(640, 300), Data([1, 2])] {
      try require(LiveReason.fitted(same) == same, "Changed a picture that already fits")
    }
    let large = try picture(1920, 1200)
    var best = Duration.seconds(9)
    for _ in 0..<5 { best = min(best, ContinuousClock().measure { _ = LiveReason.fitted(large) }) }
    print("Pictures fit 1280x960 once, best", best)
  }

  // Drive both production pipe configurations without starting either worker.
  static func checkPipes(_ root: URL) throws {
    enum Fixture: Error { case rejected, expired }
    let offline = ["HF_HUB_OFFLINE": "1", "TRANSFORMERS_OFFLINE": "1", "HF_HUB_DISABLE_TELEMETRY": "1",
      ModelSandbox.cacheVariable: ModelSandbox.cacheName]
    let expected = ProcessInfo.processInfo.environment.filter {
      ["PATH", "HOME", "TMPDIR", "LANG", "USER", "LOGNAME"].contains($0.key)
    }.merging(offline) { _, flag in flag }
    try require(ModelSandbox.command(resources: root.appending(path: "brain"), model: root,
      executable: "/usr/bin/true", arguments: []) == nil, "A worker without a profile got a command")
    for (script, limit) in [("mlx-dictation.py", 65_536), ("live-reason.py", 131_072)] {
      // Expire before and after each poll on both a ready write and a
      // ready read. No sleeping or timing assumptions about the scheduler.
      for expiry in 1...5 {
        let pipe = try OfflineModelPipe(script: script, directory: root, failure: Fixture.rejected)
        guard let response = pipe.child.standardOutput as? Pipe else { throw Fixture.rejected }
        try response.fileHandleForWriting.write(contentsOf: Data([10]))
        var tick = 0
        do {
          let result = try pipe.exchange(Data([1]), limit: limit, failure: Fixture.rejected) {
            tick += 1
            if tick == expiry { throw Fixture.expired }
            return 10
          }
          try require(expiry == 5 && tick == 4 && result == Data([10]), "Admitted a late reply")
        } catch Fixture.expired {
          try require(expiry <= 4 && tick == expiry, "Missed a deadline boundary")
        }
      }
      for size in [1, 4095, 4096, 4097, limit - 1, limit, limit + 1] {
        let pipe = try OfflineModelPipe(script: script, directory: root, failure: Fixture.rejected)
        let child = pipe.child
        try require(child.environment == expected, "Unexpected inherited variable or offline flag")
        // The profile, then the worker: nothing may start Python directly.
        let arguments = child.arguments ?? []
        guard let real = realpath(root.path, nil) else { throw Failure(description: "No fixture folder") }
        let model = String(cString: real)
        free(real)
        try require(child.executableURL?.path == ModelSandbox.launcher && child.currentDirectoryURL?.path == "/" &&
          arguments.first == "-f" && arguments.dropFirst().first?.hasSuffix("/model-sandbox.sb") == true &&
          arguments.contains("MODEL=" + model) && arguments.contains("SERVER=0") &&
          arguments.contains(where: { $0.hasPrefix("SHADERS=/private/") && $0.hasSuffix("/" + ModelSandbox.cacheName) }) &&
          arguments.suffix(4) == [root.appending(path: "brain/python/bin/python3").path, "-IB",
                                  root.appending(path: script).path, root.path], "Unexpected worker command")
        guard let input = child.standardInput as? Pipe, let output = child.standardOutput as? Pipe,
          child.standardError is FileHandle else { throw Failure(description: "Missing worker pipes") }
        let writer = input.fileHandleForWriting.fileDescriptor
        try require(fcntl(writer, F_GETNOSIGPIPE) == 1, "Missing SIGPIPE protection")
        for fd in [writer, output.fileHandleForReading.fileDescriptor] {
          let flags = fcntl(fd, F_GETFL)
          try require(flags >= 0 && flags & O_NONBLOCK != 0, "Blocking model pipe")
        }

        // The first empty read forces EAGAIN. Subsequent fragments straddle
        // the buffer and reply limits, including a newline one byte too late.
        var line = Data(repeating: 0x61, count: size - 1)
        line.append(10)
        var sent = 0, empty = true
        do {
          let reply = try pipe.exchange(Data(), limit: limit, failure: Fixture.rejected) { _, event in
            try require(event == POLLIN && sent < size, "Unexpected wait")
            if empty { empty = false; return }
            let end = min(sent + 4093, size)
            try output.fileHandleForWriting.write(contentsOf: line[sent..<end])
            sent = end
          }
          try require(size <= limit && reply == line, "Incorrect reply length or bytes")
        } catch Fixture.rejected {
          try require(size > limit, "Rejected a reply within the bound")
        }
      }
    }
    print("Offline environments, descriptors, 14 fragmented replies and 10 deadline boundaries passed.")
  }

  @MainActor static func interrupt(_ runner: LiveReason, model: URL, prompt: String) async throws {
    let task = Task { try await runner.generate(directory: model, system: "", prompt: prompt, maxTokens: 1024) }
    try await Task.sleep(for: .milliseconds(120))
    do {
      _ = try await LiveReason().generate(directory: model, system: "", prompt: "Busy")
      throw Failure(description: "Concurrency guard missing")
    } catch LiveReason.Failure.busy {}
    let start = ContinuousClock.now
    task.cancel()
    do {
      _ = try await task.value
      throw Failure(description: "Cancellation lost")
    } catch is CancellationError {
      let duration = start.duration(to: .now)
      try require(duration < .seconds(1), "Slow cancellation")
      print("Cancellation acknowledged in", duration)
    }
  }

  @MainActor static func reason(_ runner: LiveReason, model: URL, fixtures: URL) async throws {
    let system = "You are an offline planner. Never use tools. Answer concisely in exactly the requested format. For JSON output, start with { and end with }. Never include Markdown or code fences."
    let ready = "Read the blue status box in the image. Return its text only."
    let plan = """
      Goal: open Safari and focus the current URL bar. Choose from these allowed actions: Open Safari, Focus URL bar, Open Finder. Return only JSON {"steps":["...","..."]} with the two selected action names in their execution order.
      """
    var matched = 0
    for (label, prompt, image, expected) in [
      ("text", #"Return exactly this JSON object: {"next":"observe"}"#, nil, "nextobserve"),
      ("vision", ready, "fixture.jpeg", "readyorchid725"),
      ("vision_warm", ready, "fixture.jpeg", "readyorchid725"),
      ("vision_png", ready, "fixture.png", "readyorchid725"),
      ("plan", plan, nil, "stepsopensafarifocusurlbar"),
      ("concise", "Does a pending request qualify as complete? Reply only YES or NO.", nil, "no")
    ] {
      let bytes = try image.map { try Data(contentsOf: fixtures.appending(path: $0)) }
      let start = ContinuousClock.now
      var first: Duration?
      var last = ""
      var updates = 0
      let result: String
      if let bytes {
        result = try await runner.generate(directory: model, system: system, prompt: prompt, image: bytes,
          maxTokens: 128, keepWarm: true) { text in
          if first == nil && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            first = start.duration(to: .now)
          }
          last = text
          updates += 1
        }
        guard let first else { throw Failure(description: "No visible model preview") }
        try require(last.trimmingCharacters(in: .whitespacesAndNewlines) == result, "Preview differs from final")
        print(label, "first visible preview", first, "updates", updates)
      } else {
        result = try await runner.generate(directory: model, system: system, prompt: prompt, maxTokens: 128)
      }
      let correct = result.lowercased().filter({ $0.isLetter || $0.isNumber }) == expected
      guard let stats = runner.lastSample else { throw Failure(description: "No model measurements") }
      print(label, correct ? "matched" : "unmatched", start.duration(to: .now), stats)
      if correct { matched += 1 }
      else { print("Synthetic response", result.debugDescription) }
    }
    try require(matched == 6, "Failed one or more synthetic model prompts")
  }
}
