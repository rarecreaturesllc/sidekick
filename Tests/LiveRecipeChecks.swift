import Darwin
import Foundation

/// No arguments, real package URLs, model loads or network dependencies.
/// Run with scripts/test-live-recipe.sh for a temporary app-data root.
@main struct LiveRecipeChecks {
  static func require(_ accepted: Bool, _ message: String) throws {
    if !accepted { throw LiveFailure(message) }
  }
  static func main() async {
    do { try await check() }
    catch { print("FAILED", error); exit(1) }
  }
  static func check() async throws {
    let fm = FileManager.default
    let root = Bundle.main.resourceURL!.resolvingSymlinksInPath()
    try require(LiveFiles.root.path == root.appending(path: "fixture-logs").path, "Missing isolated log root.")
    let package = root.appending(path: "Fixture ; build")
    let manifest = package.appending(path: "Package.swift")
    let backup = root.appending(path: "Backup")
    let alias = root.appending(path: "Alias")
    let source = package.appending(path: "Sources/Fixture")
    let tests = package.appending(path: "Tests/FixtureTests")
    let modeFile = package.appending(path: "mode")
    let processFile = package.appending(path: "test.pids")
    try fm.createDirectory(at: source, withIntermediateDirectories: true)
    try fm.createDirectory(at: tests, withIntermediateDirectories: true)
    let definition = """
      // swift-tools-version: 5.9
      import PackageDescription
      let package = Package(name: "Fixture", targets: [.target(name: "Fixture"),
        .testTarget(name: "FixtureTests", dependencies: ["Fixture"])])
      """
    try Data(definition.utf8).write(to: manifest)
    try Data("public let constant = 4".utf8).write(to: source.appending(path: "Tiny.swift"))
    let code = """
      import XCTest
      import Fixture
      final class FixtureTests: XCTestCase {
        func testConstant() throws {
          let mode = try String(contentsOfFile: "mode", encoding: .utf8)
          if mode == "fail" { XCTFail("Intentional failure"); return }
          if mode == "overflow" { print(String(repeating: "x", count: 1_500_000)) }
          if mode == "stall" {
            let helper = Process()
            helper.executableURL = URL(fileURLWithPath: "/bin/sleep")
            helper.arguments = ["20"]
            try helper.run()
            let pids = String(getpid()) + " " + String(helper.processIdentifier)
            try pids.write(toFile: "test.pids", atomically: true, encoding: .utf8)
            helper.waitUntilExit()
          }
          XCTAssertEqual(constant, 4)
        }
      }
      """
    try Data(code.utf8).write(to: tests.appending(path: "FixtureTests.swift"))
    let test = try LiveRecipe(directory: package, action: .test)
    let build = try LiveRecipe(directory: package, action: .build)
    try fm.createSymbolicLink(at: alias, withDestinationURL: package)
    try require((try? LiveRecipe(directory: alias, action: .build)) == nil, "Symlinked package")
    try fm.moveItem(at: manifest, to: backup)
    try fm.createSymbolicLink(at: manifest, withDestinationURL: backup)
    try require((try? LiveRecipe(directory: package, action: .build)) == nil, "Symlinked manifest")
    try fm.removeItem(at: manifest)
    try fm.moveItem(at: backup, to: manifest)
    let alternate = package.appending(path: "Package@swift-6.swift")
    try fm.createSymbolicLink(at: alternate, withDestinationURL: manifest)
    try require((try? await test.run()) == nil, "Symlinked alternate manifest")
    try fm.removeItem(at: alternate)
    try Data((definition + "\n").utf8).write(to: manifest)
    try require((try? await build.run()) == nil, "Accepted changed manifest")
    try Data(definition.utf8).write(to: manifest)
    print("Folder and manifest checks passed.")
    for mode in ["build", "test", "fail", "overflow", "timeout"] {
      try Data(mode.utf8).write(to: modeFile)
      let recipe = mode == "build" ? build : test
      let result = try await recipe.run(timeout: mode == "timeout" ? .milliseconds(20) : .seconds(90))
      try require(result.success == !["fail", "timeout"].contains(mode), "Exit status for " + mode)
      try require(result.timedOut == (mode == "timeout"), "Timeout")
      try require(result.truncated == (mode == "overflow"), "Log truncation")
      var info = stat()
      try require(lstat(result.log.path, &info) == 0 && info.st_mode & 0o777 == 0o600
        && info.st_size <= 1_048_576, "Log permissions or size")
      if mode != "timeout" { try require(info.st_size > 0, "Empty log") }
      print(mode, result.exitCode, result.elapsed)
    }

    // XCTest starts a distinct process group, as does its helper. Our own
    // unrelated process must survive cancellation of the SwiftPM job.
    let sibling = Process()
    sibling.executableURL = URL(fileURLWithPath: "/bin/sleep")
    sibling.arguments = ["60"]
    try sibling.run()
    defer { if sibling.isRunning { sibling.terminate(); sibling.waitUntilExit() } }
    try Data("stall".utf8).write(to: modeFile)
    for cancel in [true, false] {
      let task = Task { try await test.run(timeout: cancel ? .seconds(15) : .seconds(5)) }
      defer { task.cancel() }
      for _ in 0..<500 where !fm.fileExists(atPath: processFile.path) {
        try await Task.sleep(for: .milliseconds(20))
      }
      let pids = try String(contentsOf: processFile, encoding: .utf8).split(separator: " ").compactMap { pid_t($0) }
      try require(pids.count == 2 && pids.allSatisfy { $0 > 1 && kill($0, 0) == 0 }, "Missing test descendants")
      try fm.removeItem(at: processFile)
      if cancel {
        let start = ContinuousClock.now
        task.cancel()
        do { _ = try await task.value; throw LiveFailure("Cancelled command returned") }
        catch is CancellationError {
          let delay = start.duration(to: .now)
          try require(delay < .seconds(1), "Slow cancellation")
          print("Cancelled in", delay)
        }
      } else {
        try require(try await task.value.timedOut, "Expected test timeout")
      }
      for pid in pids {
        for _ in 0..<50 where kill(pid, 0) == 0 { try await Task.sleep(for: .milliseconds(20)) }
        try require(kill(pid, 0) != 0 && errno == ESRCH, "Orphaned test process")
      }
      try require(sibling.isRunning, "Unrelated process interrupted")
    }
    print("Private logs, nested cancellation and timeout without orphaned processes passed.")
  }
}
