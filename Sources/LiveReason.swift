import Darwin
import Foundation
import ImageIO
import Synchronization

/// One local, tool-free MLX worker at a time. The host validates all proposed
/// actions against its authorization. A generated string never executes itself.
@MainActor final class LiveReason {
  enum Failure: LocalizedError {
    case busy, invalid, unavailable, timeout, inference, truncated
    var errorDescription: String? {
      switch self {
      case .busy: "A local reasoning request is already running."
      case .invalid: "Check the local prompt, image and token limits."
      case .unavailable: "The bundled local model worker is unavailable."
      case .timeout: "Local reasoning took too long."
      case .inference: "The local model could not complete the request."
      case .truncated: "The local model reached its response limit."
      }
    }
  }
  /// The brain can leave token counts and peak memory unknown; only it
  /// reports `queueMS`.
  struct Sample: Decodable, Sendable {
    let inputTokens: Int?
    let outputTokens: Int?
    let peakMiB: Int?
    var queueMS: Int? = nil
    let firstMS: Int?
    let totalMS: Int
  }
  struct Question: Sendable {
    let directory: URL
    let system: String
    let prompt: String
    let image: Data?
    let maxTokens: Int
    let partial: (@Sendable (String) -> Void)?
  }
  /// Asks the planner brain that already holds this model, so a question
  /// never loads a second copy. It throws `Failure.unavailable` when that
  /// brain cannot answer (none, another model, no connection); then
  /// `releaseBrain` frees the brain's model and the worker answers.
  /// Cancelling it closes the brain's socket, which stops the model.
  var brain: (@MainActor (Question) async throws -> (String, Sample))?
  var releaseBrain: (@MainActor () -> Void)?
  /// Whether the brain, not the worker, gave `lastSample`.
  private(set) var answeredByBrain = false
  private(set) var lastSample: Sample?
  private let id = UUID()
  private static var owner: UUID?
  private static var worker: ReasonWorker?
  private static var active: ReasonWorker?
  private static var asking: Task<(String, Sample), Error>?
  private static var idle: Task<Void, Never>?

  /// Start the worker before speech ends. It can accept a request while it
  /// warms up without consuming a model turn or occupying the busy slot.
  func prepare(directory: URL) {
    guard directory.isFileURL, brain == nil, Self.worker == nil, Self.active == nil, Self.asking == nil,
          let worker = try? ReasonWorker(directory: directory, warm: true) else { return }
    Self.worker = worker
    Self.owner = id
    DispatchQueue.global(qos: .userInitiated).async { try? worker.start() }
  }

  /// The model takes at most 1280x960. Shrink once here: both Python paths
  /// pass a picture that already fits through without decoding it again.
  nonisolated static func fitted(_ image: Data) -> Data {
    guard let source = CGImageSourceCreateWithData(image as CFData, nil),
          let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
          let w = info[kCGImagePropertyPixelWidth] as? Double, let h = info[kCGImagePropertyPixelHeight] as? Double,
          w * h <= 25_000_000, w > 1280 || h > 960 else { return image }
    let edge = Int(max(w, h) * min(1280 / w, 960 / h))
    let bytes = NSMutableData()
    guard let small = CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: edge] as CFDictionary),
          let output = CGImageDestinationCreateWithData(bytes, "public.jpeg" as CFString, 1, nil) else { return image }
    CGImageDestinationAddImage(output, small, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
    return CGImageDestinationFinalize(output) ? bytes as Data : image
  }

  /// A streamed answer that hits its token limit returns what was already
  /// shown, marked as cut short. Without `onPartial` it throws `truncated`.
  func generate(directory: URL, system: String, prompt: String, image: Data? = nil,
    maxTokens: Int = 256, keepWarm: Bool = false, onPartial: (@MainActor (String) -> Void)? = nil) async throws -> String {
    try Task.checkCancellation()
    guard directory.isFileURL, !prompt.isEmpty, system.utf8.count + prompt.utf8.count <= 32_768,
      image.map({ (1...6_291_456).contains($0.count) }) ?? true, (1...1024).contains(maxTokens)
    else { throw Failure.invalid }
    guard Self.active == nil, Self.asking == nil else { throw Failure.busy }
    Self.idle?.cancel()
    lastSample = nil
    answeredByBrain = false
    var written = ""
    if let brain {
      // One copy of the model: an idle worker goes before the brain is asked.
      if Self.worker != nil { Self.release() }
      // The socket emits cumulative previews off the main actor. Keep only
      // the latest and drain before publishing the final answer.
      let (updates, sink) = AsyncStream.makeStream(of: String.self, bufferingPolicy: .bufferingNewest(1))
      let emit: @Sendable (String) -> Void = { text in sink.yield(text) }
      let partial = onPartial == nil ? nil : emit
      let call = Task {
        defer { sink.finish() }
        let small = if let image { await Task.detached(priority: .userInitiated) { Self.fitted(image) }.value } else { image }
        try Task.checkCancellation()
        return try await brain(Question(directory: directory, system: system, prompt: prompt, image: small,
          maxTokens: maxTokens, partial: partial))
      }
      Self.asking = call
      Self.owner = id
      do {
        let (text, stats) = try await withTaskCancellationHandler {
          for await preview in updates {
            guard !Task.isCancelled, !call.isCancelled, Self.asking == call else { break }
            written = preview
            onPartial?(preview)
          }
          return try await call.value
        } onCancel: { call.cancel() }
        guard Self.asking == call, !call.isCancelled else { throw CancellationError() }
        Self.asking = nil
        try Task.checkCancellation()
        lastSample = stats
        answeredByBrain = true
        return text
      } catch Failure.unavailable where !call.isCancelled {
        if Self.asking == call { Self.asking = nil }
        // The brain's model goes before the worker loads its own.
        releaseBrain?()
        written = ""
        try Task.checkCancellation()
      } catch Failure.truncated where Self.asking == call && !call.isCancelled && !written.isEmpty {
        Self.asking = nil
        try Task.checkCancellation()
        answeredByBrain = true
        return written + " …"
      } catch {
        if Self.asking == call { Self.asking = nil }
        if call.isCancelled { throw CancellationError() }
        throw error
      }
    }
    if Self.worker?.directory != directory || Self.worker?.running == false { Self.release() }
    let current = try Self.worker ?? ReasonWorker(directory: directory)
    Self.worker = current
    Self.active = current
    Self.owner = id
    defer { if Self.active === current { Self.active = nil } }
    do {
      let request = ReasonWorker.Request(system: system, prompt: prompt, image: image,
        maxTokens: maxTokens, stream: onPartial != nil)
      var text: String, stats: Sample?
      do {
        (text, stats) = try await current.generate(request) { partial in
          guard !Task.isCancelled, Self.worker === current else { return }
          written = partial
          onPartial?(partial)
        }
      } catch Failure.truncated where !written.isEmpty {
        (text, stats) = (written + " …", nil)
      }
      try Task.checkCancellation()
      guard Self.worker === current else { throw CancellationError() }
      lastSample = stats
      // A listening session releases its warm worker on stop or memory pressure.
      if keepWarm { Self.idle = nil; return text }
      Self.idle = Task { @MainActor [weak current] in
        do { try await Task.sleep(for: .seconds(60), tolerance: .milliseconds(100)) } catch { return }
        if !Task.isCancelled && Self.worker === current && Self.active == nil { Self.release() }
      }
      return text
    } catch {
      guard Self.worker === current else { throw CancellationError() }
      Self.release()
      try Task.checkCancellation()
      throw error
    }
  }

  func stop() {
    if Self.owner == id { Self.release() }
  }

  private static func release() {
    idle?.cancel()
    idle = nil
    owner = nil
    active = nil
    asking?.cancel()
    asking = nil
    worker?.stop()
    worker = nil
  }
}

/// The limits macOS enforces on a local model process: no network, no child
/// processes, and none of the user's files (scripts/model-sandbox.sb).
/// sandbox-exec replaces itself with the command, so its pid is the model's.
enum ModelSandbox {
  static let launcher = "/usr/bin/sandbox-exec"
  /// A confined Python resolves its folder at import, so it needs one it may read.
  static let folder = URL(fileURLWithPath: "/")
  /// The model processes' own folder in the user's cache folder. They switch
  /// to it when they start (private_cache), so Metal keeps its shaders there.
  static let cacheVariable = "SIDEKICK_MODEL_CACHE"
  static let cacheName = "com.rarecreaturesllc.inputmethod.sidekick.model"

  /// The command that runs `executable` confined, or nil when the profile or
  /// a needed path is missing. A caller must then start nothing.
  static func command(resources: URL, model: URL, executable: String, arguments: [String],
                      script: URL? = nil, server: Bool = false, data: URL? = nil, cache: URL? = nil,
                      state: URL? = nil, config: URL? = nil,
                      audio: URL? = nil) -> (executable: String, arguments: [String])? {
    let profile = resources.appending(path: "model-sandbox.sb")
    guard FileManager.default.isExecutableFile(atPath: launcher),
      let profilePath = canonical(profile), let runtime = canonical(resources.appending(path: "brain")),
      let modelPath = canonical(model), let shaders = shaderFolder() else { return nil }
    var values = ["RUNTIME": runtime, "MODEL": modelPath, "SERVER": server ? "1" : "0", "SHADERS": shaders]
    // An unused path gets a place that never exists.
    for (name, url) in [("SCRIPT", script), ("DATA", data), ("CACHE", cache), ("STATE", state),
                        ("CONFIG", config), ("AUDIO", audio)] {
      guard let url else { values[name] = "/var/empty/sidekick-unused"; continue }
      guard let path = canonical(url) else { return nil }
      values[name] = path
    }
    let parameters = values.sorted { $0.key < $1.key }.flatMap { ["-D", "\($0.key)=\($0.value)"] }
    return (launcher, ["-f", profilePath] + parameters + [executable] + arguments)
  }

  private static func shaderFolder() -> String? {
    var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
    let length = confstr(_CS_DARWIN_USER_CACHE_DIR, &buffer, buffer.count)
    guard length > 0, length <= buffer.count else { return nil }
    let folder = URL(fileURLWithPath: String(cString: buffer)).appending(path: cacheName)
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                             attributes: [.posixPermissions: 0o700])
    return canonical(folder)
  }

  /// The path the kernel checks: links followed, /private kept.
  private static func canonical(_ url: URL) -> String? {
    guard let resolved = realpath(url.path, nil) else { return nil }
    defer { free(resolved) }
    return String(cString: resolved)
  }
}

/// Shared offline MLX transport. The caller owns startup, deadlines, cancellation
/// and termination. This file also builds independently for the IPC fixtures.
struct OfflineModelPipe: Sendable {
  let child = Process()
  private let input = Pipe()
  private let output = Pipe()

  init(script: String, directory: URL, failure: Error) throws {
    guard let resources = Bundle.main.resourceURL else { throw failure }
    let program = resources.appending(path: script)
    guard let command = ModelSandbox.command(resources: resources, model: directory,
      executable: resources.appending(path: "brain/python/bin/python3").path,
      arguments: ["-IB", program.path, directory.path], script: program) else { throw failure }
    child.executableURL = URL(fileURLWithPath: command.executable)
    child.arguments = command.arguments
    child.currentDirectoryURL = ModelSandbox.folder
    var env = ProcessInfo.processInfo.environment.filter {
      ["PATH", "HOME", "TMPDIR", "LANG", "USER", "LOGNAME"].contains($0.key)
    }
    env["HF_HUB_OFFLINE"] = "1"
    env["TRANSFORMERS_OFFLINE"] = "1"
    env["HF_HUB_DISABLE_TELEMETRY"] = "1"
    env[ModelSandbox.cacheVariable] = ModelSandbox.cacheName
    child.environment = env
    child.standardInput = input
    child.standardOutput = output
    child.standardError = FileHandle.nullDevice
    let writer = input.fileHandleForWriting.fileDescriptor
    guard fcntl(writer, F_SETNOSIGPIPE, 1) == 0 else { throw failure }
    for fd in [writer, output.fileHandleForReading.fileDescriptor] {
      let flags = fcntl(fd, F_GETFL)
      guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else { throw failure }
    }
  }

  // Keep synchronous pipe waits off the cooperative executor. Each service
  // keeps its own cancellation policy, including which processes to stop.
  static func blocking<T: Sendable>(_ work: @escaping @Sendable () throws -> T,
    onCancel: @escaping @Sendable () -> Void) async throws -> T {
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        DispatchQueue.global(qos: .userInitiated).async { continuation.resume(with: Result(catching: work)) }
      }
    } onCancel: { onCancel() }
  }

  // Recheck the caller's deadline after poll so delayed wakes cannot admit late replies.
  func exchange(_ payload: Data, limit: Int, failure: Error, closed: Error? = nil,
                cancelFD: Int32 = -1, consume: (Data) throws -> Bool = { _ in false },
                remaining: () throws -> Int32) throws -> Data {
    var fds = [pollfd(), pollfd(fd: cancelFD, events: Int16(POLLIN), revents: 0)]
    return try exchange(payload, limit: limit, failure: failure, consume: consume) { fd, events in
      fds[0] = pollfd(fd: fd, events: Int16(events), revents: 0)
      while true {
        let ready = poll(&fds, cancelFD < 0 ? 1 : 2, try remaining())
        if ready == 0 || (ready < 0 && errno == EINTR) { continue }
        guard ready > 0 else { throw failure }
        if fds[1].revents != 0 { throw CancellationError() }
        _ = try remaining()
        guard fds[0].revents & fds[0].events != 0 else { throw closed ?? failure }
        return
      }
    }
  }

  func exchange(_ payload: Data, limit: Int, failure: Error,
                consume: (Data) throws -> Bool = { _ in false }, wait: (Int32, Int32) throws -> Void) throws -> Data {
    let writer = input.fileHandleForWriting.fileDescriptor
    let reader = output.fileHandleForReading.fileDescriptor
    try payload.withUnsafeBytes { bytes in
      var offset = 0
      while offset < bytes.count {
        try wait(writer, POLLOUT)
        let n = Darwin.write(writer, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
        if n > 0 { offset += n }
        else if n == 0 || (errno != EAGAIN && errno != EINTR) { throw failure }
      }
    }
    var line = Data()
    return try withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 4096) { buffer in
      while line.count < limit {
        try wait(reader, POLLIN)
        let count = Darwin.read(reader, buffer.baseAddress!, min(buffer.count, limit - line.count))
        if count < 0 && (errno == EAGAIN || errno == EINTR) { continue }
        guard count > 0 else { throw failure }
        // A read can contain several deltas and part or all of the final record.
        var start = 0
        for i in 0..<count where buffer[i] == 10 {
          line.append(buffer.baseAddress!.advanced(by: start), count: i + 1 - start)
          if try !consume(line) {
            guard i + 1 == count else { throw failure }
            return line
          }
          line.removeAll(keepingCapacity: true)
          start = i + 1
        }
        line.append(buffer.baseAddress!.advanced(by: start), count: count - start)
      }
      throw failure
    }
  }
}

private final class ReasonWorker: Sendable {
  typealias Failure = LiveReason.Failure
  struct Request: Encodable, Sendable {
    let system: String
    let prompt: String
    let image: Data?
    let maxTokens: Int
    let stream: Bool
  }
  private struct Reply: Decodable {
    let delta: String?
    let text: String?
    let error: String?
  }
  let directory: URL
  private let pipe: OfflineModelPipe
  private var child: Process { pipe.child }
  // Closing this pipe wakes a blocked read immediately, without waiting for
  // the model's Metal allocations to wind down or a periodic poll to fire.
  private let cancellation = Pipe()
  private let stopped = Mutex(false)
  var running: Bool {
    stopped.withLock { !$0 && (child.processIdentifier <= 0 || child.isRunning) }
  }

  init(directory: URL, warm: Bool = false) throws {
    self.directory = directory
    pipe = try OfflineModelPipe(script: "live-reason.py", directory: directory, failure: Failure.unavailable)
    if warm { pipe.child.arguments?.append("--warm") }
  }

  func start() throws {
    try stopped.withLock { flag in
      if flag { throw CancellationError() }
      if !child.isRunning {
        guard child.processIdentifier <= 0 else { throw Failure.unavailable }
        do { try child.run() } catch { throw Failure.unavailable }
      }
    }
  }

  deinit { stop() }

  func stop() {
    stopped.withLock { flag in
      guard !flag else { return }
      flag = true
      try? cancellation.fileHandleForWriting.close()
      if child.isRunning {
        let pid = child.processIdentifier
        if pid > 1 { kill(getpgid(pid) == pid ? -pid : pid, SIGKILL) }
      }
    }
  }

  @MainActor func generate(_ request: Request, onPartial: (String) -> Void) async throws -> (String, LiveReason.Sample) {
    guard request.stream else { return try await run(request, updates: nil) }
    // Only the newest cumulative preview matters if rendering falls behind.
    let (updates, sink) = AsyncStream.makeStream(of: String.self, bufferingPolicy: .bufferingNewest(1))
    async let result = run(request, updates: sink)
    for await text in updates {
      try Task.checkCancellation()
      onPartial(text)
    }
    return try await result
  }

  private func run(_ request: Request, updates: AsyncStream<String>.Continuation?) async throws -> (String, LiveReason.Sample) {
    defer { updates?.finish() }
    return try await OfflineModelPipe.blocking({ try self.exchange(request, updates: updates) }, onCancel: { self.stop() })
  }

  /// Process startup, JSON/base64 conversion and all pipe waits stay off
  /// MainActor. Never pass prompts or images in command-line arguments.
  private func exchange(_ request: Request, updates: AsyncStream<String>.Continuation?) throws -> (String, LiveReason.Sample) {
    let deadline = DispatchTime.now() + .seconds(90)
    try start()
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.withoutEscapingSlashes]
    var payload = try encoder.encode(Request(system: request.system, prompt: request.prompt,
      image: request.image.map(LiveReason.fitted), maxTokens: request.maxTokens, stream: request.stream))
    payload.append(10)
    let decoder = JSONDecoder()
    var preview = ""
    func consume(_ record: Data) throws -> Bool {
      guard let updates else { return false }
      guard let reply = try? decoder.decode(Reply.self, from: record) else { throw Failure.inference }
      guard let delta = reply.delta else { return false }
      guard !delta.isEmpty, reply.error == nil, reply.text == nil,
            preview.utf8.count + delta.utf8.count <= 32_768 else { throw Failure.inference }
      preview += delta
      updates.yield(preview)
      return true
    }
    let line = try pipe.exchange(payload, limit: 128 * 1024, failure: Failure.inference,
      closed: Failure.unavailable, cancelFD: cancellation.fileHandleForReading.fileDescriptor, consume: consume) {
      let now = DispatchTime.now()
      guard now < deadline else { throw Failure.timeout }
      return Int32((deadline.uptimeNanoseconds - now.uptimeNanoseconds) / 1_000_000) + 1
    }
    guard let reply = try? decoder.decode(Reply.self, from: line) else { throw Failure.inference }
    if reply.error == "length" { throw Failure.truncated }
    guard reply.delta == nil, reply.error == nil, let text = reply.text, !text.isEmpty,
      !request.stream || preview.trimmingCharacters(in: .whitespacesAndNewlines) == text,
      let sample = try? decoder.decode(LiveReason.Sample.self, from: line)
    else { throw Failure.inference }
    return (text, sample)
  }
}
