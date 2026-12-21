import Foundation

/// Fixed per-user locations only. No paths from an IPC message, manifest or preferences.
struct UninstallPlan: Sendable {
  static let inputID = "com.rarecreaturesllc.inputmethod.sidekick"
  static let launcherID = "com.rarecreaturesllc.sidekick"
  static let request = Notification.Name("com.rarecreaturesllc.sidekick.showUninstallConfirmation")
  static let current = Self(home: FileManager.default.homeDirectoryForCurrentUser,
                            temporary: FileManager.default.temporaryDirectory)
  let home: URL
  let temporary: URL
  var library: URL { home.appending(path: "Library") }
  var app: URL { library.appending(path: "Input Methods/Sidekick.app") }
  var launcher: URL { home.appending(path: "Applications/Sidekick.app") }
  var helper: URL { app.appending(path: "Contents/Helpers/Uninstall Sidekick.app") }
  var support: URL { library.appending(path: "Application Support/Sidekick") }
  var domains: [String] {
    [Self.inputID, Self.launcherID, Self.launcherID + ".installer", Self.launcherID + ".uninstaller"]
  }
  struct Problem: LocalizedError {
    let errorDescription: String?
    init(_ text: String) { errorDescription = text }
  }

  // Check every component below the account root, including broken links.
  func exists(_ url: URL) throws -> Bool {
    let parts = url.pathComponents
    guard parts.starts(with: home.pathComponents), parts.count > home.pathComponents.count else {
      throw Problem("Unexpected installation location.")
    }
    var cursor = home
    for part in parts.dropFirst(home.pathComponents.count) {
      guard part != "..", part != "." else { throw Problem("Unexpected path.") }
      cursor = cursor.appending(path: part)
      var info = stat()
      if lstat(cursor.path, &info) != 0 {
        if errno == ENOENT { return false }
        throw Problem("Can’t inspect \(cursor.path).")
      }
      guard info.st_mode & S_IFMT != S_IFLNK else {
        throw Problem("Sidekick left a symbolic link untouched at \(cursor.path).")
      }
    }
    return true
  }

  func verify() throws {
    for (target, identifier, file) in [
      (app, Self.inputID, "installed.cdhash"), (launcher, Self.launcherID, "launcher.cdhash")
    ] {
      if try !exists(target) {
        if target == launcher { continue }
        throw Problem("The installed copy of Sidekick could not be found.")
      }
      let receipt = support.appending(path: file)
      guard try exists(receipt), let data = try? Data(contentsOf: receipt),
            data.count == 40, let hash = String(data: data, encoding: .ascii),
            hash.allSatisfy({ $0.isHexDigit }) else {
        throw Problem("The installation receipt is missing or invalid. Reinstall Sidekick and try again.")
      }
      let process = Process()
      process.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
      process.arguments = ["--verify", "--deep", "--strict",
                           "-R=identifier \"\(identifier)\" and cdhash H\"\(hash)\"", target.path]
      try process.run()
      process.waitUntilExit()
      guard process.terminationStatus == 0 else {
        throw Problem("Couldn’t verify \(target.path). Sidekick won’t remove an unrecognized app.")
      }
    }
  }

  func files() throws -> [URL] {
    var urls = ["transcripts.json", "Diagnostics", "Models/Parakeet", "Planner", "Live",
                "Models/mlx-community/gemma-4-26b-a4b-it-4bit",
                "Models/mlx-community/gemma-4-e4b-it-4bit",
                "Models/mlx-community/gemma-4-e2b-it-4bit"].map { support.appending(path: $0) }
    urls.append(library.appending(path: "Logs/Sidekick/planner.log"))
    for id in domains {
      urls += ["Preferences/\(id).plist", "Caches/\(id)", "HTTPStorages/\(id)",
               "HTTPStorages/\(id).binarycookies", "WebKit/\(id)", "Cookies/\(id).binarycookies",
               "Saved Application State/\(id).savedState", "Application Scripts/\(id)"].map {
        library.appending(path: $0)
      }
    }
    return try urls.filter { try exists($0) }
  }

  func temporaryFiles() throws -> [URL] {
    let fm = FileManager.default
    var paths = [URL]()
    let names = try fm.contentsOfDirectory(atPath: temporary.path)
    for name in names {
      for (prefix, suffix) in [("SidekickAudio-", ""), ("Sidekick-Test-", ".aiff"), ("sidekick-", ".toml")]
      where name.hasPrefix(prefix) && name.hasSuffix(suffix) {
        let id = String(name.dropFirst(prefix.count).dropLast(suffix.count))
        guard UUID(uuidString: id)?.uuidString == id else { continue }
        let url = temporary.appending(path: name)
        let metadata = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey])
        guard metadata.isSymbolicLink == false else { continue }
        if suffix.isEmpty {
          guard metadata.isDirectory == true, try fm.contentsOfDirectory(atPath: url.path).allSatisfy({
            $0 == "context.wav"
          }) else { continue }
        } else if metadata.isRegularFile != true { continue }
        paths.append(url)
      }
    }
    return paths
  }

  // Only prune empty parent folders. Other apps can also use the name Sidekick.
  func remove(move: (URL) throws -> Void, reset: (String) -> Void) throws {
    try verify()
    let data = try files()
    let temporaryData = try temporaryFiles()
    let receipts = try ["installed.cdhash", "launcher.cdhash"].map { support.appending(path: $0) }
      .filter { try exists($0) }
    for url in data + temporaryData { try move(url) }
    for domain in domains { reset(domain) }
    if try exists(launcher) { try move(launcher) }
    try move(app)
    for receipt in receipts { try move(receipt) }
    for directory in [support.appending(path: "Models/mlx-community"), support.appending(path: "Models"),
                      support, library.appending(path: "Logs/Sidekick")] {
      if try exists(directory) { _ = rmdir(directory.path) }
    }
  }
}
