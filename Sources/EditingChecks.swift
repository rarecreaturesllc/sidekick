import AVFoundation
import AppKit
import Carbon.HIToolbox

extension App {
  private func testRecorderPosition() {
    let key = UUID().uuidString
    let defaults = UserDefaults(suiteName: key)!
    defaults.set(false, forKey: "top")
    defer { defaults.removePersistentDomain(forName: key) }
    let size = CGSize(width: 414, height: 174)
    let position = RecorderPosition(
      visible: CGRect(x: -1414, y: 20, width: 1414, height: 974), size: size)
    precondition(position.origin(defaults: defaults) == CGPoint(x: -914, y: 44))
    position.save(CGPoint(x: -1164, y: 420), defaults: defaults)
    precondition(position.origin(defaults: defaults) == CGPoint(x: -1164, y: 420))
    let smaller = RecorderPosition(
      visible: CGRect(x: 0, y: 0, width: 1214, height: 774), size: size)
    precondition(smaller.origin(defaults: defaults) == CGPoint(x: 200, y: 300))
    position.save(CGPoint(x: -5000, y: 5000), defaults: defaults)
    precondition(position.origin(defaults: defaults) == CGPoint(x: -1414, y: 820))
    defaults.set(true, forKey: "top")
    precondition(position.origin(defaults: defaults) == CGPoint(x: -914, y: 796))
  }

  private func testFillerRemoval() {
    let examples = [
      ("Um, I like the blue one", "I like the blue one"),
      ("Can you, uh, open Safari?", "Can you open Safari?"),
      ("Um, uh.", ""),
      ("Umm... Uh!", ""),
      ("uh oh, um, hi", "oh hi"),
      ("uh-huh, uh-oh", "uh-huh, uh-oh"),
      ("I said “um, uh” and 'um'.", "I said “um, uh” and 'um'."),
      ("Umm… 🦊 um yes.", "🦊 yes."),
      ("Almost done, uh.", "Almost done."),
      ("Save the album.", "Save the album.")
    ]
    for (spoken, expected) in examples {
      precondition(FillerRemoval.clean(spoken) == expected, spoken)
    }
    var draft = DictationDraft()
    draft.recognize("Um, write it")
    precondition(draft.edit("Um, write um", replacing: NSRange(location: 10, length: 2)))
    precondition(!draft.edit("Um, spell um", replacing: NSRange(location: 4, length: 5)))
    precondition(draft.finalized("uh, now") == "spell um now")
    precondition(!draft.edit("um", replacing: NSRange(location: 0, length: 10)))
    precondition(draft.finalized("") == "um")
    draft.recognize("do not submit this partial")
    precondition(draft.finalized("") == "um")
  }

  func testLiveEdits() throws {
    LiveEndpoint.checkSpeechControls()
    testFillerRemoval()
    var transcript = Transcript()
    transcript.update("Click", final: true)
    transcript.update(" Delete", final: false)
    precondition(transcript.completed == nil)
    transcript.update(" Save", final: true)
    precondition(transcript.completed == "Click Save")
    testRecorderPosition()
    for code in [kVK_Return, kVK_ANSI_KeypadEnter] {
      precondition(ReturnKey.isPlainReturn(UInt16(code), []))
      precondition(ReturnKey.isPlainReturn(UInt16(code), [.numericPad, .capsLock]))
      for flag: NSEvent.ModifierFlags in [.shift, .command, .control, .option] {
        precondition(!ReturnKey.isPlainReturn(UInt16(code), flag))
      }
    }
    precondition(!ReturnKey.isPlainReturn(UInt16(kVK_Space), []))
    precondition(!ReturnKey.supports("com.apple.Safari"))
    precondition(!ReturnKey.supports("com.apple.Safari.WebApp.Test"))
    precondition(!ReturnKey.supports(Insertion.identifier))
    precondition(ReturnKey.supports("test.editor"))
    var draft = DictationDraft()
    draft.recognize("Meet at five")
    precondition(draft.edit("Meet at "))
    precondition(!draft.edit("Meet at six"))
    draft.recognize("on Friday")
    precondition(draft.text == "Meet at six on Friday")
    precondition(!draft.edit("Dinner at six on Friday"))
    draft.recognize("on Friday night")
    precondition(draft.text == "Dinner at six on Friday night")
    precondition(draft.joining("on Friday night.") == "Dinner at six on Friday night.")
    precondition(draft.edit(""))
    precondition(draft.edited && draft.joining("").isEmpty)
    draft.recognize("Try again")
    precondition(draft.text == "Try again")
    precondition(draft.edit("Good morning"))
    precondition(draft.joining(", world!") == "Good morning, world!")
    precondition(!draft.edit("Call ("))
    precondition(draft.joining("Sam)") == "Call (Sam)")
    precondition(!draft.edit("go"))
    draft.recognize("go")
    precondition(draft.text == "go go")
    precondition(draft.edit("go", replacing: NSRange(location: 2, length: 3)))
    draft.recognize("home")
    precondition(draft.text == "go home")

    // Both recognizers must forget the old PCM. Nobody opens an audio device.
    let capture = Capture()
    let first = capture.pipe.stream
    func tone(_ value: Float) throws {
      let b = AVAudioPCMBuffer(pcmFormat: Capture.format, frameCapacity: 2400)!
      b.frameLength = b.frameCapacity
      for i in 0..<Int(b.frameLength) {
        b.floatChannelData![0][i] = i.isMultiple(of: 2) ? value : -value
      }
      try capture.append(b)
    }
    try tone(0.8)
    capture.continueAfterEdit()
    let cleared = try capture.audio()
    precondition(cleared.isEmpty)
    try tone(0.1)
    capture.stop()
    let tail = try capture.audio()
    precondition(!tail.isEmpty && tail.allSatisfy { abs($0) < 0.2 })
    withExtendedLifetime(first) {}

    let session = Session()
    precondition(!session.returnArmed)
    precondition(!session.finishWithReturn { _ in fatalError("Unarmed Return") })
    session.prepared = false
    session.phase = .listening
    session.receivePreview("Meet at noon")
    let editor = DictationTextView(frame: NSRect(x: 0, y: 0, width: 354, height: 42))
    editor.session = session
    editor.show(session.preview)
    precondition(editor.needsPanelToBecomeKey && editor.string == "Meet at noon")
    precondition(!session.hasEdits)
    editor.deleteBackward(nil)
    precondition(session.preview == "Meet at noo" && session.hasEdits)
    editor.setSelectedRange(NSRange(location: 8, length: 3))
    editor.insertText("six", replacementRange: editor.selectedRange())
    precondition(session.preview == "Meet at six")
    session.receivePreview("on Tuesday")
    editor.show(session.preview)
    precondition(editor.string == "Meet at six on Tuesday")
    editor.selectAll(nil)
    editor.deleteBackward(nil)
    precondition(session.hasEdits && session.preview.isEmpty)
    session.receivePreview("🐶 café")
    editor.show(session.preview)
    editor.setSelectedRange(NSRange(location: 2, length: 0))
    editor.deleteBackward(nil)
    precondition(session.preview == " café")
    session.cancel()
    precondition(!session.hasEdits && session.preview.isEmpty)
    session.editPreview("late")
    session.receivePreview("late")
    precondition(session.preview.isEmpty)
    session.liveMode = true
    session.onLiveTurn = { _ in fatalError("An unfinished turn reached Live") }
    session.stageForInsertion("Never insert in Live")
    precondition(session.phase == .ready)
    session.phase = .listening
    session.receivePreview("Open Safari")
    precondition(!session.finishWithReturn { _ in fatalError("Live must not insert") })
    session.liveMode = false
    session.receivePreview("stale")
    precondition(session.phase == .ready && session.preview.isEmpty)
    print("Backspace, selection, replacement, clear, Unicode and fresh audio after edits passed")
  }
}

extension LiveEndpoint {
  private static func checkNegativePrefix() {
    var prefix = NegativePrefix()
    func held(_ text: String, _ part: Int, token: Int = 7, automatic: Bool = true,
              after delay: TimeInterval = 0.25) -> Bool {
      var gate = LiveEndpoint()
      _ = gate.ingest(level: 0, duration: delay)
      _ = gate.ingest(level: 0.4, duration: 0.48)
      precondition(gate.ingest(level: 0, duration: 1.3))
      return prefix.notice(text, token: token, part: part, next: part + 2,
                           automatic: automatic, onset: gate.onset, trailingQuiet: gate.quiet) != nil
    }
    let click = "Click Browse"
    for silence in [0.26, 0.68] {
      precondition(prefix.notice("Don't", token: 7, part: 1, next: 3, automatic: true,
                                 onset: 0, trailingQuiet: silence) != nil)
      precondition(held(click, 3, after: 2.24 - silence))
    }
    for fragment in ["Do not.", "DON’T!", "Please don't", "Never…"] {
      for delay in [0.25, 0.999, 1.0, 1.5] {
        precondition(held(fragment, 1))
        precondition(held(click, 3, after: delay) == (delay < 1))
        precondition(!held(click, 5))
      }
      for control in ["Cancel", "Stop", "Pause Live", "Turn off the mic"] {
        precondition(held(fragment, 1) && !held(control, 3) && !held(click, 3))
      }
      precondition(held(fragment, 1) && !held(click, 3, token: 8))
      precondition(held(fragment, 1) && !held(click, 5))
      precondition(held(fragment, 1) && held(fragment, 3) && held(click, 5))
      precondition(!held(fragment, 1, automatic: false) && !held(click, 3))
      precondition(held(fragment, 1) && !held(click, 3, automatic: false))
    }
    for text in ["Type the words do not", "Do not click Browse.", "Never mind"] {
      precondition(!held(text, 1) && !held(click, 3))
    }
    for request in ["Open Clock", "Click next page", "Type don’t stop"] {
      for prefix in ["do not", "DON’T", "never", "please do not", "Please don't"] {
        let replay = prefix + "  " + request.uppercased() + "!"
        precondition(NegativePrefix.contradicts(request + ".", replay: replay))
        for other in ["", request + " now", "Please " + request, String(request.dropLast())] {
          precondition(!NegativePrefix.contradicts(other, replay: replay))
        }
      }
      for replay in [request, "Not " + request, "Type never " + request, "Never " + request + " now"] {
        precondition(!NegativePrefix.contradicts(request, replay: replay))
      }
    }
    checkDetachedLead()
  }

  private static func checkDetachedLead() {
    // Alternating signs give a zero-mean 20 ms window. Binary amplitudes
    // make the exact 2:1 RMS comparison independent of summation order.
    let n = DictationAudio.rate / 50
    func lead(_ gap: Int, start: Int = 10, length: Int = 3, rise: Int = 0,
              level: Float = 1.0 / 128, main: Float = 1.0 / 64, tail: Int = 0) -> Range<Int>? {
      let onset = start + length + gap
      var pcm = [Float](repeating: 0, count: (onset + rise + 1 + tail) * n)
      func pulse(_ frame: Int, _ amplitude: Float) {
        for i in (frame * n)..<((frame + 1) * n) { pcm[i] = i.isMultiple(of: 2) ? amplitude : -amplitude }
      }
      for i in start..<(start + length) { pulse(i, level) }
      if rise > 0 { pulse(onset, level) }
      pulse(onset + rise, main)
      return DictationAudio.detachedLead(pcm)
    }
    for gap in [21, 22, 112, 113] {
      let expected: Range<Int>? = (22...112).contains(gap) ? ((2 * n)..<((14 + gap) * n)) : nil
      precondition(lead(gap) == expected)
    }
    precondition(lead(22, start: 0, tail: 120) == (0..<(135 * n)))
    precondition(lead(22, length: 2) == nil && lead(22, length: 46) == nil)
    precondition(lead(22, rise: 7) != nil && lead(22, rise: 8) == nil)
    precondition(lead(22, main: 0.015) == nil)
    precondition(lead(22, level: 0.004, main: 0.009) == nil)
    precondition(lead(22, start: 324) != nil && lead(22, start: 325) == nil)
  }

  // A fan near the release threshold used to hold the listener open.
  // The same PCM must yield the same windows regardless of tap boundaries.
  private static func checkRoomTiming() {
    let n = MeterWindows.length
    for volume: Float in [0, 0.005, 0.02] {
      var seed: UInt64 = 56
      var room = [Float](), speech = [Float]()
      for i in 0..<(260 * n) {
        seed = seed &* 6364136223846793005 &+ 1442695040888963407
        let background = 0.024 + volume * (Float(seed >> 40) / 8388608 - 1)
        let phase = 2 * Double.pi * 520 * Double(i) / Double(DictationAudio.rate)
        let tone = Float(0.092 * sin(phase) + 0.014 * sin(3 * phase))
        room.append(background)
        speech.append(background + ((100*n..<(160*n)).contains(i) ? tone : 0))
      }
      for (pcm, expected) in [(room, 0), (speech, 1)] {
        var reference: [Double]?
        for packet in [pcm.count, 79, 441, 1024, 4096] {
          var meter = MeterWindows(), buffer = [Float](), levels = [Double]()
          for i in stride(from: 0, to: pcm.count, by: packet) {
            let count = min(packet, pcm.count - i)
            buffer.append(contentsOf: pcm[i..<(i + count)])
            meter.process(buffer, adding: count, gain: 1, into: &levels)
          }
          if let reference { precondition(reference == levels) }
          reference = levels
          var gate = LiveEndpoint(), cuts = 0
          for (index, level) in levels.enumerated() where gate.ingest(level: level, duration: MeterWindows.duration) {
            precondition(index >= 160)
            gate = LiveEndpoint()
            cuts += 1
          }
          precondition(cuts == expected && levels.count == 260 && !gate.hasVoice)
        }
      }
    }
  }

  @MainActor private static func checkQuietPrefix() throws {
    let n = MeterWindows.length
    let audio = AVAudioPCMBuffer(pcmFormat: Capture.format, frameCapacity: UInt32(n * 410))!
    audio.frameLength = audio.frameCapacity
    for i in 0..<Int(audio.frameLength) { audio.floatChannelData![0][i] = Float(i / n) / 512 }
    for lead in [49, 51, 99, 100, 101, 152, 210, 255] {
      for level in [0.12, 0.18, 0.20] {
        let capture = Capture(preview: false, live: true)
        try capture.append(audio)
        var gate = LiveEndpoint()
        // The callback queue can lag the tap. Retain a short denial even when
        // it straddles the trim point, without taking a future packet.
        let end = lead + 12 + 110
        for tick in 0..<end {
          precondition(capture.consumeLiveWindow())
          let value = (lead..<(lead + 12)).contains(tick) ? level : 0
          precondition(!gate.ingest(level: value, duration: MeterWindows.duration))
          if !gate.hasVoice {
            capture.trimWaitingAudio(recentSound: gate.recentSound)
          }
        }
        let spent = Double(Capture.maximumSeconds) - capture.remainingLiveSeconds
        let retained = try capture.nextTurn(throughMeter: true)
        precondition(Int((spent * Double(DictationAudio.rate)).rounded()) == retained.count)
        precondition(capture.remainingLiveSeconds == Double(Capture.maximumSeconds))
        precondition(gate.recentSound && !gate.hasVoice && retained.count <= n * 200)
        precondition(retained.count >= (end - lead) * n && retained.last == Float(end - 1) / 512)
        precondition(capture.consumeLiveWindow())
        let next = try capture.nextTurn(throughMeter: true)
        precondition(next.count == n && next.first == Float(end) / 512)
        precondition(!gate.ingest(level: 0, duration: 0.1) && !gate.recentSound)
        capture.stop()
      }
    }
    // The tap can be ahead of the meter. An automatic split takes exactly
    // the observed prefix. A manual split takes even the partial window.
    for lag in [0, 1, 4] {
      for tail in [0, 1, n - 1] {
        let capture = Capture(preview: false, live: true)
        let count = (2 + lag) * n + tail
        audio.frameLength = UInt32(count)
        try capture.append(audio)
        precondition(capture.remainingLiveSeconds == Double(Capture.maximumSeconds))
        precondition(capture.consumeLiveWindow() && capture.consumeLiveWindow())
        precondition(capture.remainingLiveSeconds == Double(Capture.maximumSeconds) - 2 * MeterWindows.duration)
        let first = try capture.nextTurn(throughMeter: true)
        let rest = try capture.nextTurn()
        precondition(first.count == 2 * n && rest.count == count - first.count)
        for (i, sample) in (first + rest).enumerated() { precondition(sample == Float(i / n) / 512) }
        audio.frameLength = UInt32(n)
        try capture.append(audio)
        for _ in 0..<lag { precondition(!capture.consumeLiveWindow()) }
        precondition(capture.consumeLiveWindow() && !capture.consumeLiveWindow())
        capture.stop()
      }
    }
    // Late timer delivery must never hand the decoder an oversized request.
    let limit = Capture.maximumSeconds * DictationAudio.rate / n
    for windows in [limit, limit + 1] {
      let capture = Capture(preview: false, live: true)
      for start in stride(from: 0, to: windows, by: 410) {
        let batch = min(410, windows - start)
        audio.frameLength = UInt32(n * batch)
        try capture.append(audio)
        for _ in 0..<batch { precondition(capture.consumeLiveWindow()) }
      }
      precondition(capture.remainingLiveSeconds == 0)
      do {
        let samples = try capture.nextTurn(throughMeter: true)
        precondition(windows == limit && samples.count == n * windows)
      } catch VoiceError.audio {
        precondition(windows > limit)
      }
      capture.stop()
    }
  }

  @MainActor static func checkSpeechControls() {
    checkNegativePrefix()
    // No capture or model warmup. Discard must end a Live listener,
    // including during startup, without ending unrelated dictation.
    let session = Session()
    session.prepared = false
    for live in [false, true] {
      session.liveMode = live
      for phase in [Phase.preparing, .listening, .finishing] {
        var ended = 0
        session.onEndLive = { [weak session] in ended += 1; session?.cancel() }
        session.phase = phase
        session.receivePreview("Open Notes")
        precondition(session.preview == (phase == .listening ? "Open Notes" : ""))
        session.listeningAllowed = { true }
        let listening = live && phase == .listening
        precondition(session.pendingWaitSpeech == (listening ? false : nil))
        session.editingBegan()
        for allowed in [true, false, true] {
          session.listeningAllowed = { allowed }
          let pending: Bool? = listening && allowed ? true : nil
          precondition(session.pendingWaitSpeech == pending)
        }
        session.discardRecording()
        session.receivePreview("late")
        precondition(ended == (live && phase != .finishing ? 1 : 0))
        precondition(session.phase == .ready && session.preview.isEmpty && session.pendingWaitSpeech == nil)
      }
    }
    let operation = UUID()
    for turn: UUID? in [nil, UUID()] {
      for busy in [false, true] {
        let owner: LiveOwner = (turn, operation, busy)
        let expected: MissedAction = busy ? .cancelWork : .revokeSpeech
        let observations: [LiveOwner?] = [owner, nil, (UUID(), operation, busy),
          (turn, UUID(), busy), (turn, operation, !busy)]
        for (i, current) in observations.enumerated() {
          for generation in [7, 8] {
            for epoch in [3, 4] {
              let result = missedAction(owner, current: current, token: 7, generation: generation,
                                                epoch: 3, currentEpoch: epoch)
              let valid = i == 0 && generation == 7 && epoch == 3
              precondition(result == (valid ? expected : nil))
            }
          }
        }
      }
    }
    checkRoomTiming()
    try! checkQuietPrefix()
    for phrase in ["Oh.", "OH, YEAH!", "Um…", "Uh, um.", "Hmm", "Ah!", "..."] {
      precondition(isHesitation(phrase))
      for prefix in ["Type ", "Insert the words ", "Please stop, "] {
        precondition(!isHesitation(prefix + phrase))
      }
    }
    for phrase in ["Стоп.", "Oh stop!", "Oh, stop."] {
      precondition(!isHesitation(phrase) && LiveRouter.route(phrase) == .control(.stop))
    }
    for phrase in ["Stop!", "Pause", "Yes", "No", "Cancel", "Never mind", "Um, click Browse.", "Oh 5"] {
      precondition(!isHesitation(phrase))
    }
    let size = MeterWindows.length
    let offset = [Float](repeating: 0.025, count: 10 * size)
    for shift in [0, 1, size/2, size-1] {
      var edges = offset
      edges[shift] = 0
      edges[edges.count-1-shift] = 0
      precondition(DictationAudio.utterance(edges, live: true).isEmpty)
      precondition(DictationAudio.controlInput(edges).isEmpty)
      for i in 0..<size*3 { edges[i+size] += i.isMultiple(of: 2) ? 0.02 : -0.02 }
      precondition(!DictationAudio.controlInput(edges).isEmpty)
    }
    for packet in [1, 79, 320, 441, 1024, 4096] {
      var levels = [Double](), windows = MeterWindows()
      var captured = [Float]()
      for i in stride(from: 0, to: offset.count, by: packet) {
        let count = min(packet, offset.count - i)
        captured.append(contentsOf: offset[i..<(i + count)])
        windows.process(captured, adding: count, gain: 1, into: &levels)
      }
      precondition(levels.count == 10 && levels.allSatisfy { $0 < 0.12 })
    }
    var endpoint = LiveEndpoint()
    func feed(_ level: Double, _ frames: Int) -> Int {
      var finishes = 0
      for _ in 0..<frames where endpoint.ingest(level: level, duration: 0.02) { finishes += 1 }
      return finishes
    }
    precondition(feed(0.01, 100) == 0)
    for _ in 0..<5 {
      precondition(feed(0.6, 5) == 0 && feed(0.02, 80) == 0)
    }
    precondition(feed(0.35, 24) == 0 && feed(0.01, 50) == 0)
    precondition(feed(0.30, 8) == 0 && feed(0.01, 62) == 0)
    precondition(feed(0.01, 1) == 1)
    precondition(feed(0.01, 80) == 0)
    endpoint = LiveEndpoint()
    precondition(feed(0.4, 24) == 0)
    endpoint.cue("Open Safari", final: false)
    precondition(feed(0.01, 37) == 0)
    endpoint.cue("Open Safari", final: true)
    precondition(feed(0.01, 1) == 1)
    endpoint = LiveEndpoint()
    endpoint.cue("Close this tab", final: true)
    precondition(feed(0.4, 30) == 0 && feed(0.01, 50) == 0)
    endpoint.cue("Stop", final: true)
    precondition(feed(0.01, 1) == 1)
    endpoint = LiveEndpoint()
    endpoint.cue("Open Finder", final: true)
    endpoint.cue("Open Finder, actually", final: false)
    precondition(feed(0.4, 30) == 0 && feed(0.01, 50) == 0)
    let controls = [("Stop", "Stop now"), ("Pause", "Pause Live"),
                    ("Cancel", "Cancel that"), ("Stop listening", "Turn off the mic")]
    for (cue, alias) in controls {
      for duration in [0.13, 0.19, 0.29] {
        for gap in [0.10, 0.22, 0.41] {
          var gate = LiveEndpoint()
          precondition(!gate.ingest(level: 0.4, duration: duration))
          precondition(!gate.ingest(level: 0, duration: gap))
          gate.cue(cue, final: true)
          precondition(gate.ingest(level: 0, duration: 0.16))
          precondition(gate.permitsFinal(alias))
          for other in controls where other.0 != cue { precondition(!gate.permitsFinal(other.1)) }
          for other in ["Open Notes", "Type stop", "Wait five seconds", "Resume Live"] {
            precondition(!gate.permitsFinal(other))
          }
          precondition(!gate.ingest(level: 0, duration: 2))
        }
      }
      var stale = LiveEndpoint()
      _ = stale.ingest(level: 0.4, duration: 0.15)
      _ = stale.ingest(level: 0, duration: 0.6)
      stale.cue(cue, final: true)
      _ = stale.ingest(level: 0.4, duration: 0.14)
      precondition(!stale.ingest(level: 0, duration: 1.5))
    }
    for cue in ["Stop", "Pause", "Cancel", "Stop listening", "Open Safari"] {
      for voiced in [0.30, 0.5, 1.8] {
        var gate = LiveEndpoint()
        _ = gate.ingest(level: 0.4, duration: voiced)
        gate.cue(cue, final: true)
        var resumed = gate
        precondition(gate.ingest(level: 0, duration: 0.70))
        precondition(gate.permitsFinal(cue))
        for other in ["Type stop", "Close this tab", "Open Notes", "Resume Live"] {
          precondition(!gate.permitsFinal(other))
        }
        _ = resumed.ingest(level: 0, duration: 0.1)
        _ = resumed.ingest(level: 0.3, duration: 0.05)
        precondition(!resumed.ingest(level: 0, duration: 0.7))
      }
    }
    for duration in [0.08, 0.13, 0.27, 0.36] {
      for interruption in [false, true] {
        var gate = LiveEndpoint()
        _ = gate.ingest(level: 0.4, duration: duration)
        _ = gate.ingest(level: 0, duration: 0.55)
        precondition(!gate.takeOfflineControlCheck())
        let short = (0.12..<0.30).contains(duration)
        precondition(gate.awaitingShortControl == short)
        if interruption { _ = gate.ingest(level: 0.16, duration: 0.05) }
        precondition(!gate.ingest(level: 0, duration: 0.09))
        let eligible = short && !interruption
        precondition(gate.awaitingShortControl == eligible)
        precondition(gate.takeOfflineControlCheck() == eligible)
        precondition(!gate.awaitingShortControl && !gate.takeOfflineControlCheck())
      }
    }
    for tail in [0.05, 0.20, 0.30, 0.39, 0.50, 1.00] {
      var gate = LiveEndpoint()
      _ = gate.ingest(level: 0.3, duration: 0.18)
      _ = gate.ingest(level: 0.14, duration: tail)
      precondition(!gate.ingest(level: 0, duration: 0.64))
      precondition(gate.takeOfflineControlCheck() == (tail <= 0.41))
      precondition(!gate.quietForControl && !gate.takeOfflineControlCheck())
      _ = gate.ingest(level: 0.15, duration: 0.02)
      precondition(!gate.ingest(level: 0, duration: 1.24) && !gate.quietForControl)
    }
    for cue: String? in [nil, "Stop", "Pause", "Stop the music"] {
      var gate = LiveEndpoint()
      _ = gate.ingest(level: 0.42, duration: 0.18)
      gate.cue("Stop", final: false)
      _ = gate.ingest(level: 0, duration: 0.65)
      precondition(gate.takeOfflineControlCheck() && !gate.quietForControl)
      if let cue { gate.cue(cue, final: true) }
      var continued = gate
      _ = continued.ingest(level: 0.42, duration: 0.32)
      precondition(!continued.quietForControl && !continued.takeOfflineControlCheck())
      _ = gate.ingest(level: 0, duration: 0.64)
      precondition(gate.quietForControl && !gate.takeOfflineControlCheck())
      precondition(gate.permitsOfflineControl(.stop) == (cue == nil || cue == "Stop"))
      precondition(gate.permitsOfflineControl(.pause) == (cue == nil || cue == "Pause"))
      precondition(!gate.permitsOfflineControl(.resume) && !gate.permitsOfflineControl(.wait(nil)))
    }
  }
}
