import AppKit

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let plan = UninstallPlan.current

@MainActor func inform(_ title: String, _ message: String) {
  let alert = NSAlert()
  alert.messageText = title
  alert.informativeText = message
  app.activate(ignoringOtherApps: true)
  alert.runModal()
}

@MainActor func requestConfirmation() async throws {
  try await Task.detached { try plan.verify() }.value
  if NSRunningApplication.runningApplications(withBundleIdentifier: UninstallPlan.inputID)
    .contains(where: { $0.bundleURL?.standardizedFileURL.path == plan.app.standardizedFileURL.path }) {
    DistributedNotificationCenter.default().postNotificationName(
      UninstallPlan.request, object: nil, userInfo: nil, deliverImmediately: true)
  } else {
    let configuration = NSWorkspace.OpenConfiguration()
    configuration.arguments = ["--show-uninstall"]
    _ = try await NSWorkspace.shared.openApplication(at: plan.app, configuration: configuration)
  }
}

// Only a confirmed request from the running, installed app can enter removal.
// Launching this bundle from Finder or an app manager only opens the prompt.
@MainActor func finishRemoval() async throws {
  guard let parent = NSRunningApplication(processIdentifier: getppid()),
        parent.bundleIdentifier == UninstallPlan.inputID,
        parent.bundleURL?.standardizedFileURL.path == plan.app.standardizedFileURL.path,
        Bundle.main.bundleURL.standardizedFileURL.path == plan.helper.standardizedFileURL.path
  else { throw UninstallPlan.Problem("Open Settings in Sidekick to uninstall.") }
  FileHandle.standardOutput.write(Data([1]))
  guard try FileHandle.standardInput.read(upToCount: 1) == Data([1]) else { return }
  for _ in 0..<150 where !parent.isTerminated { try await Task.sleep(for: .milliseconds(100)) }
  guard parent.isTerminated,
        NSRunningApplication.runningApplications(withBundleIdentifier: UninstallPlan.inputID).isEmpty
  else { throw UninstallPlan.Problem("Sidekick is still running. Quit other copies and try again.") }
  try await Task.detached {
    try plan.remove(move: { url in
      try FileManager.default.trashItem(at: url, resultingItemURL: nil)
    }, reset: { id in
      UserDefaults.standard.removePersistentDomain(forName: id)
      _ = CFPreferencesAppSynchronize(id as CFString)
    })
  }.value
  inform("Sidekick was removed", "Empty the Trash when you’re ready to free the space. macOS manages privacy permissions separately.")
}

Task { @MainActor in
  do {
    if CommandLine.arguments.contains("--finish-removal") { try await finishRemoval() }
    else { try await requestConfirmation() }
  } catch {
    inform("Couldn’t complete the uninstall", error.localizedDescription)
  }
  app.terminate(nil)
}
app.run()
