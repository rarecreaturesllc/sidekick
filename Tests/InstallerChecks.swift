import Foundation

@main
struct InstallerChecks {
  static func main() throws {
    precondition(!Installer.runningPayload(0, expectedHash: String(repeating: "0", count: 40)))
    precondition(!Installer.runningPayload(getpid(), expectedHash: "broken"))
    precondition(!Installer.runningPayload(getpid(), expectedHash: String(repeating: "0", count: 40)))
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("Test 🔵 " + UUID().uuidString)
    defer { try? fm.removeItem(at: root) }
    try fm.createDirectory(at: root, withIntermediateDirectories: false)
    let original = Installer(expectedHash: CommandLine.arguments[2], archive: URL(fileURLWithPath: CommandLine.arguments[1]),
                              library: root.appendingPathComponent("Library"))
    let first = try original.install()
    let launcher = root.appendingPathComponent("Applications/Sidekick.app")
    let launcherReceipt = original.library.appendingPathComponent("Application Support/Sidekick/launcher.cdhash")
    let hash = try String(contentsOf: launcherReceipt, encoding: .utf8)
    precondition(hash.count == 40)
    precondition(fm.fileExists(atPath: launcher.appendingPathComponent("Contents/Helpers/Uninstall Sidekick.app/Contents/Info.plist").path))
    let prior = try first.resourceValues(forKeys: [.fileResourceIdentifierKey])
    let installer = Installer(expectedHash: CommandLine.arguments[4], archive: URL(fileURLWithPath: CommandLine.arguments[3]),
                              library: original.library)
    let saved = root.appendingPathComponent("Saved.app")
    try fm.moveItem(at: launcher, to: saved)
    try fm.createDirectory(at: launcher, withIntermediateDirectories: false)
    do { _ = try installer.install(); fatalError("Overwrote unrelated launcher") } catch is InstallError {}
    try fm.removeItem(at: launcher)
    try fm.createSymbolicLink(at: launcher, withDestinationURL: saved)
    do { _ = try installer.install(); fatalError("Followed launcher symlink") } catch is InstallError {}
    try fm.removeItem(at: launcher)
    try fm.moveItem(at: saved, to: launcher)
    let untouched = try first.resourceValues(forKeys: [.fileResourceIdentifierKey])
    precondition(prior.fileResourceIdentifier!.isEqual(untouched.fileResourceIdentifier))
    let app = try installer.install()
    let newHash = try String(contentsOf: launcherReceipt, encoding: .utf8)
    precondition(newHash.count == 40 && hash != newHash)
    precondition(app.path == root.path + "/Library/Input Methods/Sidekick.app")
    let before = try app.resourceValues(forKeys: [.fileResourceIdentifierKey])
    precondition(!prior.fileResourceIdentifier!.isEqual(before.fileResourceIdentifier))
    let again = try installer.install()
    let after = try again.resourceValues(forKeys: [.fileResourceIdentifierKey])
    precondition(before.fileResourceIdentifier!.isEqual(after.fileResourceIdentifier))
    let receipt = installer.library.appendingPathComponent("Application Support/Sidekick/installed.cdhash")
    let recorded = try String(contentsOf: receipt, encoding: .utf8)
    precondition(recorded == installer.expectedHash)
    let bad = Installer(expectedHash: String(repeating: "0", count: 40), archive: installer.archive,
                        library: installer.library)
    do { _ = try bad.install(); fatalError("Accepted wrong archive hash") } catch is InstallError {}
    let intact = try app.resourceValues(forKeys: [.fileResourceIdentifierKey])
    precondition(before.fileResourceIdentifier!.isEqual(intact.fileResourceIdentifier))
    try exerciseRemoval(home: root)
    try fm.createDirectory(at: app, withIntermediateDirectories: false)
    let marker = app.appendingPathComponent("keep")
    try Data().write(to: marker)
    do { _ = try installer.install(); fatalError("Replaced unrelated directory") } catch is InstallError {}
    precondition(fm.fileExists(atPath: marker.path))
    try fm.removeItem(at: app)
    try fm.createSymbolicLink(at: app, withDestinationURL: root)
    do { _ = try installer.install(); fatalError("Followed symlink") } catch is InstallError {}
    print("Installation, upgrade, reinstall, payload hash, unexpected directory and symlink checks passed")
  }
}
