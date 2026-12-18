import AppKit
import SwiftUI

private let ocean = Color(red: 0.12, green: 0.31, blue: 0.88)
private let ink = Color(red: 0.06, green: 0.11, blue: 0.27)

struct Sky: View {
  var body: some View {
    ZStack {
      LinearGradient(colors: [Color(red: 0.91, green: 0.95, blue: 1), .white],
                     startPoint: .top, endPoint: .bottom)
      RadialGradient(colors: [.cyan.opacity(0.22), .clear], center: .leading,
                     startRadius: 0, endRadius: 300)
      RadialGradient(colors: [.purple.opacity(0.16), .clear], center: .trailing,
                     startRadius: 0, endRadius: 300)
      HStack(spacing: 0) {
        waveform
        Spacer(minLength: 120)
        waveform.scaleEffect(x: -1)
      }
    }
  }

  var waveform: some View {
    HStack(spacing: 6) {
      ForEach(0..<19, id: \.self) { i in
        let x = Double(i)
        Capsule().fill(ocean.opacity(0.12 + x / 140))
          .frame(width: 4, height: 5 + abs(sin(x * 0.43)) * (54 + 39 * cos(x * 0.8)))
      }
    }
  }
}

struct DiskBackground: View {
  var body: some View {
    ZStack {
      Sky()
      VStack(spacing: 9) {
        Text("Sidekick").font(.system(size: 39, weight: .bold, design: .rounded))
        Text("Dictate text or work together on screen.").font(.system(size: 17))
        Spacer()
        Label("Double-click the icon to begin", systemImage: "cursorarrow.click.2")
          .font(.system(size: 15, weight: .medium))
          .padding(.vertical, 12).padding(.horizontal, 21)
          .background(.white.opacity(0.75), in: Capsule())
          .overlay(Capsule().stroke(ocean.opacity(0.14)))
      }.padding(.vertical, 38)
    }.foregroundStyle(ink).frame(width: 600, height: 420)
  }
}

@MainActor
final class Setup: ObservableObject {
  @Published var phase: String?
  @Published var problem: String?
  var installed: URL?
  weak var window: NSWindow?

  var running: [NSRunningApplication] {
    NSRunningApplication.runningApplications(withBundleIdentifier: Installer.identifier)
  }

  func begin(canQuit: Bool) async {
    guard phase == nil else { return }
    problem = nil
    phase = "Getting ready…"
    window?.standardWindowButton(.closeButton)?.isEnabled = false
    defer {
      window?.standardWindowButton(.closeButton)?.isEnabled = true
      phase = nil
    }
    do {
      guard let hash = Bundle.main.object(forInfoDictionaryKey: "SidekickPayloadHash") as? String,
            let archive = Bundle.main.url(forResource: "Sidekick", withExtension: "zip") else {
        throw InstallError("This installer is incomplete. Download a fresh copy of Sidekick.")
      }
      if installed == nil || canQuit {
        if !running.isEmpty {
          guard canQuit else { throw InstallError("Sidekick is open. Finish your current session before installing.") }
          phase = "Waiting for Sidekick to close…"
          for app in running { app.terminate() }
          for _ in 0..<60 where !running.isEmpty { try await Task.sleep(for: .milliseconds(150)) }
          guard running.isEmpty else { throw InstallError("Finish your current session and quit Sidekick to continue.") }
        }
      }
      if installed == nil {
        let installer = Installer(expectedHash: hash, archive: archive, library: FileManager.default
          .urls(for: .libraryDirectory, in: .userDomainMask)[0])
        installed = try await Task.detached {
          try installer.install { message in
            DispatchQueue.main.async { self.phase = message }
          }
        }.value
      }
      phase = "Opening Sidekick…"
      if let installed {
        // An app opened midway through the swap may now have unsaved work.
        // Only the explicitly labeled retry can request that it quit.
        let opened = try await NSWorkspace.shared.openApplication(at: installed, configuration: .init())
        let pid = opened.processIdentifier
        let verified = await Task.detached {
          Installer.runningPayload(pid, expectedHash: hash)
        }.value
        guard verified, !opened.isTerminated, opened.bundleIdentifier == Installer.identifier,
              opened.bundleURL?.resolvingSymlinksInPath().path == installed.resolvingSymlinksInPath().path else {
          throw InstallError("The update is installed. Finish any active session, then reopen Sidekick to verify the running version.")
        }
      }
      NSApp.terminate(nil)
    } catch {
      problem = error.localizedDescription
    }
  }
}

struct SetupView: View {
  @ObservedObject var setup: Setup
  var body: some View {
    VStack(spacing: 0) {
      ZStack {
        Sky()
          .mask(LinearGradient(stops: [.init(color: .black, location: 0.74), .init(color: .clear, location: 1)],
                               startPoint: .top, endPoint: .bottom))
        Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 128, height: 128)
          .shadow(color: ocean.opacity(0.2), radius: 13, y: 10)
      }.frame(height: 182).clipped()
      Text(setup.installed == nil ? "Welcome to Sidekick" : "Sidekick is installed")
        .font(.system(size: 29, weight: .bold, design: .rounded)).padding(.top, 12)
      Text(setup.problem ?? "Choose Live with a model for your Mac, or set up Dictation only. We’ll guide you through the rest.")
        .font(.system(size: 15)).foregroundStyle(setup.problem == nil ? ink.opacity(0.76) : Color.red)
        .multilineTextAlignment(.center).lineSpacing(3).frame(width: 380, height: 78)
      if let phase = setup.phase {
        HStack { ProgressView().controlSize(.small); Text(phase) }.frame(height: 46)
      } else {
        let canQuit = !setup.running.isEmpty
        Button {
          Task { await setup.begin(canQuit: canQuit) }
        } label: {
          Text(setup.installed != nil ? (canQuit ? "Quit and reopen Sidekick" : "Open Sidekick") :
            (canQuit ? "Quit Sidekick and install" : (setup.problem == nil ? "Install Sidekick" : "Try again")))
            .font(.system(size: 16, weight: .semibold)).foregroundStyle(.white)
            .frame(width: 284, height: 46).background(ocean, in: Capsule())
        }.buttonStyle(.plain).keyboardShortcut(.defaultAction)
      }
      Text("For your account only  ·  No sign-in required")
        .font(.system(size: 12)).foregroundStyle(ink.opacity(0.66)).padding(.top, 19)
      Spacer()
    }.frame(width: 500, height: 430).background(.white).foregroundStyle(ink).environment(\.colorScheme, .light)
  }
}

if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--background" {
  let renderer = ImageRenderer(content: DiskBackground())
  renderer.scale = 2
  let rep = NSBitmapImageRep(cgImage: renderer.cgImage!)
  rep.size = NSSize(width: 600, height: 420)
  try rep.tiffRepresentation!.write(to: URL(fileURLWithPath: CommandLine.arguments[2]))
  exit(0)
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let setup = Setup()
let window = NSWindow(contentViewController: NSHostingController(rootView: SetupView(setup: setup)))
setup.window = window
window.title = "Install Sidekick"
window.titleVisibility = .hidden
window.titlebarAppearsTransparent = true
window.styleMask = [.titled, .closable, .fullSizeContentView]
window.isMovableByWindowBackground = true
window.isReleasedWhenClosed = false
window.center()
let observer = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification,
                                                      object: window, queue: .main) { _ in MainActor.assumeIsolated { NSApp.terminate(nil) } }
window.makeKeyAndOrderFront(nil)
app.activate(ignoringOtherApps: true)
app.run()
