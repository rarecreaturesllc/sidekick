import AppKit
@preconcurrency import FreefallClient
import FreefallCore
import SwiftUI

struct LiveSettings: View {
  @ObservedObject var controller: LiveController
  @State private var screenAllowed = false
  @State private var accessAllowed = false
  @State private var inputAllowed = false


  private func permissions() {
    screenAllowed = CGPreflightScreenCaptureAccess()
    accessAllowed = AXIsProcessTrusted()
    inputAllowed = CGPreflightListenEventAccess()
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      HStack {
        Label(controller.sharing ? "Sharing screen" : controller.listening ? "Listening" : controller.demo ? "Simulation" : "Session",
              systemImage: controller.sharing ? "rectangle.inset.filled.and.person.filled" : controller.listening ? "waveform" : "display")
          .font(.title2.bold())
        Spacer()
        if controller.active || controller.listening {
          Button("End session", role: .destructive) { controller.stop() }
        } else if !controller.demo && controller.consent {
          Button("Start listening") { controller.startVoiceFromSettings() }
            .help("Start Live by voice and return to your app. Your typed draft stays here.")
        }
      }
      if controller.active && controller.usesAudio { SoundStatus(sound: controller.sound) }
      Text(controller.streamingAnswer ? controller.answer : controller.status).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
      HStack {
        TextField("Ask Sidekick…", text: $controller.draft, axis: .vertical)
          .lineLimit(1...5)
          .onSubmit { controller.sendFromSettings(controller.draft) }
        Button("Send") { controller.sendFromSettings(controller.draft) }
          .disabled(controller.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
      }
      if controller.builtIn && controller.mode == .drive && !controller.usesAudio {
        HStack {
          Button("Run locally") { controller.sendFromSettings(controller.draft, localOnly: true) }
            .disabled(controller.active || controller.listening || controller.draft.isEmpty)
          Text("Open Safari, Open TextEdit, Focus empty editor or Type “hello”. Run locally uses no microphone or model. Send starts Live.")
            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
      }
      #if SIDEKICK_QA
      Text("Local QA build · Yappy open, Yappy insertion, Yappy try sample text, TextEdit check select all or scroll").font(.caption)
      #endif
      LiveObjectiveControls(controller: controller)
      Divider()
      Group {
        Toggle("Enable cloud providers for this launch", isOn: $controller.cloudEnabled)
        Picker("Provider", selection: $controller.provider) {
          Text("On this Mac").tag("On this Mac")
          ForEach(BrainLaunch.providers.filter {
            $0.scripted || (controller.cloudEnabled && $0.keyAccount != nil)
          }, id: \.name) { service in
            Text(service.name).tag(service.name)
          }
        }
        if controller.demo {
          Text("Offline simulation with a blank screen. The demo follows a script and never controls your Mac.")
        } else {
          if controller.builtIn {
            LocalModelView(manager: controller.models)
            if controller.models.selection.files.hasAudio {
              Toggle("Include recent app audio", isOn: $controller.includeAudio)
              Text("Live uses up to 10 seconds of sound per turn, starting when you send. Leave the app blank to include all other apps.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
          } else if controller.requiresKey {
            TextField(controller.service.defaultModel, text: $controller.model)
            Text(controller.service.keyHint).font(.callout).foregroundStyle(.secondary)
            SecureField("API key for this launch", text: $controller.apiKey)
          }
          Picker("Actions", selection: $controller.mode) {
            Text("Simulate").tag(InputMode.dryRun)
            Text("Background").tag(InputMode.background)
            Text("Drive").tag(InputMode.drive)
          }.pickerStyle(.segmented)
          if controller.mode == .dryRun {
            Text("Simulation only. Apps stay closed and clicks and keys are skipped. Choose Drive to control your Mac.")
              .font(.callout.bold()).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
          }
          TextField("App name (blank shares entire screen)", text: $controller.target)
          if !screenAllowed {
            Button("Allow Screen Recording…") {
              _ = CGRequestScreenCaptureAccess()
              permissions()
              if !screenAllowed {
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
              }
            }
          }
          if !accessAllowed {
            Button("Allow \(ControlPermission.name())…") {
              NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
            }
          }
          if controller.mode == .drive {
            Text("Drive uses the real mouse and keyboard. Press Escape twice to stop.")
            if !inputAllowed {
              Button("Open Input Monitoring…") {
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent")!)
              }
            }
          }
          Toggle(isOn: $controller.consent) {
            Text(controller.disclosure).fixedSize(horizontal: false, vertical: true)
          }
        }
        Text("Live listens while it works. Pause between commands. Say “Please pause” to pause or “Stop listening” to end Live. You can also press Stop or switch to Dictation.")
          .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        Toggle("Read replies aloud", isOn: $controller.speak)
      }.disabled(controller.active)
      Text("Speech and common commands stay on this Mac. More complex requests use your selected planner. End the session to stop sharing.")
        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
    .padding(.vertical, 8)
    .onAppear { permissions(); controller.refreshReadiness() }
    .onReceive(controller.models.$isReady.dropFirst().filter { $0 }.receive(on: RunLoop.main)) { _ in
      controller.refreshReadiness()
    }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in permissions() }
  }
}

private struct SoundStatus: View {
  @ObservedObject var sound: LiveSound
  var body: some View { Label(sound.status, systemImage: "speaker.wave.2") }
}
