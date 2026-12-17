import AVFoundation
import Accelerate
import FluidAudio
import Speech
import Synchronization

enum VoiceError: LocalizedError {
  case microphone, language, device, audio, missing
  var errorDescription: String? {
    switch self {
    case .microphone:
      "Allow microphone access in System Settings → Privacy & Security → Microphone."
    case .language: "US English speech recognition is unavailable on this Mac."
    case .device: "No input available. Check your microphone in Sound settings."
    case .audio: "Audio was interrupted. Check your input and try again."
    case .missing: "Download Parakeet V3 again to resume dictation."
    }
  }
}

struct Transcript {
  private var confirmed = ""
  private var partial = ""

  // A final segment can start later than its provisional version after a pause.
  mutating func update(_ words: String, final: Bool) {
    if final { confirmed += words }
    partial = final ? "" : words
  }
  // A stream ending with a provisional phrase needs a replay, not a
  // partial instruction. Keep provisional words confined to the editor.
  var completed: String? { partial.isEmpty ? text : nil }
  var text: String { (confirmed + partial).trimmingCharacters(in: .whitespacesAndNewlines) }
}

enum DictationAudio {
  static let rate = ASRConstants.sampleRate

  // Keep the 450 ms of context used by Handy's offline detector. This only
  // removes near-digital silence at the edges. Never splice out a spoken pause.
  static func utterance(_ samples: [Float]) -> [Float] {
    let frame = rate / 50  // 20 ms
    let context = rate * 450 / 1000
    return samples.withUnsafeBufferPointer { pcm in
      guard let start = pcm.baseAddress, pcm.count >= 3 * frame else { return [] }
      func active(_ index: Int) -> Bool {
        var low: Float = 0
        var high: Float = 0
        vDSP_minv(start + index, 1, &low, vDSP_Length(frame))
        vDSP_maxv(start + index, 1, &high, vDSP_Length(frame))
        // Ignore a constant offset and one bit of 16-bit dither, even on a muted input.
        return high - low > 2.0 / 32_768
      }
      var first = 0
      var end = pcm.count
      while first + frame <= end && !active(first) { first += frame }
      while end - frame >= first && !active(end - frame) { end -= frame }
      guard end - first >= 3 * frame else { return [] }
      let range = max(0, first - context)..<min(pcm.count, end + context)
      return range.count == samples.count ? samples : Array(pcm[range])
    }
  }

  // FluidAudio rejects less than 300 ms. Like Handy, pad very short utterances
  // in memory, never by leaving the microphone open after the stop gesture.
  static func modelInput(_ samples: [Float]) -> [Float] {
    guard !samples.isEmpty, samples.count < rate else { return samples }
    var padded = samples
    padded.append(contentsOf: repeatElement(0, count: rate * 5 / 4 - samples.count))
    return padded
  }
}

actor SecondPass {
  // FluidAudio writes the repository (including partial files) under the
  // parent of its destination. Keep that whole tree private to Sidekick.
  static var ownedModels: URL {
    URL.applicationSupportDirectory.appending(path: "Sidekick/Models/Parakeet", directoryHint: .isDirectory)
      .appending(path: AsrModels.defaultCacheDirectory(for: .v3).lastPathComponent, directoryHint: .isDirectory)
  }

  // FluidAudio has shipped both folder names for Parakeet V3. Load a
  // complete existing cache in place without renaming another app's files.
  static var localModels: URL? {
    if AsrModels.modelsExist(at: ownedModels, version: .v3) { return ownedModels }
    let preferred = AsrModels.defaultCacheDirectory()
    if AsrModels.modelsExist(at: preferred) { return preferred }
    let other = preferred.deletingLastPathComponent().appending(path: "parakeet-tdt-0.6b-v3-coreml")
    let files = ["parakeet_vocab.json"] + ["Encoder", "Decoder", "JointDecisionv3", "Preprocessor"]
      .flatMap { name in ["coremldata.bin", "model.mil", "weights/weight.bin"].map { name + ".mlmodelc/" + $0 } }
    return files.allSatisfy { FileManager.default.isReadableFile(atPath: other.appending(path: $0).path) } ? other : nil
  }

  private var model: AsrManager?
  func prepare(download: Bool, progress: ProgressHandler? = nil) async throws {
    try Task.checkCancellation()
    if model != nil { return }
    let models: AsrModels
    if let directory = Self.localModels {
      models = try AsrModels.loadLocal(from: directory)
    } else if download {
      let destination = Self.ownedModels
      var root = destination.deletingLastPathComponent()
      // Never redirect a download through a pre-existing link into a shared cache.
      var component = destination
      while component.pathComponents.count > URL.applicationSupportDirectory.pathComponents.count {
        if (try? FileManager.default.destinationOfSymbolicLink(atPath: component.path)) != nil {
          throw CocoaError(.fileWriteNoPermission)
        }
        component = component.deletingLastPathComponent()
      }
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      var options = URLResourceValues()
      options.isExcludedFromBackup = true
      try? root.setResourceValues(options)
      models = try await AsrModels.downloadAndLoad(
        to: destination, version: .v3, progressHandler: progress)
    } else {
      throw VoiceError.missing
    }
    try Task.checkCancellation()
    model = AsrManager(models: models)
  }
  func decode(_ samples: [Float]) async throws -> String {
    try Task.checkCancellation()
    guard let model else { throw VoiceError.missing }
    guard !samples.isEmpty else { return "" }
    var state = try TdtDecoderState()
    let result = try await model.transcribe(
      DictationAudio.modelInput(samples), decoderState: &state)
    try Task.checkCancellation()
    return result.text.trimmingCharacters(in: .whitespacesAndNewlines)
  }
  func unload() async {
    let loaded = model
    model = nil
    await loaded?.cleanup()
  }
}

// Each converter belongs to one serial audio tap and carries resampling state across buffers.
final class Resampler {
  private let converter: AVAudioConverter
  private var scratch: AVAudioPCMBuffer?

  init(_ source: AVAudioFormat, _ destination: AVAudioFormat) throws {
    guard let c = AVAudioConverter(from: source, to: destination) else { throw VoiceError.audio }
    converter = c
    c.primeMethod = .none
    if source.sampleRate != destination.sampleRate {
      c.sampleRateConverterQuality = AVAudioQuality.max.rawValue
    }
    // Without downmix AVAudioConverter can silently discard the second microphone channel.
    if source.channelCount > 1 && destination.channelCount == 1 { c.downmix = true }
  }

  func convert(_ input: AVAudioPCMBuffer) throws -> AVAudioPCMBuffer {
    guard input.format == converter.inputFormat else { throw VoiceError.audio }
    let format = converter.outputFormat
    let count = ceil(Double(input.frameLength) * format.sampleRate / input.format.sampleRate)
    guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(count) + 32)
    else { throw VoiceError.audio }
    var cursor: AVAudioFrameCount = 0
    var error: NSError?
    let status = converter.convert(to: output, error: &error) { requested, flag in
      let remaining = input.frameLength - cursor
      guard remaining > 0, requested > 0 else {
        flag.pointee = .noDataNow
        return nil
      }
      flag.pointee = .haveData
      if cursor == 0 && requested >= remaining {
        cursor = remaining
        return input
      }
      // A 100 ms tap at 48 kHz can exceed a single 4,096-frame request. Supplying
      // it all at once can leave the converter reading a reused tap buffer later.
      let frames = min(remaining, requested)
      if (scratch?.frameCapacity ?? 0) < frames {
        scratch = AVAudioPCMBuffer(pcmFormat: input.format, frameCapacity: frames)
      }
      guard let scratch else {
        flag.pointee = .noDataNow
        return nil
      }
      scratch.frameLength = frames
      let source = UnsafeMutableAudioBufferListPointer(input.mutableAudioBufferList)
      let target = UnsafeMutableAudioBufferListPointer(scratch.mutableAudioBufferList)
      let stride = Int(input.format.streamDescription.pointee.mBytesPerFrame)
      for channel in source.indices {
        guard let src = source[channel].mData, let dst = target[channel].mData else {
          flag.pointee = .noDataNow
          return nil
        }
        dst.copyMemory(from: src + Int(cursor) * stride, byteCount: Int(frames) * stride)
      }
      cursor += frames
      return scratch
    }
    if status == .error || cursor != input.frameLength {
      throw error ?? VoiceError.audio as NSError
    }
    return output
  }
}

// Preview runs independently. Its startup must never gate the microphone or Parakeet.
final class LivePreview {
  enum Mode { case warmup, live, replay }
  private enum Recognizer {
    case dictation(DictationTranscriber)
    case speech(SpeechTranscriber)

    var module: any SpeechModule {
      switch self {
      case .dictation(let dictation): dictation
      case .speech(let speech): speech
      }
    }
  }
  private let analyzer: SpeechAnalyzer
  private let recognizer: Recognizer
  private let format: AVAudioFormat

  // The installed dictation module streams word by word. Keep the regular
  // transcriber for complete replays and Macs without dictation assets.
  private static func choose(_ mode: Mode) async throws -> Recognizer {
    let language = Locale(identifier: "en_US")
    if mode != .replay,
      let locale = await DictationTranscriber.supportedLocale(equivalentTo: language),
      await DictationTranscriber.installedLocales.contains(locale)
    {
      let dictation = DictationTranscriber(
        locale: locale, contentHints: [], transcriptionOptions: [],
        reportingOptions: [.volatileResults], attributeOptions: [])
      return .dictation(dictation)
    }
    guard SpeechTranscriber.isAvailable,
      let locale = await SpeechTranscriber.supportedLocale(equivalentTo: language)
    else { throw VoiceError.language }
    let speech = SpeechTranscriber(
      locale: locale, transcriptionOptions: [],
      reportingOptions: mode == .replay ? [.volatileResults] : [.volatileResults, .fastResults],
      attributeOptions: [])
    if let request = try await AssetInventory.assetInstallationRequest(supporting: [speech]) {
      guard mode != .warmup else { throw VoiceError.language }
      try Task.checkCancellation()
      try await request.downloadAndInstall()
    }
    return .speech(speech)
  }

  init(mode: Mode = .live) async throws {
    try Task.checkCancellation()
    recognizer = try await Self.choose(mode)
    try Task.checkCancellation()
    let module = recognizer.module
    guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module])
    else { throw VoiceError.language }
    self.format = format
    analyzer = SpeechAnalyzer(
      modules: [module], options: .init(priority: .userInitiated, modelRetention: .whileInUse))
    try await analyzer.prepareToAnalyze(in: format)
    try Task.checkCancellation()
  }

  // With live text off, replay the single retained recording only if Parakeet
  // fails. Queue small offsets, not a second copy of a five-minute recording.
  func transcribe(_ samples: [Float],
                  update: @escaping @Sendable (String, Bool) -> Void = { _, _ in }) async throws -> String {
    let chunk = DictationAudio.rate / 2
    let offsets = AsyncStream<Int> { continuation in
      for index in stride(from: 0, to: samples.count, by: chunk) { continuation.yield(index) }
      continuation.finish()
    }
    let buffers = offsets.map { index -> AVAudioPCMBuffer in
      try Task.checkCancellation()
      let count = min(chunk, samples.count - index)
      guard
        let buffer = AVAudioPCMBuffer(
          pcmFormat: Capture.format, frameCapacity: AVAudioFrameCount(count)),
        let channel = buffer.floatChannelData?[0]
      else { throw VoiceError.audio }
      buffer.frameLength = AVAudioFrameCount(count)
      try samples.withUnsafeBufferPointer { pcm in
        guard let first = pcm.baseAddress else { throw VoiceError.audio }
        channel.update(from: first + index, count: count)
      }
      return buffer
    }
    return try await transcribe(buffers, update: update)
  }

  func transcribe<Buffers: AsyncSequence & Sendable>(
    _ buffers: Buffers,
    update: @escaping @Sendable (String, Bool) -> Void
  ) async throws -> String where Buffers.Element == AVAudioPCMBuffer {
    let converter = Mutex(try Resampler(Capture.format, format))
    let inputs = buffers.compactMap { buffer -> AnalyzerInput? in
      try Task.checkCancellation()
      let converted = try converter.withLock { try $0.convert(buffer) }
      return converted.frameLength > 0 ? AnalyzerInput(buffer: converted) : nil
    }
    let reader = Task {
      var transcript = Transcript()
      func emit(_ text: AttributedString, _ final: Bool) throws {
        try Task.checkCancellation()
        transcript.update(String(text.characters), final: final)
        update(transcript.text, final)
      }
      switch recognizer {
      case .dictation(let module):
        for try await result in module.results { try emit(result.text, result.isFinal) }
      case .speech(let module):
        for try await result in module.results { try emit(result.text, result.isFinal) }
      }
      guard let completed = transcript.completed else { throw VoiceError.audio }
      return completed
    }
    do {
      _ = try await analyzer.analyzeSequence(inputs)
      try Task.checkCancellation()
      try await analyzer.finalizeAndFinishThroughEndOfInput()
      let result = try await reader.value
      try Task.checkCancellation()
      return result
    } catch {
      reader.cancel()
      await analyzer.cancelAndFinishNow()
      throw error
    }
  }
}

// Count actual audio duration, not main-queue callback spacing. Meter levels
// are sqrt(5 * RMS), so the start and release gates are about -43 and -51 dBFS.
struct LiveEndpoint {
  private var voiced: TimeInterval = 0
  private var quiet: TimeInterval = 0
  private var completed = false
  var hasVoice: Bool { voiced > 0 }

  mutating func ingest(level: Double, duration: TimeInterval) -> Bool {
    guard !completed, duration.isFinite, duration > 0 else { return false }
    if level >= 0.19 {
      voiced += duration
      quiet = 0
    } else if level < 0.12 {
      quiet += duration
      if voiced < 0.30 && quiet >= 0.20 { voiced = 0 }
      if voiced >= 0.30 && quiet >= 1.25 { completed = true }
    } else {
      quiet = 0
    }
    return completed
  }
}

final class Capture {
  static let maximumSeconds = 300
  static let format = AVAudioFormat(
    standardFormatWithSampleRate: Double(DictationAudio.rate), channels: 1)!
  let engine = AVAudioEngine()
  // Bound the startup backlog if speech assets are unavailable or slow to load.
  private static func makePipe() -> (
    stream: AsyncThrowingStream<AVAudioPCMBuffer, Error>,
    continuation: AsyncThrowingStream<AVAudioPCMBuffer, Error>.Continuation
  ) {
    AsyncThrowingStream.makeStream(bufferingPolicy: .bufferingOldest(256))
  }
  private(set) var pipe = Capture.makePipe()
  private let preview: Bool
  private var converter: Resampler?
  private var tapped = false
  private var stopped = false
  private var samples = [Float]()
  private var failed = false
  private let lock = NSLock()

  init(preview: Bool = true) {
    self.preview = preview
    if !preview { pipe.continuation.finish() }
    // Reserve virtual capacity once. Growing the array on the tap thread can
    // copy many MB midway through a long recording. Leave room for a final tap.
    samples.reserveCapacity(DictationAudio.rate * (Self.maximumSeconds + 1))
  }

  // A manual correction commits the visible words. Switch both recognizers
  // to the same new audio boundary without interrupting the microphone.
  @MainActor func continueAfterEdit() {
    let next = Self.makePipe()
    let previous = lock.withLock {
      let previous = pipe.continuation
      pipe = next
      samples.removeAll(keepingCapacity: true)
      return previous
    }
    previous.finish()
  }

  // Split a completed utterance atomically. The tap and converter stay running
  // while the previous turn is being recognized or acted on.
  @MainActor func nextTurn() throws -> [Float] {
    let next = Self.makePipe()
    if !preview { next.continuation.finish() }
    var buffer: [Float] = []
    buffer.reserveCapacity(DictationAudio.rate * (Self.maximumSeconds + 1))
    let previous = try lock.withLock {
      guard !failed, !stopped else { throw VoiceError.audio }
      let old = pipe.continuation
      pipe = next
      swap(&samples, &buffer)
      return old
    }
    previous.finish()
    return buffer
  }

  // Avoid decoding minutes of ambient sound before a short command. Keep a
  // second of pre-roll for quiet consonants, trimming at most once per second.
  @MainActor func trimWaitingAudio() {
    lock.withLock {
      if samples.count > DictationAudio.rate * 2 {
        samples.removeFirst(samples.count - DictationAudio.rate)
      }
    }
  }

  @MainActor func start(level: @escaping @Sendable (Double, TimeInterval) -> Void) throws {
    let node = engine.inputNode
    let source = node.inputFormat(forBus: 0)
    guard source.sampleRate > 0, source.channelCount > 0 else { throw VoiceError.device }
    do {
      try installTap(on: node, level: level)
      tapped = true
      try engine.start()
    } catch {
      stop()
      throw VoiceError.device
    }
  }

  // Construct the callback outside MainActor. AVAudioEngine calls it on its tap thread.
  private func installTap(
    on node: AVAudioNode, level: @escaping @Sendable (Double, TimeInterval) -> Void
  ) throws {
    #if compiler(>=6.4)
      if #available(macOS 27, *) {
        // The throwing API handles a device disappearing during installation.
        try node.installAudioTap(onBus: 0, bufferSize: 1024, format: nil) { [weak self] input, _ in
          guard let self else { return }
          let buffer = AVAudioPCMBuffer(copying: input)
          level((try? append(buffer)) ?? -1, Double(buffer.frameLength) / buffer.format.sampleRate)
        }
        return
      }
    #endif
    node.installTap(onBus: 0, bufferSize: 1024, format: nil) { [weak self] input, _ in
      guard let self else { return }
      level((try? append(input)) ?? -1, Double(input.frameLength) / input.format.sampleRate)
    }
  }

  @discardableResult
  func append(_ input: AVAudioPCMBuffer) throws -> Double {
    try lock.withLock {
      guard !stopped, !failed, input.frameLength > 0 else { return 0 }
      do {
        // The converter may delay the final frames past stop. Check float input
        // before conversion so even a corrupt tail invalidates the recording.
        if let channels = input.floatChannelData {
          let frames = Int(input.frameLength)
          let stride = input.stride
          for channel in 0..<Int(input.format.channelCount) {
            let data = channels[channel]
            for i in 0..<frames where !data[i * stride].isFinite {
              throw VoiceError.audio
            }
          }
        }
        // The format reported before engine.start() can differ from the first
        // delivered buffer. Bind once to the actual stream, then keep its state.
        if converter == nil { converter = try Resampler(input.format, Self.format) }
        guard let converter else { throw VoiceError.audio }
        let buffer = try converter.convert(input)
        guard buffer.frameLength > 0 else { return 0 }
        guard let channel = buffer.floatChannelData?[0] else { throw VoiceError.audio }
        var rms: Float = 0
        vDSP_rmsqv(channel, 1, &rms, vDSP_Length(buffer.frameLength))
        guard rms.isFinite else { throw VoiceError.audio }
        samples.append(
          contentsOf: UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
        if preview, case .dropped = pipe.continuation.yield(buffer) {
          // Never accept an incomplete preview as a final transcription.
          pipe.continuation.finish(throwing: VoiceError.audio)
        }
        return min(1, sqrt(Double(rms) * 5))
      } catch {
        failed = true
        throw error
      }
    }
  }

  @MainActor func stop() {
    if tapped {
      engine.inputNode.removeTap(onBus: 0)
      engine.stop()
      tapped = false
    }
    lock.withLock { stopped = true }
    pipe.continuation.finish()
  }

  func audio() throws -> [Float] {
    let recording = try lock.withLock {
      if failed { throw VoiceError.audio }
      return samples
    }
    return DictationAudio.utterance(recording)
  }
}
