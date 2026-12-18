import Foundation
import Security

struct InstallError: LocalizedError {
  let message: String
  var errorDescription: String? { message }
  init(_ message: String) { self.message = message }
}

struct Installer {
  static let identifier = "com.rarecreaturesllc.inputmethod.sidekick"
  let expectedHash: String
  let archive: URL
  let library: URL

  // Launch Services can return an older process that macOS relaunched while
  // the archive was unpacking. Check the running code, not just the file that
  // replaced it at the same path.
  static func runningPayload(_ pid: pid_t, expectedHash: String) -> Bool {
    guard pid > 0, expectedHash.count == 40, expectedHash.allSatisfy(\.isHexDigit) else { return false }
    let attributes = [kSecGuestAttributePid as String: NSNumber(value: pid)] as CFDictionary
    let text = "identifier \"\(identifier)\" and cdhash H\"\(expectedHash)\""
    var guest: SecCode?
    var requirement: SecRequirement?
    guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &guest) == errSecSuccess, let guest,
      SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess, let requirement
    else { return false }
    return SecCodeCheckValidity(guest, [], requirement) == errSecSuccess
  }

  private func run(_ path: String, _ arguments: [String]) throws {
    let tool = Process()
    tool.executableURL = URL(fileURLWithPath: path)
    tool.arguments = arguments
    try tool.run()
    tool.waitUntilExit()
    guard tool.terminationStatus == 0 else {
      throw InstallError("Couldn’t verify or unpack Sidekick. Check your free space or download a fresh copy.")
    }
  }

  // An ad-hoc signature has no stable team identity. Pin the new payload
  // separately from approved older versions, even for matching bundle IDs.
  private func verify(_ app: URL, hash: String, id: String = Self.identifier) throws {
    guard hash.count == 40, hash.allSatisfy({ $0.isHexDigit }),
      try app.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false
    else { throw InstallError("Invalid Sidekick payload.") }
    let requirement = "identifier \"\(id)\" and cdhash H\"\(hash)\""
    try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", "-R=" + requirement, app.path])
  }

  private func exists(_ url: URL, type: mode_t) throws -> Bool {
    var info = stat()
    if lstat(url.path, &info) == 0 {
      guard info.st_mode & S_IFMT == type else {
        throw InstallError("Unexpected file or link at \(url.path). Nothing was replaced.")
      }
      return true
    }
    guard errno == ENOENT else { throw InstallError("Unable to inspect \(url.path).") }
    return false
  }

  private func launcherHash(_ url: URL) throws -> String {
    var code: SecStaticCode?
    var info: CFDictionary?
    guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
      SecCodeCopySigningInformation(code, [], &info) == errSecSuccess,
      let hash = (info as? [String: Any])?[kSecCodeInfoUnique as String] as? Data
    else { throw InstallError("Missing Sidekick launcher signature.") }
    return hash.map { String(format: "%02x", $0) }.joined()
  }

  func install(progress: (String) -> Void = { _ in }) throws -> URL {
    let fm = FileManager.default
    let folder = library.appendingPathComponent("Input Methods", isDirectory: true)
    let target = folder.appendingPathComponent("Sidekick.app", isDirectory: true)
    let support = library.appendingPathComponent("Application Support/Sidekick", isDirectory: true)
    let receipt = support.appendingPathComponent("installed.cdhash")
    let applications = library.deletingLastPathComponent().appendingPathComponent("Applications")
    let launcher = applications.appendingPathComponent("Sidekick.app")
    let launcherReceipt = support.appendingPathComponent("launcher.cdhash")
    for dir in [library, folder, support.deletingLastPathComponent(), support, applications] {
      if try !exists(dir, type: S_IFDIR) {
        try fm.createDirectory(at: dir, withIntermediateDirectories: false)
      }
    }
    let stage = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask,
                           appropriateFor: folder, create: true)
    defer { try? fm.removeItem(at: stage) }
    progress("Unpacking Sidekick…")
    try run("/usr/bin/ditto", ["-xk", archive.path, stage.path])
    let source = stage.appendingPathComponent("Sidekick.app")
    progress("Verifying your copy…")
    try verify(source, hash: expectedHash)
    let launcherSource = stage.appendingPathComponent("Launcher.app")
    try fm.copyItem(at: source.appendingPathComponent("Contents/Helpers/Sidekick Launcher.app"), to: launcherSource)
    let launchHash = try launcherHash(launcherSource)
    let launcherID = "com.rarecreaturesllc.sidekick"
    try verify(launcherSource, hash: launchHash, id: launcherID)

    // Preflight both locations before changing either. Swap updates on the
    // destination volume and retain the old versions until both receipts land.
    let parts = [
      (source, target, receipt, expectedHash, Self.identifier),
      (launcherSource, launcher, launcherReceipt, launchHash, launcherID)
    ]
    var changes: [(URL, URL, Bool)] = []
    var prior: [(URL, Data?)] = []
    for (new, dest, record, hash, id) in parts {
      let old = try exists(record, type: S_IFREG) ? Data(contentsOf: record) : nil
      prior.append((record, old))
      let replacing = try exists(dest, type: S_IFDIR)
      if replacing {
        if (try? verify(dest, hash: hash, id: id)) != nil { continue }
        var approved = id == Self.identifier ? ["0102141eab3aaba15491cc7601521fe771c51b8b"] : []
        if let old, let value = String(data: old, encoding: .utf8) { approved.append(value) }
        guard approved.contains(where: { (try? verify(dest, hash: $0, id: id)) != nil }) else {
          throw InstallError("A copy at \(dest.path) couldn’t be verified. It was left untouched.")
        }
      }
      changes.append((new, dest, replacing))
    }
    progress("Installing Sidekick…")
    var completed = 0
    do {
      for (new, dest, replacing) in changes {
        guard renamex_np(new.path, dest.path, UInt32(replacing ? RENAME_SWAP : RENAME_EXCL)) == 0 else {
          throw InstallError("Unable to install Sidekick. Close Sidekick and try again.")
        }
        completed += 1
      }
      for (_, _, record, hash, _) in parts {
        try hash.write(to: record, atomically: true, encoding: .utf8)
      }
    } catch {
      for (new, dest, replacing) in changes.prefix(completed).reversed() {
        _ = renamex_np(dest.path, new.path, UInt32(replacing ? RENAME_SWAP : RENAME_EXCL))
      }
      for (record, old) in prior {
        if let old { try? old.write(to: record, options: .atomic) }
        else { try? fm.removeItem(at: record) }
      }
      throw error
    }
    return target
  }
}
