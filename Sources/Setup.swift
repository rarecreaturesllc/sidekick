import AVFoundation
import FreefallCore
import SwiftUI

enum SetupStep: String {
  case model, voice, access, finish, dictation, done

  var dictationOnly: Bool { self == .dictation || self == .done }
  var pages: [SetupStep] {
    dictationOnly ? [.dictation, .done] : [.model, .voice, .access, .finish]
  }
  var last: Bool { self == .finish || self == .done }
  var previous: SetupStep? { pages.prefix { $0 != self }.last }
  var next: SetupStep? { pages.drop { $0 != self }.dropFirst().first }

  var label: String {
    switch self {
    case .voice, .dictation: "Voice & typing"
    case .access: "Screen access"
    case .model: "Local model"
    case .finish, .done: "First steps"
    }
  }

  var title: String {
    switch self {
    case .voice: "Set up your voice"
    case .dictation: "Set up Dictation"
    case .access: "Choose what Live can do"
    case .model: "Run Live on this Mac"
    case .finish, .done: "Meet your Sidekick"
    }
  }

  var detail: String {
    switch self {
    case .dictation:
      "Type with your voice on this Mac. You can add Live later from the setup guide."
    case .done:
      "Click the menu bar icon to change your shortcut, customize your companion or set up Live later."
    case .voice:
      "Dictation and Live share one speech engine. Your words are transcribed on this Mac."
    case .access:
      "Dictation works without these permissions. Live only sees your screen when you start sharing."
    case .model:
      "Choose a model for Live. Sidekick will check whether it can also handle dictation on this Mac."
    case .finish:
      "Click the mode below your companion to switch between Dictation and Live. Open settings from the menu bar."
    }
  }
}

private enum SetupPermission: String {
  case screen = "ScreenCapture"
  case control = "Accessibility"
  case escape = "ListenEvent"
}

extension Session {
  var typingDescription: String {
    if nativeInputReady { return "Ready to insert at your cursor with your usual keyboard." }
    if inputReady { return "Direct typing is on. Enable Submit on Return in Settings to send in compatible apps." }
    return "Allow Sidekick in \(ControlPermission.name()) to type at your cursor."
  }
}

struct SetupView: View {
  @ObservedObject var session: Session
  @ObservedObject var models: LocalModelManager
  @ObservedObject var voice: VoiceRouter
  let finish: () -> Void

  @InterfaceColors private var scheme
  @AppStorage("sidekickSetupPageV3") private var step = SetupStep.model
  @State private var tested: LiveModel?
  @State private var initialized = false
  @State private var lastAccess = ""
  @State private var mic = AVAuthorizationStatus.notDetermined
  @State private var screen = false
  @State private var control = false
  @State private var escape = false
  @State private var tried = Set<SetupPermission>()
  @State private var advance = false
  @State private var downloading = false

  private var qualified: Bool {
    models.isReady && tested == models.selection && voice.evaluated && !voice.checking
  }

  // Gate every navigation path, including relaunch on a later page.
  private var page: SetupStep {
    step.dictationOnly || qualified ? step : .model
  }

  private func ready(_ page: SetupStep) -> Bool {
    switch page {
    case .voice, .dictation: session.prepared && session.inputReady && mic == .authorized && session.shortcut
    case .access: screen && control && escape
    case .model: qualified
    case .finish, .done: false
    }
  }

  private func go(_ destination: SetupStep) {
    guard destination == .model || destination.dictationOnly || qualified else { return }
    let addingLive = step.dictationOnly && destination == .model
    advance = false
    step = destination
    if addingLive { evaluateModel() }
  }

  private func chooseDictation() {
    if models.busy { models.pause() }
    tested = nil
    voice.dictationOnly(session: session)
    go(.dictation)
  }

  private func evaluateModel() {
    guard !step.dictationOnly else { return }
    tested = nil
    guard models.isReady else {
      voice.invalidate(session: session)
      go(.model)
      return
    }
    voice.evaluate(models: models, session: session)
    tested = models.selection
  }

  private func next() {
    if let destination = page.next {
      go(destination)
    } else if page.last {
      step = .model
      finish()
    }
  }

  private func refresh() {
    mic = AVCaptureDevice.authorizationStatus(for: .audio)
    if page == .voice || page == .dictation || page.last { session.refreshInput() }
    if page == .access || page == .finish {
      screen = CGPreflightScreenCaptureAccess()
      control = AXIsProcessTrusted()
      escape = CGPreflightListenEventAccess()
    }
    let access = "Mic \(mic.rawValue) · input \(session.inputReady) · shortcut \(session.shortcut)"
      + ((page == .access || page == .finish) ? " · screen \(screen) · control \(control) · monitoring \(escape)" : "")
    if access != lastAccess {
      lastAccess = access
      let log = Diagnostics.shared
      let id = log.begin("Setup")
      log.event(page.label, access, id: id, suspected: mic == .denied || mic == .restricted)
      log.finish(id, "Permissions checked")
    }
  }

  var body: some View {
    HStack(spacing: 0) {
      sidebar
      VStack(alignment: .leading, spacing: 0) {
        Text(page.title).font(.system(size: 28, weight: .bold, design: .rounded)).tracking(-0.4)
          .accessibilityAddTraits(.isHeader)
        Text(page.detail).font(.system(size: 14)).lineSpacing(2)
          .foregroundStyle(scheme.detail).fixedSize(horizontal: false, vertical: true)
          .padding(.top, 6).padding(.bottom, 18)
        ScrollView {
          VStack(alignment: .leading, spacing: 10) {
            switch page {
            case .voice, .dictation: voiceSettings
            case .access: access
            case .model: modelSettings
            case .finish, .done: summary
            }
          }.frame(width: Self.column, alignment: .leading).padding(.horizontal, 4).padding(.bottom, 8)
        }.scrollBounceBehavior(.basedOnSize).padding(.horizontal, -4).id(page)
        RowDivider().padding(.bottom, 16)
        HStack {
          if page == .model {
            Button(action: chooseDictation) {
              Label("Dictation only", systemImage: "waveform")
            }.buttonStyle(QuietButton(height: 36))
          } else {
            Button {
              go(page.previous ?? .model)
            } label: {
              Label(page == .dictation ? "Add Live" : "Back", systemImage: "chevron.left")
            }.buttonStyle(QuietButton(height: 36))
          }
          Spacer()
          if page != .model || qualified {
            let primary = ready(page) || page.last
            let label = page.last ? "Open Sidekick" : ready(page) ? "Continue" : "Skip for now"
            if primary {
              Button(label, action: next).buttonStyle(PrimaryButton(height: 36)).keyboardShortcut(.defaultAction)
            } else {
              Button(label, action: next).buttonStyle(QuietButton(height: 36))
            }
          } else if !models.busy && !voice.checking {
            Text("No Live download needed").foregroundStyle(scheme.detail)
          }
        }.disabled(session.phase == .loading)
      }.frame(width: Self.column).padding(.top, 44).padding(.bottom, 22)
        .padding(.horizontal, 30).foregroundStyle(scheme.text)
    }
    .frame(width: Metrics.setup.width, height: Metrics.setup.height).background(scheme.canvas)
    .onAppear {
      guard !initialized else { return }
      initialized = true
      if step.dictationOnly {
        voice.dictationOnly(session: session)
      } else {
        evaluateModel()
      }
    }
    .task(id: page) {
      while !Task.isCancelled {
        refresh()
        if advance && ready(page) {
          try? await Task.sleep(for: .milliseconds(750))
          if !Task.isCancelled && advance && ready(page) {
            next()
            return
          }
        }
        try? await Task.sleep(for: .seconds(1))
      }
    }
    .onChange(of: models.isReady ? models.selection : nil) { _, installed in
      guard !step.dictationOnly else { return }
      evaluateModel()
      if installed != nil && step == .model { advance = true }
    }
  }

  private static let rail: CGFloat = 216
  private static let column = Metrics.setup.width - rail - 60

  private var sidebar: some View {
    VStack(spacing: 6) {
      CompanionPortrait(size: 116)
      Text("Sidekick").font(.system(size: 24, weight: .heavy, design: .rounded)).tracking(-0.6)
        .padding(.top, 2).padding(.bottom, 32)
      ForEach(Array(page.pages.enumerated()), id: \.element) { index, page in
        let selected = self.page == page
        Button {
          go(page)
        } label: {
          HStack(spacing: 10) {
            Group {
              if ready(page) {
                Image(systemName: "checkmark").accessibilityLabel("Complete")
              } else {
                Text("\(index + 1)")
              }
            }.font(.system(size: 12, weight: .bold, design: .rounded))
              .frame(width: 24, height: 24)
              .background(selected ? ink.opacity(0.14) : .white.opacity(0.16), in: Circle())
            Text(page.label).font(.system(size: 14, weight: .semibold, design: .rounded))
            Spacer()
          }.padding(11).contentShape(Rectangle())
            .foregroundStyle(selected ? ink : .white)
            .background(selected ? scheme.bright : .clear, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
        }.buttonStyle(Pressable()).accessibilityAddTraits(selected ? .isSelected : [])
          .disabled(session.phase == .loading || (!step.dictationOnly && !qualified && page != .model))
      }
      Spacer()
    }.padding(.top, 58).padding(.horizontal, 14).frame(width: Self.rail)
      .foregroundStyle(.white)
      .background(
        MeshGradient(
          width: 2, height: 3, points: [[0, 0], [1, 0], [0, 0.34], [1, 0.26], [0, 1], [1, 1]],
          colors: [
            ink.mix(with: scheme.theme.tones.0, by: 0.55), ink.mix(with: scheme.theme.tones.1, by: 0.45),
            ink.mix(with: scheme.theme.tones.1, by: 0.30), ink.mix(with: scheme.theme.tones.0, by: 0.60),
            ink, ink.mix(with: scheme.theme.tones.0, by: 0.14),
          ]))
  }

  private func row(
    _ icon: String, _ name: String, _ description: String, done: Bool,
    action: String, run: @escaping () -> Void
  ) -> some View {
    HStack(spacing: 12) {
      Image(systemName: icon).font(.system(size: 17, weight: .medium))
        .frame(width: 36, height: 36).foregroundStyle(scheme.highlight)
        .background(scheme.wash, in: RoundedRectangle(cornerRadius: 11))
      VStack(alignment: .leading, spacing: 4) {
        Text(name).font(.system(size: 15, weight: .semibold, design: .rounded))
        Text(description).font(.system(size: 13)).foregroundStyle(scheme.detail).lineSpacing(1)
      }.frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true)
      if done {
        Image(systemName: "checkmark.circle.fill").font(.title2).foregroundStyle(scheme.good)
          .accessibilityLabel("Ready")
      } else {
        Button(action: run) {
          Text(action).fixedSize()
        }.buttonStyle(QuietButton()).accessibilityLabel("\(action) \(name)")
      }
    }.padding(15).frame(minHeight: 86)
      .background(scheme.panel, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
      .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(scheme.hairline))
  }

  @ViewBuilder private var modelSettings: some View {
    LocalModelView(manager: models).tint(scheme.highlight).disabled(voice.checking)
    if voice.checking {
      HStack {
        ProgressView().controlSize(.small)
        Text("Checking dictation accuracy and speed on this Mac…")
      }.accessibilityElement(children: .combine)
    } else if qualified {
      Label(voice.reason, systemImage: voice.usesModel ? "checkmark.circle.fill" : "waveform")
        .foregroundStyle(scheme.detail).fixedSize(horizontal: false, vertical: true)
    }
  }

  @ViewBuilder private var voiceSettings: some View {
    if voice.usesModel && !step.dictationOnly {
      row("waveform", models.selection.title, "Ready for dictation. No extra download needed.",
          done: true, action: "") {}
    } else {
      speechDownload
    }
    permissions
  }

  @ViewBuilder private var speechDownload: some View {
    let loading = session.phase == .loading
    let failed = downloading && session.phase == .error
    row(
      "waveform", "Parakeet V3",
      loading
        ? "Installing on this Mac · \(session.progress)%"
        : session.prepared ? "Ready for on-device dictation."
        : step.dictationOnly ? "Turns your voice into text on this Mac." : voice.reason,
      done: session.prepared, action: loading ? "Cancel" : failed ? "Retry" : "Download"
    ) {
      if loading {
        session.cancel()
      } else {
        downloading = true
        advance = true
        session.prepareModel()
      }
    }.disabled(session.busy && !loading)
    if loading {
      ProgressView(value: Double(session.progress), total: 100).tint(scheme.highlight)
    } else if failed {
      Text(session.notice).foregroundStyle(scheme.critical).textSelection(.enabled)
    }
  }

  @ViewBuilder private var permissions: some View {
    let blocked = mic == .denied || mic == .restricted
    row(
      "mic", "Microphone",
      blocked
        ? "Turn on Sidekick under Microphone in Privacy & Security."
        : "Listens when you start a voice session.",
      done: mic == .authorized, action: blocked ? "Settings" : "Allow"
    ) {
      advance = true
      if blocked {
        privacy("Microphone")
      } else {
        AVCaptureDevice.requestAccess(for: .audio) { _ in }
      }
    }
    row(
      "keyboard", "Text input", session.typingDescription,
      done: session.inputReady, action: "Allow"
    ) {
      advance = true
      session.enableTyping()
    }
    if !session.shortcut {
      Text(session.shortcutIssue ?? "Choose an available shortcut.")
      ShortcutPicker(session: session)
    }
  }

  private func open(_ pane: String) {
    if let url = URL(string: "x-apple.systempreferences:" + pane) { NSWorkspace.shared.open(url) }
  }

  private func privacy(_ key: String) {
    open("com.apple.preference.security?Privacy_" + key)
  }

  private func request(_ permission: SetupPermission) {
    advance = true
    guard tried.insert(permission).inserted else {
      privacy(permission.rawValue)
      return
    }
    switch permission {
    case .screen: _ = CGRequestScreenCaptureAccess()
    case .control:
      let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
      _ = AXIsProcessTrustedWithOptions(options as CFDictionary)
    case .escape: _ = CGRequestListenEventAccess()
    }
    refresh()
  }

  @ViewBuilder private var access: some View {
    row(
      "display", "Screen Recording", "Lets Live see the screen or app you choose to share.",
      done: screen, action: tried.contains(.screen) ? "Settings" : "Allow"
    ) { request(.screen) }
    row(
      "cursorarrow.click", ControlPermission.name(),
      ControlPermission.name() == ControlPermission.overrideName
        ? "Masks password fields and permits actions. Choose which apps Sidekick may control."
        : "Lets Live click and type in other apps and mask password fields.",
      done: control, action: tried.contains(.control) ? "Settings" : "Allow"
    ) { request(.control) }
    row(
      "escape", "Input Monitoring", "Lets you press Escape twice to stop Drive mode.",
      done: escape, action: tried.contains(.escape) ? "Settings" : "Allow"
    ) { request(.escape) }
    Text("Turn on Sidekick in Privacy & Security. If macOS asks, choose Quit & Reopen to finish.")
      .foregroundStyle(scheme.detail).fixedSize(horizontal: false, vertical: true)
  }

  @ViewBuilder private var summary: some View {
    let typing: SetupStep = step.dictationOnly ? .dictation : .voice
    row(
      "mic", "Dictation",
      ready(typing)
        ? "Click a text field and press \(session.binding.label) to start. Press it again to insert your words."
        : "Finish voice and typing setup to dictate at your cursor.",
      done: ready(typing), action: "Set up"
    ) { go(typing) }
    if !step.dictationOnly {
      row(
        "display", "Local Live",
        models.isReady && screen && control
          ? "Open Live to choose what to share and start a session."
          : "Finish screen access and install your local model.",
        done: models.isReady && screen && control, action: "Set up"
      ) { go(screen && control ? .model : .access) }
      if !escape {
        row(
          "cursorarrow.click", "Drive shortcut",
          "Enable Input Monitoring to stop Drive with a double press of Escape.",
          done: false, action: "Review"
        ) { go(.access) }
      }
    }
    Text("Drag your companion to move it. Double-click to flag a problem. Diagnostics keeps 24 hours of activity on this Mac. Request text is off by default.")
      .foregroundStyle(scheme.detail).fixedSize(horizontal: false, vertical: true)
  }
}
