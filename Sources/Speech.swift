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
  static func utterance(_ samples: [Float], live: Bool = false) -> [Float] {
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
      if live {
        // A resampled DC step can ring at both edges of otherwise silent
        // audio. Require three adjacent changing windows somewhere in the turn.
        var run = 1, cursor = first + frame
        while cursor + frame <= end && run < 3 {
          run = active(cursor) ? run + 1 : 0
          cursor += frame
        }
        guard run == 3 else { return [] }
      }
      let range = max(0, first - context)..<min(pcm.count, end + context)
      return range.count == samples.count ? samples : Array(pcm[range])
    }
  }

  // One soft leading fragment, followed by a gap and a stronger onset.
  // Never splice, amplify or replace the audio used for the primary decode.
  static func detachedLead(_ pcm: [Float]) -> Range<Int>? {
    let n = rate / 50
    return pcm.withUnsafeBufferPointer { buffer in
      guard let p = buffer.baseAddress else { return nil }
      var first = -1, last = -1, active = 0
      var onset: Int?
      var peak = 0.0
      for i in 0..<min(350, pcm.count / n) {
        var sum: Float = 0, squares: Float = 0
        vDSP_sve(p + i*n, 1, &sum, vDSP_Length(n))
        vDSP_svesq(p + i*n, 1, &squares, vDSP_Length(n))
        let mean = Double(sum) / Double(n)
        let rms = sqrt(max(0, Double(squares) / Double(n) - mean * mean))
        guard rms >= 0.0029 else { continue }
        if first < 0 { first = i }
        if last >= 0 && i-last-1 >= 22 {
          guard i-last-1 <= 112, active >= 3 else { return nil }
          if onset == nil { onset = i }
          guard let onset, i - onset < 8 else { return nil }
          guard rms >= max(0.010, 2 * peak) else { continue }
          return max(0, first-8)*n..<min(pcm.count, (i+110)*n)
        }
        guard rms <= 0.018, i-first < 45 else { return nil }
        peak = max(peak, rms)
        last = i
        active += 1
      }
      return nil
    }
  }

  // A short control can start at the first frame in a trimmed tail. Give
  // the offline decoder onset context without changing a normal utterance.
  static func controlInput(_ tail: [Float]) -> [Float] {
    let samples = utterance(tail, live: true)
    guard !samples.isEmpty else { return [] }
    return [Float](repeating: 0, count: rate * 120 / 1000) + samples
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

  func reset() { converter.reset() }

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
      if (self.scratch?.frameCapacity ?? 0) < frames {
        self.scratch = AVAudioPCMBuffer(pcmFormat: input.format, frameCapacity: frames)
      }
      guard let scratch = self.scratch else {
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

// Meter the converted mono stream in fixed windows. Tap sizes vary by device.
// Exclude DC from the gate, but keep the original samples for both decoders.
struct MeterWindows {
  static let length = DictationAudio.rate / 50
  static let duration = Double(length) / Double(DictationAudio.rate)
  private var floor = 0.0
  private var observations = 0, hold = 0, silence = 0

  // The capture already holds a contiguous copy. Visit newly completed windows
  // once, including any partial window left by the previous tap. Automatic
  // turns and idle trims remove only whole windows. Manual edits reset both.
  mutating func process(_ samples: [Float], adding count: Int, gain: Double, into levels: inout [Double]) {
    let n = Self.length
    let first = (samples.count - count) / n, end = samples.count / n
    guard first < end else { return }
    levels.reserveCapacity(end - first)
    samples.withUnsafeBufferPointer { pcm in
      let start = pcm.baseAddress!
      for i in first..<end {
        let p = start + i * n
        var sum: Float = 0, squares: Float = 0
        vDSP_sve(p, 1, &sum, vDSP_Length(n))
        vDSP_svesq(p, 1, &squares, vDSP_Length(n))
        let mean = Double(sum) / Double(n)
        let rms = sqrt(max(0, Double(squares) / Double(n) - mean * mean))
        levels.append(level(min(1, sqrt(5 * gain * rms)), p, mean: Float(mean)))
      }
    }
  }

  // A fan can keep the endpoint open indefinitely. Learn only from similar,
  // low-energy windows without a distinct voice or a sharp keyboard impact.
  // Only the gate sees silence. Both decoders still receive the original PCM.
  private mutating func level(_ raw: Double, _ p: UnsafePointer<Float>, mean: Float) -> Double {
    // Learn across the release threshold. A background hovering around
    // 0.12 would otherwise repeatedly erase the estimate and block a cut.
    if raw < 0.10 {
      silence = min(9, silence + 1)
      if silence == 9 { observations = 0; floor = 0; hold = 0 }
      if observations == 4 && raw >= 0.075 { floor += 0.25 * (raw - floor) }
      return raw
    }
    silence = 0
    let (voiced, broad, peak) = Self.analyze(p, mean: mean)
    let impact = broad && peak > 0.39
    let steady = !voiced && peak < 0.55 && raw < 0.45 && (!impact || abs(raw - floor) < 0.2 * floor)
    if observations < 4 {
      if steady {
        if abs(raw - floor) > 0.36 * floor { observations = 0 }
        observations += 1
        floor += (raw - floor) / Double(observations)
      } else if voiced { observations = 0 }
      return observations == 4 ? 0 : raw
    }
    if voiced || (raw >= max(0.38, 1.4 * floor) && (!broad || raw > 0.6) && !impact) {
      // A single impulse plus its tail must fall short of a 120 ms control.
      // Extend to 100 ms of unvoiced syllables after a second voice window.
      hold = hold == 0 ? 3 : 5
      return raw
    }
    if steady || (raw <= 1.5 * floor && peak < 0.41) {
      floor += (raw - floor) * (raw > floor ? 0.35 : 0.16)
    }
    if hold > 0 { hold -= 1; return raw }
    return 0
  }

  // Test for a repeating waveform at 100–500 Hz. Relative second-difference
  // energy distinguishes broadband noise. A single 5 ms peak suggests impact.
  private static func analyze(_ p: UnsafePointer<Float>, mean: Float) -> (Bool, Bool, Float) {
    withUnsafeTemporaryAllocation(of: Float.self, capacity: length) { buffer in
      let centered = buffer.baseAddress!, step = length / 4
      var energy: Float = 0, peak: Float = 0, rough: Float = 0
      for start in stride(from: 0, to: length, by: step) {
        var bucket: Float = 0
        for i in start..<min(length, start + step) {
          let x = p[i] - mean
          centered[i] = x
          bucket += x * x
          if i >= 2 {
            let d = x - 2 * centered[i - 1] + centered[i - 2]
            rough += d * d
          }
        }
        energy += bucket
        peak = max(peak, bucket)
      }
      guard energy > 0 else { return (false, false, 0) }
      func correlation(_ lag: Int) -> Float {
        var dot: Float = 0
        vDSP_dotpr(centered, 1, centered + lag, 1, &dot, vDSP_Length(length - lag))
        return dot
      }
      let texture = rough / energy
      let voice = correlation(1) <= 0.984 * energy && (texture < 0.045 || (texture <= 1.5 &&
        stride(from: length / 10, through: length / 2, by: 2).contains {
          correlation($0) > 0.65 * energy * Float(length - $0) / Float(length)
        }))
      return (voice, texture > 1.25, peak / energy)
    }
  }
}

// Count actual audio duration, not main-queue callback spacing. Meter levels
// are sqrt(5 * RMS), so the start and release gates are about -43 and -51 dBFS.
struct LiveEndpoint {
  typealias LiveOwner = (turn: UUID?, operation: UUID, busy: Bool)
  enum MissedAction: Equatable { case cancelWork, revokeSpeech }

  static func missedAction(_ owner: LiveOwner, current: LiveOwner?, token: Int, generation: Int,
                           epoch: Int, currentEpoch: Int) -> MissedAction? {
    guard let current, owner == current, token == generation, epoch == currentEpoch else { return nil }
    return owner.busy ? .cancelWork : .revokeSpeech
  }

  // Short background bursts can decode as a hesitation. Apply this only
  // to an automatic microphone turn, never an edit or a longer request.
  static func isHesitation(_ text: String) -> Bool {
    guard text.utf8.count <= 40 else { return false }
    let parts = text.lowercased().split { $0.isWhitespace || $0.isPunctuation }
    if parts == ["oh", "yeah"] { return true }
    return parts.allSatisfy { ["oh", "ah", "uh", "um", "umm", "hmm", "mm", "mmm"].contains($0) }
  }

  // A cut after "do not" must not turn the immediate continuation into an
  // instruction. Bind the veto to capture order, even across queued decodes.
  struct NegativePrefix {
    private var pending: (generation: Int, segment: Int, limit: TimeInterval)?

    static func standalone(_ text: String) -> String? {
      guard text.utf8.count <= 40 else { return nil }
      var key = text.lowercased().replacingOccurrences(of: "’", with: "'")
      while let last = key.last, ".!,?… ".contains(last) { key.removeLast() }
      switch key {
      case "do not", "don't", "never", "please do not", "please don't": return key
      default: return nil
      }
    }

    // A second decode is evidence of a dropped negative only when every
    // remaining word matches the whole primary request in order.
    static func contradicts(_ request: String, replay: String) -> Bool {
      func words(_ text: String) -> [Substring] {
        text.lowercased().replacingOccurrences(of: "’", with: "'")
          .trimmingCharacters(in: CharacterSet(charactersIn: ".!,?… ")).split(whereSeparator: \.isWhitespace)
      }
      let primary = words(request), secondary = words(replay)
      let extra = secondary.count - primary.count
      guard !primary.isEmpty, (1...3).contains(extra),
            secondary.dropFirst(extra).elementsEqual(primary) else { return false }
      return standalone(secondary.prefix(extra).joined(separator: " ")) != nil
    }

    mutating func notice(_ text: String, token: Int, part: Int, next: Int,
                         automatic: Bool, onset: TimeInterval?, trailingQuiet: TimeInterval) -> String? {
      let owner = pending
      pending = nil
      guard automatic else { return nil }
      if let key = Self.standalone(text) {
        pending = (token, next, max(1, 2.25 - trailingQuiet))
        return "I heard “\(key)”. Please repeat your complete request."
      }
      guard let owner, owner.generation == token, owner.segment == part, let onset, onset < owner.limit,
            !LiveRouter.route(text).isSafetyControl else { return nil }
      return "I heard a split request. Please repeat the whole instruction."
    }
  }

  private var voiced: TimeInterval = 0
  private(set) var quiet: TimeInterval = 0
  private(set) var completed = false
  private var elapsed: TimeInterval = 0
  private(set) var onset: TimeInterval?
  private var releaseDelay: TimeInterval = 1.25
  private var safety: LiveControl?
  private var navigation: LiveRoute?
  private var shortBurst = false
  private var offlinePending = false
  // A partial preview neither authorizes an edit nor proves what was said.
  // A final preview can veto a delayed probe, even while the model runs.
  private enum FinalCue: Equatable { case unknown, control(LiveControl), other }
  private var finalCue = FinalCue.unknown

  var quietForControl: Bool { quiet >= 1.25 }
  // A short burst stops counting as voiced before the offline probe starts.
  var awaitingShortControl: Bool { !completed && offlinePending }

  func permitsOfflineControl(_ control: LiveControl) -> Bool {
    guard !completed, finalCue == .unknown || finalCue == .control(control) else { return false }
    switch control {
    case .stop, .stopListening, .pause, .cancel: return true
    default: return false
    }
  }

  mutating func takeOfflineControlCheck() -> Bool {
    guard offlinePending, quiet >= 0.60 else { return false }
    offlinePending = false
    // Allow a quiet trailing syllable before the silence interval. The
    // final command still needs 1.25 s of quiet and an independent decode.
    return !completed && sinceVoice <= 1.05 && finalCue != .other
  }
  private var sinceVoice: TimeInterval = 0

  /// Keep only a threshold bit while a short command's final cue catches up.
  /// Never count this burst toward a later utterance or execute its preview.
  mutating func cue(_ text: String, final: Bool) {
    guard !completed else { return }
    releaseDelay = 1.25
    safety = nil
    navigation = nil
    if final { finalCue = .other }
    guard final, text.utf8.count <= 160 else { return }
    switch LiveRouter.route(text) {
    case .control(let control):
      switch control {
      case .stop, .stopListening, .pause, .cancel:
        finalCue = .control(control)
        guard voiced >= 0.30 || (sinceVoice <= 0.50 && (voiced > 0 || shortBurst || sinceVoice == 0)) else { return }
        releaseDelay = 0.24
        safety = control
      default: break
      }
    case .actions(let commands) where commands.count == 1 && commands.first?.descriptor.risk == .navigation:
      releaseDelay = 0.68
      navigation = .actions(commands)
    default: break
    }
  }

  /// An accelerated automatic turn requires the same independently decoded route.
  /// Explicit completion and ordinary full turns need no preview match.
  func permitsFinal(_ text: String) -> Bool {
    guard completed else { return true }
    if let safety { return LiveRouter.route(text) == .control(safety) }
    if let navigation { return LiveRouter.route(text) == navigation }
    return !shortBurst
  }

  var hasVoice: Bool { voiced > 0 }
  // Even a syllable below the voice threshold can negate a louder request.
  var recentSound: Bool { elapsed > quiet && quiet < 2.25 }

  mutating func ingest(level: Double, duration: TimeInterval) -> Bool {
    guard !completed, duration.isFinite, duration > 0 else { return false }
    // Count audio, independent of dispatch or recognition delays. A discarded
    // short burst must not pin the start of a later request.
    if level >= 0.19 && voiced == 0 { onset = elapsed }
    elapsed += duration
    // An intervening sound ends any pending short burst, including its cue.
    if level >= 0.12 {
      if voiced == 0 && quiet >= 0.20 { finalCue = .unknown }
      offlinePending = false
    }
    // Sound after a gap revokes an earlier cue, including long voice bursts.
    if level >= 0.12 && (shortBurst || (quiet > 0 && (safety != nil || navigation != nil))) {
      shortBurst = false
      cue("", final: false)
    }
    sinceVoice = level >= 0.19 ? 0 : sinceVoice + duration
    if level >= 0.19 {
      voiced += duration
      quiet = 0
    } else if level < 0.12 {
      quiet += duration
      if voiced > 0 && voiced < 0.30 && quiet >= 0.20 {
        shortBurst = voiced >= 0.12
        offlinePending = shortBurst
        voiced = 0
        if !shortBurst { cue("", final: false) }
      }
      if quiet >= releaseDelay && (voiced >= 0.30 || (shortBurst && safety != nil)) {
        completed = true
      }
    } else {
      quiet = 0
    }
    if !completed && sinceVoice > 0.50 {
      shortBurst = false
      if safety != nil { cue("", final: false) }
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
  private let live: Bool
  private var activeLanes: UInt8 = 0
  private var meter = MeterWindows()
  // Converted packets may run ahead of main-queue meter callbacks. Only
  // acknowledged windows belong to an automatic turn or its preview.
  private var observed: Int?
  private var staleWindows = 0
  private var converter: Resampler?
  private var tapped = false
  private var stopped = false
  private var samples = [Float]()
  private var failed = false
  private let lock = NSLock()

  init(preview: Bool = true, live: Bool = false) {
    self.live = live
    self.preview = preview
    if !preview { pipe.continuation.finish() }
    // Reserve virtual capacity once. Growing the array on the tap thread can
    // copy many MB midway through a long recording. Leave room for a final tap.
    samples.reserveCapacity(DictationAudio.rate * (Self.maximumSeconds + 1))
  }

  // Called in meter delivery order. The tap can have already appended a
  // second command. Publish its preview only after the segment has rotated.
  @MainActor func consumeLiveWindow() -> Bool {
    lock.withLock {
      guard live, !stopped, !failed else { return false }
      if staleWindows > 0 { staleWindows -= 1; return false }
      let start = observed ?? 0, length = MeterWindows.length
      guard samples.count - start >= length else { return false }
      observed = start + length
      if preview {
        guard let chunk = AVAudioPCMBuffer(pcmFormat: Self.format, frameCapacity: UInt32(length)),
              let channel = chunk.floatChannelData?[0] else {
          pipe.continuation.finish(throwing: VoiceError.audio)
          return true
        }
        chunk.frameLength = UInt32(length)
        samples.withUnsafeBufferPointer { channel.update(from: $0.baseAddress! + start, count: length) }
        if case .dropped = pipe.continuation.yield(chunk) {
          pipe.continuation.finish(throwing: VoiceError.audio)
        }
      }
      return true
    }
  }

  // A manual cut takes all samples, including any pending callbacks. Do not
  // apply their old levels or a partial window to the next recording.
  private func resetMeter() {
    if live { staleWindows += (samples.count - (observed ?? 0)) / MeterWindows.length }
    observed = nil
    meter = MeterWindows()
  }

  // A manual correction commits the visible words. Switch both recognizers
  // to the same new audio boundary without interrupting the microphone.
  @MainActor func continueAfterEdit() {
    let next = Self.makePipe()
    let previous = lock.withLock {
      let previous = pipe.continuation
      pipe = next
      // Explicit edits discard filter history. Ordinary turn splits are continuous.
      converter?.reset()
      resetMeter()
      samples.removeAll(keepingCapacity: true)
      return previous
    }
    previous.finish()
  }

  // Only meter-acknowledged audio belongs to this segment. Queued packets
  // have their own backlog bound and may contain the next command.
  @MainActor var remainingLiveSeconds: TimeInterval {
    lock.withLock {
      let rate = DictationAudio.rate
      return Double(max(0, Self.maximumSeconds * rate - (observed ?? 0))) / Double(rate)
    }
  }

  // Split a completed utterance atomically. The tap and converter stay running
  // while the previous turn is being recognized or acted on.
  @MainActor func nextTurn(throughMeter: Bool = false) throws -> [Float] {
    let next = Self.makePipe()
    if !preview { next.continuation.finish() }
    var buffer: [Float] = []
    buffer.reserveCapacity(DictationAudio.rate * (Self.maximumSeconds + 1))
    let previous = try lock.withLock {
      guard !failed, !stopped else { throw VoiceError.audio }
      let end: Int
      if throughMeter {
        guard let observed, observed > 0, observed <= samples.count,
              observed <= Self.maximumSeconds * DictationAudio.rate else { throw VoiceError.audio }
        end = observed
        self.observed = 0
      } else {
        end = samples.count
        resetMeter()
      }
      let old = pipe.continuation
      pipe = next
      swap(&samples, &buffer)
      if end < buffer.count {
        samples.append(contentsOf: buffer[end...])
        buffer.removeLast(buffer.count - end)
      }
      return old
    }
    previous.finish()
    return buffer
  }

  @MainActor func shortControlTail() -> [Float] {
    lock.withLock {
      guard !stopped, !failed else { return [] }
      // Recent sound keeps at least three seconds across a trim. The
      // 600 ms probe decision can read its full 1.25 s tail directly.
      return Array(samples.prefix(observed ?? samples.count).suffix(DictationAudio.rate * 5 / 4))
    }
  }

  // A false start may have been “don't”. Preserve it across a brief pause
  // without counting it as new speech or growing the buffer on repeated noise.
  @MainActor func trimWaitingAudio(recentSound: Bool = false) {
    lock.withLock {
      let rate = DictationAudio.rate
      let heard = observed ?? samples.count
      let keep = recentSound ? rate * 3 : rate
      if heard > keep + rate {
        if observed != nil { observed = keep }
        samples.removeFirst(heard - keep)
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
          do { try append(buffer, metering: level) } catch { level(-1, 0) }
        }
        return
      }
    #endif
    node.installTap(onBus: 0, bufferSize: 1024, format: nil) { [weak self] input, _ in
      guard let self else { return }
      do { try append(input, metering: level) } catch { level(-1, 0) }
    }
  }

  @discardableResult
  func append(_ input: AVAudioPCMBuffer, metering: (Double, TimeInterval) -> Void = { _, _ in }) throws -> Double {
    var levels = [Double]()
    let packet: Double = try lock.withLock {
      guard !stopped, !failed, input.frameLength > 0 else { return 0 }
      do {
        // The converter may delay the final frames past stop. Check float input
        // before conversion so even a corrupt tail invalidates the recording.
        if let channels = input.floatChannelData {
          let frames = Int(input.frameLength)
          let stride = input.stride
          for channel in 0..<Int(input.format.channelCount) {
            let data = channels[channel]
            // Compensate the gate for a silent stereo lane only until both
            // lanes have produced sound. Do not amplify the actual recording.
            if live, input.format.channelCount == 2, activeLanes != 3 {
              var peak: Float = 0
              vDSP_maxmgv(data, stride, &peak, vDSP_Length(frames))
              if peak > 0 { activeLanes |= 1 << channel }
            }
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
        // A stalled UI must not grow or copy an unbounded live backlog.
        if live && samples.count - (observed ?? 0) + Int(buffer.frameLength) > Self.maximumSeconds * DictationAudio.rate {
          throw VoiceError.audio
        }
        samples.append(
          contentsOf: UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
        if preview, !live, case .dropped = pipe.continuation.yield(buffer) {
          // Never accept an incomplete preview as a final transcription.
          pipe.continuation.finish(throwing: VoiceError.audio)
        }
        if live {
          let gain = activeLanes == 1 || activeLanes == 2 ? 2.0 : 1.0
          meter.process(samples, adding: Int(buffer.frameLength), gain: gain, into: &levels)
        }
        return min(1, sqrt(Double(rms) * 5))
      } catch {
        failed = true
        throw error
      }
    }
    // Never call back into the session while holding the capture lock.
    if live {
      for level in levels { metering(level, MeterWindows.duration) }
    } else {
      metering(packet, Double(input.frameLength) / input.format.sampleRate)
    }
    return packet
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
