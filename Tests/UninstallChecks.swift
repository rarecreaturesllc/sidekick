import Foundation

extension InstallerChecks {
  static func exerciseRemoval(home: URL) throws {
    let fm = FileManager.default
    let temp = home.appending(path: "Temp")
    let plan = UninstallPlan(home: home, temporary: temp)
    let trash = home.appending(path: "Fake Trash")
    try fm.createDirectory(at: trash, withIntermediateDirectories: false)
    func create(_ url: URL) throws {
      try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try Data("fixture".utf8).write(to: url)
    }
    let keep = [
      plan.library.appending(path: "Application Support/FluidAudio/model"),
      plan.library.appending(path: "Application Support/yap/transcripts.json"),
      plan.support.appending(path: "unrelated.txt"), plan.support.appending(path: "Models/other/keep"),
      plan.support.appending(path: "mcp.json"),
      temp.appending(path: "sidekick-user.toml"), temp.appending(path: "SidekickAudio-private/context.wav")
    ]
    let remove = [
      plan.support.appending(path: "transcripts.json"),
      plan.support.appending(path: "Models/Parakeet/speech"),
      plan.support.appending(path: "Models/mlx-community/gemma-4-26b-a4b-it-4bit/.partial/weight"),
      plan.support.appending(path: "Planner/local"),
      plan.support.appending(path: "Live/Plans/plan.json"),
      plan.support.appending(path: "Diagnostics/report.json"),
      plan.library.appending(path: "Preferences/\(UninstallPlan.inputID).plist"),
      plan.library.appending(path: "Logs/Sidekick/planner.log"),
      plan.library.appending(path: "Caches/\(UninstallPlan.inputID)/data"),
      temp.appending(path: "SidekickAudio-\(UUID())/context.wav"),
      temp.appending(path: "sidekick-\(UUID()).toml"),
      temp.appending(path: "Sidekick-Test-\(UUID()).aiff")
    ]
    try (keep + remove).forEach(create)
    let link = plan.library.appending(path: "HTTPStorages")
    try fm.createSymbolicLink(at: link, withDestinationURL: home)
    func refuse() throws {
      do {
        try plan.remove(move: { _ in fatalError("Unverified removal") }, reset: { _ in fatalError() })
        fatalError("Refused removal should fail")
      } catch is UninstallPlan.Problem {}
    }
    try refuse()
    try fm.removeItem(at: link)
    let receipt = plan.support.appending(path: "installed.cdhash")
    let valid = try Data(contentsOf: receipt)
    try Data(String(repeating: "a", count: 40).utf8).write(to: receipt)
    try refuse()
    try valid.write(to: receipt)
    var resets = [String]()
    try plan.remove(move: { item in
      precondition(item.path.hasPrefix(home.path + "/"))
      try fm.moveItem(at: item, to: trash.appending(path: UUID().uuidString))
    }, reset: { resets.append($0) })
    precondition(resets == plan.domains)
    for url in keep { precondition(fm.fileExists(atPath: url.path), "Removed \(url.path)") }
    for url in remove + [plan.launcher, plan.app, receipt, plan.support.appending(path: "launcher.cdhash")] {
      precondition(!fm.fileExists(atPath: url.path), "Left \(url.path)")
    }
    print("Uninstall passed in a temporary home, including receipts, symlinks, model files and unrelated data")
  }
}
