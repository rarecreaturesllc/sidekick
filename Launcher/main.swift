import AppKit

// Keep the IMK server in the system's input-method location. A real, small
// application in the user's Applications folder is visible to app catalogs.
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let target = URL.libraryDirectory.appending(path: "Input Methods/Sidekick.app")
Task { @MainActor in
  do {
    guard try target.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false,
          Bundle(url: target)?.bundleIdentifier == "com.rarecreaturesllc.inputmethod.sidekick"
    else { throw CocoaError(.fileNoSuchFile) }
    _ = try await NSWorkspace.shared.openApplication(at: target, configuration: .init())
  } catch {
    let alert = NSAlert()
    alert.messageText = "Sidekick couldn’t open"
    alert.informativeText = "Run Install Sidekick again to repair the app."
    app.activate(ignoringOtherApps: true)
    alert.runModal()
  }
  app.terminate(nil)
}
app.run()
