import AppKit
import AVFoundation
import Combine
import FreefallClient
import ScreenCaptureKit

/// A separate, opt-in local context stream. No microphone, screen frames or files.
@MainActor final class LiveSound: ObservableObject {
  @Published private(set) var status = ""
  private var stream: SCStream?
  private var output: SoundOutput?
  private var session = UUID()

  func start(target: String) async throws {
    stop()
    let id = session
    status = "Connecting audio…"
    do {
      let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
      guard session == id else { throw CancellationError() }
      try Task.checkCancellation()
      guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) else {
        throw SoundError.display
      }
      let filter: SCContentFilter
      if target.isEmpty {
        filter = SCContentFilter(display: display, excludingApplications:
          content.applications.filter { $0.processID == getpid() }, exceptingWindows: [])
      } else {
        // Match Freefall's target by PID, bundle or exact name. Never widen a missing target.
        let pid = Int32(target) ?? Apps.find(target)?.processIdentifier
        guard let pid, pid != getpid(),
          let app = content.applications.first(where: { $0.processID == pid }),
          content.windows.contains(where: {
            $0.owningApplication?.processID == pid && $0.isOnScreen && $0.windowLayer == 0
          }) else { throw SoundError.target }
        filter = SCContentFilter(display: display, including: [app], exceptingWindows: [])
      }
      let config = SCStreamConfiguration()
      config.capturesAudio = true
      config.excludesCurrentProcessAudio = true
      config.captureMicrophone = false
      config.sampleRate = 48_000
      config.channelCount = 1
      config.width = 2
      config.height = 2
      config.minimumFrameInterval = CMTime(value: 1, timescale: 1)
      let sink = SoundOutput { [weak self] message in
        Task { @MainActor in
          guard let self, self.session == id else { return }
          self.stop()
          self.status = message
        }
      }
      let stream = SCStream(filter: filter, configuration: config, delegate: sink)
      try stream.addStreamOutput(sink, type: .audio, sampleHandlerQueue: sink.queue)
      self.output = sink
      self.stream = stream
      try await stream.startCapture()
      guard session == id else {
        try? await stream.stopCapture()
        throw CancellationError()
      }
      try Task.checkCancellation()
      status = target.isEmpty ? "Listening to system audio" : "Listening to \(target)"
    } catch {
      if id == session {
        stop()
        status = error.localizedDescription
      }
      throw error
    }
  }

  func stop() {
    session = UUID()
    output?.clear()
    output = nil
    stream?.stopCapture(completionHandler: nil)
    stream = nil
    status = ""
  }

  func snapshot() -> Data? { output?.snapshot() }
}

private enum SoundError: LocalizedError {
  case display, target, format
  var errorDescription: String? {
    switch self {
    case .display: "Connect a display to include system audio."
    case .target: "Show the selected app’s window to include its audio."
    case .format: "Couldn’t read system audio. Restart Live or turn audio off."
    }
  }
}

private final class SoundOutput: NSObject, SCStreamOutput, SCStreamDelegate {
  let queue = DispatchQueue(label: "Sidekick.LiveSound")
  private let failed: (String) -> Void
  private var resampler: Resampler?
  private var stopped = false
  private var chunks: [(time: TimeInterval, data: Data)] = []
  private let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000,
                                     channels: 1, interleaved: false)!

  init(failed: @escaping (String) -> Void) { self.failed = failed }

  func stream(_ stream: SCStream, didStopWithError error: Error) {
    failed(error.localizedDescription)
  }

  func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer,
              of type: SCStreamOutputType) {
    guard !stopped, type == .audio, buffer.isValid, buffer.numSamples > 0 else { return }
    do {
      guard let description = buffer.formatDescription,
        var asbd = description.audioStreamBasicDescription, let source = AVAudioFormat(streamDescription: &asbd),
        let input = AVAudioPCMBuffer(pcmFormat: source,
                                     frameCapacity: UInt32(buffer.numSamples))
      else { throw SoundError.format }
      input.frameLength = input.frameCapacity
      try buffer.copyPCMData(fromRange: 0..<buffer.numSamples, into: input.mutableAudioBufferList)
      if resampler == nil { resampler = try Resampler(input.format, format) }
      guard let pcm = try resampler?.convert(input), let samples = pcm.int16ChannelData?[0] else {
        throw SoundError.format
      }
      let now = ProcessInfo.processInfo.systemUptime
      chunks.append((now, Data(bytes: samples, count: Int(pcm.frameLength) * 2)))
      expire(now)
    } catch {
      stopped = true
      failed(SoundError.format.localizedDescription)
    }
  }

  private func expire(_ now: TimeInterval) {
    while let first = chunks.first, now - first.time >= 10 { chunks.removeFirst() }
  }

  func clear() {
    queue.sync {
      stopped = true
      chunks = []
      resampler = nil
    }
  }

  func snapshot() -> Data? {
    queue.sync {
      expire(ProcessInfo.processInfo.systemUptime)
      guard !stopped, !chunks.isEmpty else { return nil }
      var pcm = Data()
      for chunk in chunks { pcm.append(chunk.data) }
      let bytes = pcm.suffix(16_000 * 2 * 10)
      guard !bytes.isEmpty else { return nil }
      var wav = Data("RIFF".utf8)
      func append<T: FixedWidthInteger>(_ value: T) {
        withUnsafeBytes(of: value.littleEndian) { wav.append(contentsOf: $0) }
      }
      append(UInt32(bytes.count + 36))
      wav.append(Data("WAVEfmt ".utf8))
      append(UInt32(16))
      append(UInt16(1))
      append(UInt16(1))
      append(UInt32(16_000))
      append(UInt32(32_000))
      append(UInt16(2))
      append(UInt16(16))
      wav.append(Data("data".utf8))
      append(UInt32(bytes.count))
      wav.append(bytes)
      return wav
    }
  }
}
