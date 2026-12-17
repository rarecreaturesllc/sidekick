import AVFoundation
import Foundation

// Synthetic input only. No microphone, new model download, or transcript logging.
enum AudioChecks {
  private static func check(_ ok: Bool, _ message: String) throws {
    guard ok else {
      throw NSError(domain: "sidekick.audio", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
  }

  @MainActor static func run() throws {
    for rate in [8000, 16_000, 22_050, 24_000, 32_000, 44_100, 48_000, 96_000, 192_000] {
      try checkConversion(rate, blocks: [rate / 10])
      try checkConversion(rate, blocks: [128, 1024, 1152, 279, 800, 4013, 5000, 251, 2, 31, 768])
      try checkConversion(rate, blocks: [rate / 2, 4097, 127, 4800])
      try checkConversion(rate, blocks: [1, 2, 3, 25, 78, 104, 205, 7, 800, 9, 1, 3])
    }
    try checkCapture()
    print("36 sample rate and buffer combinations, stereo downmix and capture checks passed")
    let rate = DictationAudio.rate
    let silence = [Float](repeating: 0, count: rate)
    try check(DictationAudio.utterance(silence).isEmpty, "Muted input reached the recognizer")
    var click = silence
    click[rate / 2] = 1
    try check(DictationAudio.utterance(click).isEmpty, "A single click reached the recognizer")
    let quiet = (0..<(rate / 5)).map { Float(sin(Double($0) * 0.1) * 0.0001) }
    let utterance = DictationAudio.utterance(quiet)
    try check(utterance == quiet, "A quiet short utterance was clipped")
    let padded = DictationAudio.modelInput(utterance)
    try check(
      padded.count == rate * 5 / 4 && padded.starts(with: quiet)
        && padded.dropFirst(quiet.count).allSatisfy { $0 == 0 }, "Short-clip padding failed")
    let phrase = quiet + silence + quiet
    let trimmed = DictationAudio.utterance(silence + phrase + silence)
    let context = rate * 450 / 1000
    try check(
      trimmed == Array(silence.prefix(context)) + phrase + silence.prefix(context),
      "Pause or speech context was lost")
    try check(DictationAudio.modelInput(phrase) == phrase, "A long phrase changed")
    print("Quiet speech, silence, pauses and short-clip checks passed")
  }

  // Reuse one tap buffer as Core Audio does. A ramp reveals both frame loss
  // and stale data even when successive length errors happen to cancel out.
  private static func checkConversion(_ rate: Int, blocks: [Int]) throws {
    let source = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 1)!
    let converter = try Resampler(source, Capture.format)
    let input = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: UInt32(blocks.max()!))!
    let inputCount = rate * 5
    let expected = DictationAudio.rate * 5
    var (read, written, block) = (0, 0, 0)
    var error: Float = 0
    while read < inputCount {
      let count = min(blocks[block % blocks.count], inputCount - read)
      input.frameLength = UInt32(count)
      let ramp = input.floatChannelData![0]
      for i in 0..<count { ramp[i] = Float(read + i) / Float(inputCount) }
      let output = try converter.convert(input)
      let result = output.floatChannelData![0]
      for i in 0..<Int(output.frameLength) {
        error = max(error, abs(result[i] - Float(written + i) / Float(expected)))
      }
      read += count
      written += Int(output.frameLength)
      block += 1
    }
    try check(
      written == expected && error < 0.002,
      "Discontinuity converting \(rate) Hz in blocks \(blocks)")
  }

  @MainActor private static func checkCapture() throws {
    let source = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
    let input = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: 4800)!
    input.frameLength = 4800
    for i in 0..<4800 {
      input.floatChannelData![0][i] = 0
      input.floatChannelData![1][i] = 0.5 * sin(Float(i) * 0.1)
    }
    let capture = Capture(preview: false)
    let level = try capture.append(input)
    capture.stop()
    let samples = try capture.audio()
    try check(level > 0 && samples.count == 1600, "Right microphone channel was lost")
    try capture.append(input)
    try check(try capture.audio() == samples, "Late audio reached a stopped capture")
    let continuous = Capture(preview: false)
    for _ in 0..<30 { try continuous.append(input) }
    continuous.trimWaitingAudio()
    try check(try continuous.nextTurn().count == DictationAudio.rate, "Live pre-roll changed")
    try continuous.append(input)
    try check(try continuous.nextTurn().count == 1600, "Live dropped or repeated a follow-up")
    try check(try continuous.nextTurn().isEmpty, "Live repeated a completed command")
    continuous.stop()
    try check((try? continuous.nextTurn()) == nil, "Stopped Live accepted another request")
    print("Continuous Live pre-roll, follow-up and cancellation checks passed")
    let interrupted = Capture(preview: false)
    try interrupted.append(input)
    input.floatChannelData![1][32] = .nan
    try check(
      (try? interrupted.append(input)) == nil && (try? interrupted.audio()) == nil,
      "Invalid audio allowed a partial transcript")
    input.floatChannelData![1][32] = 0
    let tail = Capture(preview: false)
    try tail.append(input)
    input.floatChannelData![1][4799] = .nan
    try check(
      (try? tail.append(input)) == nil && (try? tail.audio()) == nil,
      "Invalid audio in the converter delay allowed a partial transcript")
  }

  private static func verify(_ text: String) throws {
    let words = text.lowercased()
    for term in ["tuesday", "laptop", "thank you"] {
      try check(words.components(separatedBy: term).count == 2, "Missing or repeated \(term)")
    }
  }

  static func replay(_ audio: [Float]) async throws {
    try await verify(LivePreview(mode: .replay).transcribe(audio))
    print("Apple Speech replay passed")
  }

  @MainActor static func read(_ url: URL) throws -> [Float] {
    let file = try AVAudioFile(forReading: url)
    let capture = Capture(preview: false)
    let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4800)!
    while file.framePosition < file.length {
      try file.read(into: buffer, frameCount: 4800)
      try capture.append(buffer)
    }
    capture.stop()
    return try capture.audio()
  }

  @MainActor static func parakeet(_ url: URL) async throws {
    let samples = try read(url)
    try check(!samples.isEmpty, "Empty fixture")
    let model = SecondPass()
    let start = ContinuousClock.now
    try await model.prepare(download: false)
    let ready = ContinuousClock.now
    try await verify(model.decode(samples))
    let first = ContinuousClock.now
    try await verify(model.decode(samples))
    let second = ContinuousClock.now
    print(
      "Parakeet V3 fixture passed. Load", ready - start, "First", first - ready,
      "Warm", second - first)
    let quiet = DictationAudio.utterance(samples.map { $0 * 0.01 })
    try await verify(model.decode(quiet))
    print("Parakeet V3 at −40 dB relative gain passed")
    // Optional companion fixture: say -v Samantha -r 300 -o yes.aiff 'Yes.'
    let shortURL = url.deletingLastPathComponent().appending(path: "yes.aiff")
    if FileManager.default.fileExists(atPath: shortURL.path) {
      let short = Array(try read(shortURL).prefix(DictationAudio.rate * 290 / 1000))
      let before = ContinuousClock.now
      let word = try await model.decode(short)
      try check(word.lowercased().filter(\.isLetter) == "yes", "Short dictation failed")
      print("Parakeet V3 sub-300 ms utterance passed in", ContinuousClock.now - before)
    }
    await model.unload()
  }
}
