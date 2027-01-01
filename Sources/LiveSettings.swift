import AppKit
@preconcurrency import FreefallClient
import FreefallCore
import SwiftUI

struct LiveSettings: View {
  @InterfaceColors private var scheme
  @ObservedObject var controller: LiveController
  @State private var screenAllowed = false
  @State private var accessAllowed = false
  @State private var inputAllowed = false
  @FocusState private var asking: Bool

  private func permissions() {
    screenAllowed = CGPreflightScreenCaptureAccess()
    accessAllowed = AXIsProcessTrusted()
    inputAllowed = CGPreflightListenEventAccess()
  }

  private func privacy(_ key: String) {
    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_" + key)!)
  }

  private var empty: Bool { controller.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

  var body: some View {
    PageScroll(title: "Live") { state } content: {
      composer
      if !controller.demo { consent.padding(.top, 12) }
      Group {
        if !controller.demo {
          SectionTitle("What Live can do")
          actions
          if !screenAllowed || !accessAllowed || (controller.mode == .drive && !inputAllowed) {
            SectionTitle("Permissions")
            access
          }
        }
        SectionTitle("Model")
        model
        SectionTitle("Options")
        options
      }.disabled(controller.active)
      LiveObjectiveControls(controller: controller).padding(.top, 20)
      VStack(alignment: .leading, spacing: 8) {
        Text("Live listens while it works. Pause between commands. Say “Please pause” to pause or “Stop listening” to end Live. You can also press Stop or switch to Dictation.")
        Text("Speech and common commands stay on this Mac. More complex requests use your selected planner. End the session to stop sharing.")
      }
      .font(.system(size: 12)).foregroundStyle(scheme.detail).lineSpacing(2)
      .fixedSize(horizontal: false, vertical: true).padding(.top, 20).padding(.horizontal, 4)
    }
    .onAppear { permissions(); controller.refreshReadiness() }
    .onReceive(controller.models.$isReady.dropFirst().filter { $0 }.receive(on: RunLoop.main)) { _ in
      controller.refreshReadiness()
    }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in permissions() }
  }

  private var state: some View {
    let live = scheme.theme.modeColor(live: true, dark: scheme.dark)
    return Group {
      if controller.sharing {
        StatusChip(text: "Sharing screen", symbol: "display", tint: live)
      } else if controller.listening {
        StatusChip(text: "Listening", symbol: "waveform", tint: live)
      } else if controller.demo {
        StatusChip(text: "Simulation", symbol: "play.rectangle", tint: scheme.detail)
      } else {
        StatusChip(text: "Not sharing", symbol: "eye.slash", tint: scheme.detail)
      }
    }
  }

  // MARK: Ask

  private var composer: some View {
    Panel {
      VStack(alignment: .leading, spacing: 12) {
        if controller.active && controller.usesAudio { SoundStatus(sound: controller.sound) }
        Text(controller.streamingAnswer ? controller.answer : controller.status)
          .font(.system(size: 14)).lineSpacing(2).textSelection(.enabled)
          .foregroundStyle(controller.streamingAnswer ? scheme.text : scheme.detail)
          .fixedSize(horizontal: false, vertical: true)
        HStack(alignment: .bottom, spacing: 8) {
          TextField("Ask Sidekick…", text: $controller.draft, axis: .vertical)
            .lineLimit(1...5).focused($asking)
            .onSubmit { controller.sendFromSettings(controller.draft) }
            .fieldChrome(focused: asking)
          Button { controller.sendFromSettings(controller.draft) } label: {
            Image(systemName: "arrow.up").font(.system(size: 14, weight: .bold))
              .foregroundStyle(scheme.onAccent).frame(width: 34, height: 34)
              .background(scheme.fill, in: Circle()).contentShape(Circle())
          }
          .buttonStyle(Pressable()).disabled(empty).accessibilityLabel("Send").help("Send")
        }
        HStack(spacing: 8) {
          if controller.active || controller.listening {
            Button { controller.stop() } label: { Label("End session", systemImage: "stop.fill") }
              .buttonStyle(QuietButton(critical: true))
          } else if !controller.demo && controller.consent {
            Button { controller.startVoiceFromSettings() } label: { Label("Start listening", systemImage: "mic.fill") }
              .buttonStyle(QuietButton())
              .help("Start Live by voice and return to your app. Your typed draft stays here.")
          }
          if controller.builtIn && controller.mode == .drive && !controller.usesAudio && !empty {
            Button { controller.sendFromSettings(controller.draft, localOnly: true) } label: {
              Label("Run locally", systemImage: "bolt.fill")
            }
            .buttonStyle(QuietButton())
            .disabled(controller.active || controller.listening || controller.draft.isEmpty)
            .help("Runs direct commands such as Open Safari, Open TextEdit, Focus empty editor or Type “hello”, with no microphone or model.")
          }
          Spacer(minLength: 0)
        }
        #if SIDEKICK_QA
        Text("Local QA build · Yappy open, Yappy insertion, Yappy try sample text, TextEdit check select all or scroll").font(.caption)
        #endif
        if empty && !controller.active && !controller.listening { suggestions }
      }
    }
  }

  private var suggestions: some View {
    VStack(alignment: .leading, spacing: 0) {
      ForEach(["What’s on my screen?", "Read the text", "Open Safari"], id: \.self) { line in
        RowDivider()
        Button { controller.draft = line; asking = true } label: {
          HStack {
            Text(line).font(.system(size: 13, weight: .medium))
            Spacer()
            Image(systemName: "arrow.up.left").font(.system(size: 11, weight: .semibold))
              .foregroundStyle(scheme.highlight).accessibilityHidden(true)
          }.frame(height: 34).contentShape(Rectangle())
        }.buttonStyle(Pressable()).accessibilityHint("Puts this in the request field")
      }
    }.padding(.bottom, -8)
  }

  private var consent: some View {
    Panel {
      Toggle(isOn: $controller.consent) {
        VStack(alignment: .leading, spacing: 4) {
          Text(controller.consent ? "Live is allowed" : "Allow Live").font(.system(size: 14, weight: .semibold))
          Text(controller.disclosure).font(.system(size: 13)).foregroundStyle(scheme.detail).lineSpacing(1)
        }
      }.toggleStyle(SwitchStyle(symbol: controller.consent ? "checkmark.shield.fill" : "shield"))
    }.disabled(controller.active)
  }

  // MARK: Setup

  private var actions: some View {
    Panel {
      VStack(alignment: .leading, spacing: 12) {
        Segments(options: [InputMode.dryRun, .background, .drive], selected: controller.mode,
                 choose: { controller.mode = $0 }) { mode in
          switch mode {
          case .dryRun: Label("Simulate", systemImage: "eye")
          case .background: Label("Background", systemImage: "square.on.square")
          default: Label("Drive", systemImage: "cursorarrow.motionlines")
          }
        }.accessibilityElement(children: .contain).accessibilityLabel("Actions")
        Group {
          switch controller.mode {
          case .dryRun:
            Text("Simulation only. Apps stay closed and clicks and keys are skipped. Choose Drive to control your Mac.")
          case .background:
            Text("Works in apps without taking over your pointer.")
          default:
            Text("Drive uses the real mouse and keyboard. Press Escape twice to stop.")
          }
        }.font(.system(size: 13)).foregroundStyle(scheme.detail).fixedSize(horizontal: false, vertical: true)
        VStack(alignment: .leading, spacing: 6) {
          Text("Limit to one app").font(.system(size: 13, weight: .semibold))
          TextField("App name (blank shares entire screen)", text: $controller.target).fieldChrome()
        }
      }
    }
  }

  private var access: some View {
    Panel(padding: 0) {
      VStack(spacing: 0) {
        if !screenAllowed {
          permission("Screen Recording", "display") {
            _ = CGRequestScreenCaptureAccess()
            permissions()
            if !screenAllowed { privacy("ScreenCapture") }
          }
        }
        if !accessAllowed {
          if !screenAllowed { RowDivider(inset: 32) }
          permission(ControlPermission.name(), "cursorarrow.click") { privacy("Accessibility") }
        }
        if controller.mode == .drive && !inputAllowed {
          if !screenAllowed || !accessAllowed { RowDivider(inset: 32) }
          permission("Input Monitoring", "escape") { privacy("ListenEvent") }
        }
      }.padding(.horizontal, 16).padding(.vertical, 4)
    }
  }

  private func permission(_ name: String, _ symbol: String, run: @escaping () -> Void) -> some View {
    HStack(spacing: 10) {
      Image(systemName: symbol).font(.system(size: 14, weight: .medium)).foregroundStyle(scheme.highlight)
        .frame(width: 22).accessibilityHidden(true)
      Text(name).font(.system(size: 14, weight: .medium))
      Spacer()
      Button("Allow…", action: run).buttonStyle(QuietButton()).accessibilityLabel("Allow \(name)")
    }.frame(minHeight: 46)
  }

  @ViewBuilder private var model: some View {
    if controller.demo {
      Panel {
        Text("Offline simulation with a blank screen. The demo follows a script and never controls your Mac.")
          .font(.system(size: 13)).foregroundStyle(scheme.detail).fixedSize(horizontal: false, vertical: true)
      }
    } else if controller.builtIn {
      LocalModelView(manager: controller.models)
    } else if controller.usesPlan {
      Panel {
        VStack(alignment: .leading, spacing: 10) {
          Text("Plans with your own ChatGPT plan through the Codex app you signed in with. No API key. Sidekick runs Codex and never reads its sign-in.")
            .font(.system(size: 13)).foregroundStyle(scheme.detail)
          HStack(spacing: 10) {
            Text(controller.planSignIn.summary).font(.system(size: 13, weight: .medium))
            Spacer(minLength: 0)
            Button("Check again") { controller.checkPlan() }.buttonStyle(QuietButton())
          }
        }.fixedSize(horizontal: false, vertical: true)
      }
    } else if controller.requiresKey {
      Panel {
        VStack(alignment: .leading, spacing: 10) {
          TextField(controller.service.defaultModel, text: $controller.model).fieldChrome()
            .accessibilityLabel("Model")
          SecureField("API key for this launch", text: $controller.apiKey).fieldChrome()
          Text(controller.service.keyHint).font(.system(size: 13)).foregroundStyle(scheme.detail)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
    }
  }

  private var options: some View {
    Panel(padding: 0) {
      VStack(alignment: .leading, spacing: 0) {
        HStack(spacing: 10) {
          Image(systemName: "cpu").font(.system(size: 14, weight: .medium)).foregroundStyle(scheme.highlight)
            .frame(width: 22).accessibilityHidden(true)
          Text("Provider").font(.system(size: 14, weight: .medium))
          Spacer()
          Picker("Provider", selection: $controller.provider) {
            Text("On this Mac").tag("On this Mac")
            ForEach(BrainLaunch.providers.filter {
              $0.scripted || (controller.cloudEnabled && ($0.keyAccount != nil || $0.name == ChatGPTPlan.providerName))
            }, id: \.name) { service in
              Text(service.name).tag(service.name)
            }
          }.labelsHidden().fixedSize()
        }.frame(minHeight: 44)
        RowDivider(inset: 32)
        option("Enable cloud providers for this launch", "cloud", $controller.cloudEnabled)
        if !controller.demo && controller.builtIn && controller.models.selection.files.hasAudio {
          RowDivider(inset: 32)
          option("Include recent app audio", "speaker.wave.2", $controller.includeAudio)
          Text("Live uses up to 10 seconds of sound per turn, starting when you send. Leave the app blank to include all other apps.")
            .font(.system(size: 13)).foregroundStyle(scheme.detail).fixedSize(horizontal: false, vertical: true)
            .padding(.leading, 32).padding(.bottom, 12)
        }
        RowDivider(inset: 32)
        option("Read replies aloud", "text.bubble", $controller.speak)
      }.padding(.horizontal, 16).padding(.vertical, 3)
    }
  }

  private func option(_ title: String, _ symbol: String, _ value: Binding<Bool>) -> some View {
    Toggle(isOn: value) { Text(title).font(.system(size: 14, weight: .medium)) }
      .toggleStyle(SwitchStyle(symbol: symbol)).frame(minHeight: 44)
  }
}

private struct SoundStatus: View {
  @ObservedObject var sound: LiveSound
  var body: some View { Label(sound.status, systemImage: "speaker.wave.2").font(.system(size: 13)) }
}
