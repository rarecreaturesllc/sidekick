import SwiftUI

let ink = Color(red: 0.105, green: 0.085, blue: 0.17)
let lilac = Color(red: 0.75, green: 0.70, blue: 1)

enum Appearance: String, CaseIterable {
  case system, light, dark

  var icon: String {
    switch self {
    case .system: "circle.lefthalf.filled"
    case .light: "sun.max.fill"
    case .dark: "moon.fill"
    }
  }

  @MainActor func apply() {
    switch self {
    case .system: NSApp.appearance = nil
    case .light: NSApp.appearance = NSAppearance(named: .aqua)
    case .dark: NSApp.appearance = NSAppearance(named: .darkAqua)
    }
  }
}

// Observe both the system appearance and the same preference as Orb and Pip.
@propertyWrapper struct InterfaceColors: DynamicProperty {
  @Environment(\.colorScheme) private var appearance
  @AppStorage("sidekickTheme") private var theme = CompanionTheme.ocean

  var wrappedValue: InterfacePalette {
    InterfacePalette(theme: theme, dark: appearance == .dark)
  }
}

struct InterfacePalette {
  let theme: CompanionTheme
  let dark: Bool

  var bright: Color { theme.tones.1.mix(with: theme.accent, by: 0.60) }
  var deep: Color { theme.tones.0.mix(with: .black, by: 0.21) }
  var accent: Color { dark ? bright : deep }
  /// Filled controls. White text keeps 4.5:1 on every light theme.
  var fill: LinearGradient {
    LinearGradient(colors: dark ? [bright.mix(with: .white, by: 0.14), bright]
                                : [theme.tones.0, theme.tones.0.mix(with: .black, by: 0.14)],
                   startPoint: .top, endPoint: .bottom)
  }
  var onAccent: Color { dark ? ink : .white }
  var highlight: Color { accent }
  var text: Color { dark ? Color(white: 0.96) : Color(white: 0.10) }
  var canvas: Color {
    Color(white: dark ? 0.085 : 0.995).mix(with: theme.tones.1, by: dark ? 0.035 : 0.022)
  }
  var sidebar: Color {
    Color(white: dark ? 0.052 : 0.975).mix(with: theme.tones.1, by: dark ? 0.032 : 0.07)
  }
  var panel: Color {
    Color(white: dark ? 0.135 : 1).mix(with: theme.tones.1, by: dark ? 0.045 : 0.006)
  }
  var field: Color {
    Color(white: dark ? 0.065 : 0.985).mix(with: theme.tones.1, by: dark ? 0.03 : 0.025)
  }
  /// Panels that float over other apps stay opaque enough to read on any page.
  var floating: Color {
    Color(white: dark ? 0.12 : 0.995).mix(with: theme.tones.1, by: dark ? 0.07 : 0.02)
  }
  var good: Color { dark ? Color(red: 0.42, green: 0.88, blue: 0.62) : Color(red: 0.05, green: 0.46, blue: 0.28) }
  var raised: Color { dark ? Color(white: 0.22).mix(with: bright, by: 0.10) : .white }
  var wash: Color { accent.opacity(dark ? 0.12 : 0.09) }
  var selection: Color { accent.opacity(dark ? 0.24 : 0.15) }
  var detail: Color { text.opacity(dark ? 0.76 : 0.73) }
  var hairline: Color { text.opacity(dark ? 0.16 : 0.12) }
  var critical: Color {
    dark ? Color(red: 1, green: 0.56, blue: 0.57) : Color(red: 0.68, green: 0.10, blue: 0.19)
  }
}

struct Icon: View {
  var body: some View {
    ZStack {
      RoundedRectangle(cornerRadius: 210).fill(
        LinearGradient(
          colors: [Color(red: 0.87, green: 0.83, blue: 1), lilac], startPoint: .top,
          endPoint: .bottom))
      CompanionFace().padding(33)
    }.frame(width: 890, height: 890).frame(width: 1024, height: 1024)
  }
}

struct Pressable: ButtonStyle {
  @Environment(\.isEnabled) private var enabled

  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .opacity(!enabled ? 0.5 : (configuration.isPressed ? 0.68 : 1))
  }
}

private struct Cap: View {
  @InterfaceColors private var scheme
  let key: String
  init(_ key: String) { self.key = key }

  var body: some View {
    Text(key).font(.system(size: 13, weight: .semibold, design: .rounded))
      .padding(.horizontal, 9).frame(minWidth: 29, minHeight: 25)
      .background {
        RoundedRectangle(cornerRadius: 7).fill(scheme.text.opacity(scheme.dark ? 0.30 : 0.20)).offset(y: 1.5)
        RoundedRectangle(cornerRadius: 7).fill(scheme.raised)
        RoundedRectangle(cornerRadius: 7).strokeBorder(scheme.hairline)
      }
  }
}

/// The voice, drawn from the microphone while it is on and at rest otherwise.
/// Only this canvas observes the meter.
private struct StageWave: View {
  @InterfaceColors private var scheme
  @ObservedObject var meter: Meter
  let listening: Bool
  private static let rest: [CGFloat] = [0.10, 0.16, 0.30, 0.58, 0.34, 0.14, 0.24, 0.50, 0.80, 0.46, 0.26, 0.14, 0.09]

  var body: some View {
    let levels = meter.levels.suffix(Self.rest.count).map { CGFloat(min(1, max($0, 0))) }
    Canvas { context, size in
      let count = Self.rest.count, step = size.width / CGFloat(count), width: CGFloat = 5
      for index in 0..<count {
        // The newest level sits beside the companion and travels outward.
        let value = listening && levels.count == count ? max(0.07, levels[index]) : Self.rest[index]
        let height = max(width, size.height * value)
        let bar = CGRect(x: (CGFloat(index) + 0.5) * step - width / 2, y: (size.height - height) / 2,
                         width: width, height: height)
        let fade = 0.16 + 0.44 * Double(index + 1) / Double(count)
        context.fill(Path(roundedRect: bar, cornerRadius: width / 2),
                     with: .color((scheme.dark ? scheme.bright : scheme.deep).opacity(scheme.dark ? fade : fade * 0.72)))
      }
    }.frame(height: 92).accessibilityHidden(true)
  }
}

private struct Banner: View {
  @InterfaceColors private var scheme
  @ObservedObject var session: Session

  private var listening: Bool { !session.liveMode && session.phase == .listening }

  var body: some View {
    VStack(spacing: 8) {
      HStack(spacing: 22) {
        StageWave(meter: session.meter, listening: listening)
        CompanionPortrait(size: 138, state: listening ? "Listening" : "Idle").fixedSize()
        StageWave(meter: session.meter, listening: listening).scaleEffect(x: -1)
      }.padding(.horizontal, Metrics.margin)
      Text("Dictation").font(.system(size: 32, weight: .heavy, design: .rounded)).tracking(-0.8)
        .accessibilityAddTraits(.isHeader)
    }
    .frame(maxWidth: .infinity).padding(.top, 34).padding(.bottom, 14)
    .background(Stage())
  }
}

struct Home: View {
  @InterfaceColors private var scheme
  @ObservedObject var session: Session
  @AppStorage("hold") private var hold = false
  @AppStorage("adaptiveHold") private var auto = false
  @AppStorage(ReturnKey.setting) private var submitOnReturn = false
  @State private var shortcutRetried = false

  private var downloading: Bool { session.phase == .loading }
  private var listening: Bool { !session.liveMode && session.phase == .listening }
  private var setup: Bool { !session.prepared || !session.inputReady }

  var body: some View {
    VStack(spacing: 0) {
      Banner(session: session)
      VStack(spacing: 14) {
        Group {
          if setup {
            setupInstructions
          } else if !session.shortcut {
            shortcutConflict
          } else {
            shortcuts
          }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        Button(action: primaryAction) {
          primaryLabel
        }
        .buttonStyle(PrimaryButton(height: 48, wide: true))
        .disabled(session.busy && session.phase != .listening && !downloading)
        Label("On device  ·  US English  ·  No audio saved", systemImage: "lock.fill")
          .font(.system(size: 12, weight: .medium)).foregroundStyle(scheme.detail)
      }
      .padding(.horizontal, Metrics.margin).padding(.top, 10).padding(.bottom, 24)
    }.foregroundStyle(scheme.text).background(scheme.canvas)
  }

  @ViewBuilder private var primaryLabel: some View {
    if downloading {
      Label("Cancel download", systemImage: "xmark.circle")
    } else if listening {
      Label("Finish dictation", systemImage: "checkmark")
    } else if !session.prepared {
      Label("Set up voice", systemImage: "waveform")
    } else if !session.inputReady {
      Label("Allow typing", systemImage: "keyboard")
    } else {
      Label("Start dictation", systemImage: "mic.fill")
    }
  }

  private func primaryAction() {
    if downloading {
      session.cancel()
    } else if listening {
      session.toggle()
    } else if !session.prepared {
      session.showSetup()
    } else if !session.inputReady {
      session.enableTyping()
    } else if session.requestDictation?() ?? true {
      session.toggle()
    }
  }

  private var setupInstructions: some View {
    VStack(alignment: .leading, spacing: 18) {
      Text("One-time setup").font(.system(size: 18, weight: .bold, design: .rounded))
      step(
        1, ready: session.prepared, title: "Set up voice",
        detail: session.prepared
          ? "Your speech model is ready."
          : "Use your Live model if it qualifies, or set up Dictation only."
      )
      if downloading {
        HStack {
          ProgressView(value: Double(session.progress), total: 100)
            .tint(scheme.highlight).accessibilityLabel("Model download")
          Text("\(session.progress)%").monospacedDigit()
        }
      } else {
        step(
          2, ready: session.inputReady, title: "Type at your cursor",
          detail: session.typingDescription)
      }
    }
  }

  private func step(_ index: Int, ready: Bool, title: String, detail: String) -> some View {
    HStack(alignment: .top, spacing: 11) {
      Group {
        if ready { Image(systemName: "checkmark") } else { Text("\(index)") }
      }.font(.system(size: 13, weight: .bold, design: .rounded))
        .frame(width: 26, height: 26).background(scheme.wash, in: Circle())
        .accessibilityLabel(ready ? "Complete" : "Step \(index)")
      VStack(alignment: .leading, spacing: 4) {
        Text(title).font(.system(size: 14, weight: .semibold))
        Text(detail).foregroundStyle(scheme.detail).fixedSize(horizontal: false, vertical: true)
      }
    }.accessibilityElement(children: .combine)
  }

  private var shortcutConflict: some View {
    VStack(alignment: .leading, spacing: 13) {
      Label(
        shortcutRetried ? "Shortcut still unavailable" : "Shortcut unavailable",
        systemImage: "keyboard"
      )
      .font(.system(size: 17, weight: .bold, design: .rounded))
      Text(
        session.shortcutIssue
          ?? "Choose another shortcut or quit the app using \(session.binding.spokenName) and try again."
      )
      .lineSpacing(2).foregroundStyle(scheme.detail).fixedSize(horizontal: false, vertical: true)
      ShortcutPicker(session: session)
      Button {
        session.retryShortcut()
        shortcutRetried = !session.shortcut
      } label: {
        Label("Retry \(session.binding.spokenName)", systemImage: "arrow.clockwise")
      }.buttonStyle(QuietButton()).disabled(session.busy)
    }
  }

  private var shortcuts: some View {
    VStack(alignment: .leading, spacing: 0) {
      Text(
        submitOnReturn
          ? "Return can send when the paper plane fills in."
          : "Click a text field, then use these shortcuts."
      )
      .font(.system(size: 14, weight: .medium)).foregroundStyle(scheme.detail)
      .padding(.leading, 4).padding(.bottom, 12)
      Panel(padding: 0) {
        VStack(spacing: 0) {
          shortcut(
            auto ? "Press or hold to talk" : (hold ? "Hold to talk" : "Start talking"),
            symbol: "mic"
          ) {
            dictationKeys(expanded: true)
          }
          RowDivider(inset: 32)
          shortcut("Insert text", symbol: "character.cursor.ibeam") {
            if hold && !auto {
              Text("Release or").foregroundStyle(scheme.detail)
              Cap("Return ↩").help("Return or keypad Enter")
            } else {
              Cap("Return ↩").help("Return or keypad Enter")
              Text("or").foregroundStyle(scheme.detail)
              dictationKeys(expanded: false)
            }
          }
          RowDivider(inset: 32)
          shortcut("Discard", symbol: "xmark") { Cap("Esc") }
        }.padding(.horizontal, 16).padding(.vertical, 4)
      }
      if auto {
        Text("When you hold the shortcut, release it to insert.")
          .foregroundStyle(scheme.detail).padding(.top, 4)
      }
    }
  }

  private func dictationKeys(expanded: Bool) -> some View {
    let shortcut = session.binding
    return HStack(spacing: 6) {
      Cap(expanded && shortcut == .optionSpace ? "⌥ Option" : shortcut.modifiersLabel)
      Cap("Space")
    }
    .accessibilityElement(children: .ignore).accessibilityLabel(shortcut.spokenName)
    .help(shortcut.spokenName)
  }

  private func shortcut<Keys: View>(_ label: String, symbol: String, @ViewBuilder keys: () -> Keys)
    -> some View
  {
    HStack(spacing: 8) {
      Image(systemName: symbol).font(.system(size: 14, weight: .medium))
        .foregroundStyle(scheme.highlight).frame(width: 24).accessibilityHidden(true)
      Text(label).font(.system(size: 14, weight: .semibold))
      Spacer()
      keys()
    }.frame(height: 50).accessibilityElement(children: .combine)
  }
}

private struct Elapsed: View {
  @InterfaceColors private var scheme
  let start: Date?
  let live: Bool

  var body: some View {
    if let start {
      TimelineView(.periodic(from: start, by: 1)) { time in
        elapsed(max(0, Int(time.date.timeIntervalSince(start))))
      }
    } else {
      elapsed(0)
    }
  }

  private func elapsed(_ seconds: Int) -> some View {
    let remaining = max(0, Capture.maximumSeconds - seconds)
    let ending = !live && remaining <= 30
    let clock = String(format: "%d:%02d", seconds / 60, seconds % 60)
    return Text(ending ? "\(remaining)s left" : clock)
      .font(.system(size: 13, weight: .semibold, design: .rounded)).monospacedDigit()
      .foregroundStyle(ending ? scheme.critical : scheme.text)
      .accessibilityLabel(ending ? "Recording ends in" : "Listening")
      .accessibilityValue(
        ending ? "\(remaining) seconds" : "\(seconds / 60) minutes, \(seconds % 60) seconds"
      )
      .help(live ? "Time in this recording segment. Live keeps listening between segments."
                 : "Recording stops automatically after \(Capture.maximumSeconds / 60) minutes.")
  }
}

// Only this canvas observes the microphone. Updating the meter shouldn't lay out
// the transcript or rebuild the dashboard at audio callback frequency.
private struct Waveform: View {
  let color: Color
  @ObservedObject var meter: Meter

  var body: some View {
    let levels = meter.levels.suffix(10).map { $0 }
    Canvas { context, size in
      guard !levels.isEmpty else { return }
      let step = size.width / CGFloat(levels.count)
      let thickness = min(4, step * 0.58)
      var bars = Path()
      for (index, value) in levels.enumerated() {
        let height = thickness + (size.height - thickness) * min(1, max(value, 0))
        let rect = CGRect(
          x: (CGFloat(index) + 0.5) * step - thickness / 2,
          y: (size.height - height) / 2, width: thickness, height: height)
        bars.addRoundedRect(
          in: rect, cornerSize: CGSize(width: thickness / 2, height: thickness / 2))
      }
      context.fill(
        bars,
        with: .linearGradient(
          Gradient(colors: [color.opacity(0.50), color, color]),
          startPoint: .zero, endPoint: CGPoint(x: size.width, y: 0)))
    }
    .frame(height: 26).accessibilityHidden(true)
  }
}

// Keep the finish glyph legible while the microphone starts.
private struct RecorderFinishStyle: ButtonStyle {
  func makeBody(configuration: Configuration) -> some View {
    configuration.label.opacity(configuration.isPressed ? 0.7 : 1)
  }
}

private struct RecorderBrand: View {
  var body: some View {
    HStack(spacing: 4) {
      Text("Sidekick").font(.system(size: 16, weight: .black, design: .rounded)).tracking(-0.5)
    }.fixedSize()
  }
}

struct Overlay: View {
  @InterfaceColors private var scheme
  @AppStorage("compact") private var compact = false
  @AppStorage("top") private var top = true
  @ObservedObject var session: Session

  private var modeTint: Color {
    scheme.theme.modeColor(live: session.liveMode, dark: scheme.dark)
  }
  var interactive = true
  var liveNote = ""
  private var liveText: Bool { !compact && !session.preview.isEmpty }

  var body: some View {
    Group {
      switch session.phase {
      case .preparing, .listening: recording
      case .retry: retry
      case .error: error
      case .ready, .loading:
        // The panel stays hosted between dictations. Keep it idle while hidden.
        Color.clear.frame(width: 0, height: 0).accessibilityHidden(true)
      case .finishing:
        VStack(spacing: 8) {
          if liveText && !top { transcript(follow: true).padding(.horizontal, 10).padding(.top, 6) }
          HStack(spacing: 9) {
            dismiss("Cancel")
            RecorderBrand().overlay { if interactive { RecorderHandle() } }
            Spacer(minLength: 0)
            Text(session.queued ? "Next dictation queued" : "Finishing…")
            Image(systemName: "circle.dotted")
              .font(.system(size: 17, weight: .bold)).foregroundStyle(modeTint)
              .symbolEffect(.rotate, options: .repeating)
              .frame(width: 32, height: 32).accessibilityHidden(true)
          }
          if liveText && top {
            transcript(follow: true).padding(.horizontal, 10).padding(.bottom, 6)
          }
        }.padding(8).frame(width: liveText || session.queued ? 390 : 326)
      }
    }
    .font(.system(size: 14, weight: .semibold, design: .rounded))
    .buttonStyle(Pressable()).foregroundStyle(scheme.text)
    .background(
      RoundedRectangle(cornerRadius: 24, style: .continuous).fill(scheme.floating)
        .shadow(color: .black.opacity(scheme.dark ? 0.34 : 0.16), radius: 6, y: 2)
    )
    .overlay {
      RoundedRectangle(cornerRadius: 24, style: .continuous).strokeBorder(
        LinearGradient(colors: [.white.opacity(scheme.dark ? 0.28 : 0.9), modeTint.opacity(scheme.dark ? 0.22 : 0.20)],
                       startPoint: .top, endPoint: .bottom))
    }
    .padding(.vertical, 9)
    .frame(width: 414, height: 174, alignment: top ? .top : .bottom)
  }

  private var recording: some View {
    let listening = session.phase == .listening
    let prompt = session.liveMode && !liveNote.isEmpty ? liveNote : (listening ? "Listening…" : "Preparing…")
    return VStack(spacing: 4) {
      HStack(spacing: 8) {
        dismiss(session.liveMode ? "End Live and discard this turn" : "Discard recording")
        VStack(spacing: 1) {
          Waveform(color: modeTint, meter: session.meter).frame(width: 42, height: 16).scaleEffect(x: 1, y: 0.58)
            .overlay { if interactive && session.liveMode { RecorderHandle() } }
          if session.liveMode {
            LiveModeButton(session: session, tint: modeTint)
          } else {
            Text("Dictation").font(.system(size: 10, weight: .semibold)).foregroundStyle(modeTint)
          }
        }
        .overlay { if interactive && !session.liveMode { RecorderHandle() } }
        if session.liveMode && !session.editingTurn {
          Button { session.expandedLive = false } label: {
            Image(systemName: "chevron.up").frame(width: 18, height: 26)
          }.help("Collapse Live transcript").accessibilityLabel("Collapse Live transcript")
        }
        if compact && !session.hasEdits {
          Text(verbatim: prompt).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
            .overlay { if interactive { RecorderHandle() } }
        } else if interactive {
          TranscriptEditor(session: session, text: session.preview)
            .frame(maxWidth: .infinity)
            .overlay(alignment: .leading) {
              if session.preview.isEmpty && !session.hasEdits {
                Text(verbatim: prompt).lineLimit(1).foregroundStyle(scheme.detail)
                  .allowsHitTesting(false)
              }
            }
            .help(session.liveMode ? "Editing turns off voice commands while recording continues." : "Click to edit while you speak.")
        } else {
          transcript(follow: true)
        }
        finishControls
      }
      if session.liveMode && session.editingTurn && listening {
        Text("Editing while recording. Voice commands are off.\nReturn sends to Live. Esc discards this turn and ends Live.")
          .font(.caption).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
      }
      if session.keysUnavailable {
        Text("Some shortcuts are unavailable. Use the buttons.").font(.caption)
      }
    }.padding(8).frame(width: 390)
  }

  @ViewBuilder private var finishControls: some View {
    let listening = session.phase == .listening
    Group {
      if session.screenShared {
        if session.liveMode { LivePauseButton(session: session) }
        Button { session.onEndLive?() } label: {
          Image(systemName: "display").foregroundStyle(modeTint).frame(width: 22, height: 26)
        }.help("Screen sharing is on. End Live").accessibilityLabel("End Live and stop sharing")
      }
      if session.returnPending || session.returnArmed {
        Image(systemName: session.returnArmed ? "paperplane.fill" : "paperplane")
          .font(.system(size: 16, weight: .semibold))
          .frame(width: 20, height: 24).fixedSize().foregroundStyle(modeTint)
          .contentTransition(.identity)
          .accessibilityLabel(session.returnArmed ? "Submit on Return" : "Connecting for Return")
          .help(
            session.returnArmed
              ? "Return also performs the field’s normal action. The checkmark only inserts."
              : "Return only inserts until the plane fills in.")
      }
      HStack(spacing: 5) {
        Circle().fill(listening ? scheme.critical : scheme.detail.opacity(0.5))
          .frame(width: 7, height: 7)
        Elapsed(start: listening ? session.startedAt : nil, live: session.liveMode)
      }.fixedSize().accessibilityElement(children: .combine).accessibilityHidden(!listening)
      Button {
        if session.phase == .listening { session.complete() }
      } label: {
        Image(systemName: "checkmark")
          .font(.system(size: 15, weight: .bold)).foregroundStyle(scheme.onAccent)
          .frame(width: 32, height: 32).background(modeTint.gradient, in: Circle())
          .contentShape(Circle())
      }.help(session.liveMode ? "Send to Live" : "Finish and insert").accessibilityLabel(session.liveMode ? "Send to Live" : "Finish and insert")
        .buttonStyle(RecorderFinishStyle()).disabled(!listening).fixedSize()
    }
  }

  private func transcript(follow: Bool) -> some View {
    let text = Text(session.preview)
      .font(.system(size: 15, weight: .medium)).lineSpacing(2)
      .frame(maxWidth: .infinity, alignment: .leading)
      .fixedSize(horizontal: false, vertical: true)
    return ViewThatFits(in: .vertical) {
      text
      ScrollView {
        text.padding(.trailing, 8)
      }
      .defaultScrollAnchor(follow ? .bottom : .top)
      .mask(
        LinearGradient(
          stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.13)],
          startPoint: follow ? .top : .bottom, endPoint: follow ? .bottom : .top)
      )
    }.frame(maxHeight: 63).fixedSize(horizontal: false, vertical: true)
  }

  private var retry: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 9) {
        VStack(spacing: 2) {
          ForEach(0..<3, id: \.self) { _ in
            HStack(spacing: 2) {
              Circle().frame(width: 3, height: 3)
              Circle().frame(width: 3, height: 3)
            }
          }
        }.foregroundStyle(scheme.detail).accessibilityHidden(true)
        transcript(follow: false)
      }
      .padding(.horizontal, 8).contentShape(Rectangle())
      .onDrag { NSItemProvider(object: session.preview as NSString) }
      .help("Drag your words into a text field.")
      Divider()
      HStack(spacing: 9) {
        Text(session.inputReady ? session.notice : "Allow typing to insert this text.")
          .foregroundStyle(scheme.detail)
          .font(.system(size: 13, weight: .medium)).fixedSize(horizontal: false, vertical: true)
          .padding(.leading, 6)
        Spacer(minLength: 0)
        if session.retryTitle == "Retry" {
          Button("Copy") { session.copyTranscript() }
            .fixedSize().help("Copy transcript to paste with ⌘V")
        }
        if session.inputReady {
          action(session.retryTitle, perform: session.retryInsertion)
        } else {
          action("Allow typing", perform: session.enableTyping)
        }
        dismiss("Dismiss transcript")
      }
    }.padding(.top, 16).padding(.horizontal, 11).padding(.bottom, 10).frame(width: 390)
  }

  private var error: some View {
    VStack(spacing: 10) {
      HStack(alignment: .top, spacing: 10) {
        Image(systemName: "exclamationmark.circle.fill")
          .font(.system(size: 17)).foregroundStyle(scheme.critical).padding(.top, 6)
        let message = Text(session.notice).font(.system(size: 14, weight: .medium))
          .lineSpacing(2).fixedSize(horizontal: false, vertical: true)
          .frame(maxWidth: .infinity, alignment: .leading)
        ViewThatFits(in: .vertical) {
          message
          ScrollView { message }
        }.frame(maxHeight: 78).fixedSize(horizontal: false, vertical: true).padding(.top, 6)
        dismiss("Dismiss")
      }
      if let label = session.recoveryAction {
        action(label, perform: session.resolveError)
      }
    }
    .padding(.leading, 16).padding(.trailing, 11).padding(.vertical, 12)
    .frame(width: 390)
  }

  private func dismiss(_ label: String) -> some View {
    Button {
      session.discardRecording()
    } label: {
      Image(systemName: "xmark").font(.system(size: 12, weight: .bold))
        .frame(width: 32, height: 32).background(scheme.text.opacity(0.08), in: Circle())
        .contentShape(Circle())
    }.help(label).accessibilityLabel(label)
  }

  private func action(_ title: String, perform: @escaping () -> Void) -> some View {
    Button(action: perform) {
      Text(title).foregroundStyle(scheme.onAccent).padding(.horizontal, 14)
        .frame(height: 32).background(modeTint.gradient, in: Capsule()).contentShape(Capsule())
    }.fixedSize()
  }
}

private struct LiveModeButton: View {
  let session: Session
  let tint: Color

  var body: some View {
    Button {
      _ = session.requestDictation?()
    } label: {
      HStack(spacing: 3) {
        Text("Live").font(.system(size: 11, weight: .semibold, design: .rounded))
        Image(systemName: "chevron.up.chevron.down").font(.system(size: 8, weight: .bold))
      }.foregroundStyle(tint).frame(height: 25).contentShape(Rectangle())
    }.buttonStyle(.plain).help("Switch to Dictation").accessibilityLabel("Switch to Dictation")
  }
}

private struct LivePauseButton: View {
  let session: Session
  var body: some View {
    Button { session.onPauseLive?() } label: {
      Image(systemName: "pause.fill").font(.system(size: 10, weight: .bold))
        .frame(width: 20, height: 25).contentShape(Rectangle())
    }.buttonStyle(.plain).help("Pause Live and discard this turn").accessibilityLabel("Pause Live and discard this turn")
  }
}

struct BubbleLayout: Equatable {
  static let pillWidth: CGFloat = 204
  let edge: CGFloat
  let small: Bool
  var scale: CGFloat { min(1.26, max(0.85, 1 + (edge - 56) / 186)) }
  var size: CGSize {
    let base = small ? CGSize(width: Self.pillWidth, height: 30) : CGSize(width: 414, height: 174)
    return CGSize(width: ceil(base.width * scale), height: ceil(base.height * scale))
  }
}

struct RecorderSurface: View {
  @ObservedObject var session: Session
  @ObservedObject var live: LiveController
  let layout: BubbleLayout
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @InterfaceColors private var scheme
  @State private var hovering = false
  @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver

  private var standalone: Bool { layout.small && !session.inlineLiveControls }

  private var label: String {
    if live.working && !live.controlEnabled { return "Simulating…" }
    if !live.actionHint.isEmpty { return live.actionHint }
    if standalone { return live.working ? "Working…" : "" }
    if session.phase == .preparing { return "Starting…" }
    if session.hearingVoice { return "Listening" }
    if live.working {
      return ["Starting Live", "Reading screen", "Working", "Waiting"].contains(live.status)
        ? live.status : "Thinking…"
    }
    if session.recognizing { return "Thinking…" }
    return "Listening"
  }

  private func caption(_ note: String) -> some View {
    Text(verbatim: note).lineLimit(1).minimumScaleFactor(0.82)
      .font(.system(size: 11, weight: .semibold, design: .rounded))
      .contentTransition(.opacity)
  }

  var body: some View {
    Group {
      if layout.small {
        let tint = scheme.theme.modeColor(live: true, dark: scheme.dark)
        let note = label
        let controls = !standalone && (hovering || voiceOver)
        HStack(spacing: 3) {
          if controls {
            LiveModeButton(session: session, tint: tint)
              .transition(.opacity)
            Capsule().fill(scheme.hairline).frame(width: 1, height: 12).padding(.horizontal, 2)
              .transition(.opacity)
          }
          if standalone {
            caption(note).frame(height: 26).accessibilityLabel("Live. " + note)
          } else {
            Button { session.expandedLive = true } label: {
              HStack(spacing: 5) {
                Waveform(color: tint, meter: session.meter).frame(width: 20, height: 12)
                caption(note)
              }
              .frame(maxWidth: controls ? .infinity : nil)
              .frame(height: 26).contentShape(Rectangle())
            }
            .accessibilityLabel("Live microphone on. " + note + (session.screenShared ? ". Screen sharing on" : ""))
            .accessibilityHint("Expand the transcript")
            .help("Show Live transcript")
          }
          if controls {
            if session.screenShared {
              Image(systemName: "display").font(.system(size: 10)).foregroundStyle(tint)
                .accessibilityLabel("Screen on")
              LivePauseButton(session: session)
            }
            Button { session.onEndLive?() } label: {
              Image(systemName: "stop.fill").font(.system(size: 10))
                .frame(width: 22, height: 26).contentShape(Rectangle())
            }.help("Stop Live").accessibilityLabel("Stop Live").transition(.opacity)
          }
        }
        .buttonStyle(.plain).foregroundStyle(scheme.text)
        .padding(.leading, 10).padding(.trailing, controls ? 4 : 10)
        .background(scheme.floating.opacity(0.97), in: Capsule())
        .overlay(Capsule().strokeBorder(tint.opacity(0.45), lineWidth: 1).allowsHitTesting(false))
        .contentShape(Capsule())
        .onHover { hovering = !standalone && $0 }
        .onDisappear { hovering = false }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: controls)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: note)
        .frame(width: BubbleLayout.pillWidth, height: 30)
      } else {
        Overlay(session: session, liveNote: live.actionHint)
      }
    }
    .scaleEffect(layout.scale)
    .frame(width: layout.size.width, height: layout.size.height)
  }
}
