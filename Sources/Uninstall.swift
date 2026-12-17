import AppKit
import FreefallClient

extension App {
  private var canRemove: Bool {
    !session.busy && session.phase != .retry && !live.active && !live.models.busy && !voice.checking
  }

  @objc func uninstallRequested(_ notification: Notification) {
    confirmUninstall()
  }

  func confirmUninstall() {
    guard !uninstalling, NSApp.modalWindow == nil else { return }
    let plan = UninstallPlan.current
    guard Bundle.main.bundleURL.standardizedFileURL.path == plan.app.standardizedFileURL.path else {
      uninstallError("Open the installed copy of Sidekick to uninstall it.")
      return
    }
    guard canRemove else {
      uninstallError("Finish your session and pause any downloads before uninstalling.")
      return
    }
    uninstalling = true
    let alert = NSAlert()
    alert.messageText = "Uninstall Sidekick?"
    alert.informativeText = """
    Sidekick will quit, turn off its input source and login item, and move both app components, transcripts, downloaded models, logs and caches to the Trash. Your Sidekick settings will be reset.

    Shared speech models and Apple speech assets will stay on this Mac.
    """
    alert.addButton(withTitle: "Cancel")
    alert.addButton(withTitle: "Uninstall Sidekick").hasDestructiveAction = true
    NSApp.activate(ignoringOtherApps: true)
    guard alert.runModal() == .alertSecondButtonReturn, !InjectedInput.shared.posting,
          !InjectedInput.isOurs(NSApp.currentEvent?.cgEvent) else { uninstalling = false; return }
    Task {
      defer { uninstalling = false }
      do {
        try await Task.detached {
          try plan.verify()
          _ = try plan.files()
        }.value
        guard canRemove else { throw UninstallPlan.Problem("Finish your current session and try again.") }
        try launchRemoval(plan)
      } catch { uninstallError(error.localizedDescription) }
    }
  }

  private func launchRemoval(_ plan: UninstallPlan) throws {
    let child = Process(), input = Pipe(), ready = Pipe()
    child.executableURL = plan.helper.appending(path: "Contents/MacOS/Uninstall")
    child.arguments = ["--finish-removal"]
    child.standardInput = input
    child.standardOutput = ready
    let writer = input.fileHandleForWriting
    defer { try? writer.close() }
    guard fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else { throw CocoaError(.fileWriteUnknown) }
    try child.run()
    let reader = ready.fileHandleForReading
    var fd = pollfd(fd: reader.fileDescriptor, events: Int16(POLLIN), revents: 0)
    guard poll(&fd, 1, 5000) > 0, try reader.read(upToCount: 1) == Data([1]) else {
      throw UninstallPlan.Problem("The uninstaller couldn’t start. Please try again.")
    }
    stopActivity()
    try UninstallRegistration.prepare()
    try writer.write(contentsOf: Data([1]))
    NSApp.terminate(nil)
  }

  private func uninstallError(_ message: String) {
    let alert = NSAlert()
    alert.messageText = "Can’t uninstall Sidekick yet"
    alert.informativeText = message
    NSApp.activate(ignoringOtherApps: true)
    alert.runModal()
  }
}
