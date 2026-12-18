import Darwin
import Foundation
import Synchronization

/// Exercise the actual inspection executor, including a syscall that ignores
/// task cancellation. Never trigger a real privacy prompt or run the queue.
@main struct LiveFileInspectionChecks {
  static func require(_ ok: Bool, _ message: String) throws {
    if !ok { throw LiveFailure(message) }
  }

  final class BlockedRead: Sendable {
    let started = Mutex(false)
    let returned = Mutex(false)
    let resumed = Mutex(false)
    private let pipe = Pipe()

    func inspect() throws -> Int {
      try require(!Thread.isMainThread, "A read ran on the main thread")
      started.withLock { $0 = true }
      defer { returned.withLock { $0 = true } }
      var byte: UInt8 = 0
      while Darwin.read(pipe.fileHandleForReading.fileDescriptor, &byte, 1) < 0 && errno == EINTR {}
      // This is where a late open could otherwise continue to a second read.
      try Task.checkCancellation()
      resumed.withLock { $0 = true }
      return 1
    }

    func release() { try? pipe.fileHandleForWriting.close() }
  }

  @MainActor static func blocked(cancel: Bool) async throws {
    let read = BlockedRead()
    // A future regression that blocks the main actor should fail this test
    // instead of hanging the test runner forever.
    DispatchQueue.global().asyncAfter(deadline: .now() + 14) { [weak read] in read?.release() }
    defer { read.release() }
    let start = ContinuousClock.now
    var deliveries = 0
    let operation = Task {
      let value = try await LiveFileInspection.read { try read.inspect() }
      deliveries += value
    }
    for _ in 0..<200 where !read.started.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(5)) }
    try require(read.started.withLock({ $0 }) && start.duration(to: .now) < .seconds(2),
      "The UI could not run while the kernel read was pending")
    let stop = ContinuousClock.now
    if cancel { operation.cancel() }
    do {
      try await operation.value
      throw LiveFailure("Read completed without a result")
    } catch is CancellationError where cancel {
      try require(stop.duration(to: .now) < .milliseconds(500), "Cancellation waited for the kernel")
      print("Cancelled in", stop.duration(to: .now))
    } catch let error as LiveFailure where !cancel {
      let elapsed = start.duration(to: .now)
      try require(error == LiveFileInspection.timeout && error.message.contains("Files and Folders") &&
        elapsed >= .seconds(10) && elapsed < .seconds(12), "Missing deadline or permission guidance")
      print("Permission deadline", elapsed)
    }
    for _ in 0..<250 {
      do {
        _ = try await LiveFileInspection.read { 2 }
        throw LiveFailure("A second inspection ran during a pending syscall")
      } catch let error as LiveFailure where error == LiveFileInspection.busy {}
    }
    try require(!read.returned.withLock({ $0 }), "Fixture unblocked before timeout/cancel check")
    read.release()
    for _ in 0..<200 {
      do {
        let again = try await LiveFileInspection.read { 3 }
        try require(again == 3 && read.returned.withLock({ $0 }) && !read.resumed.withLock({ $0 }) &&
          deliveries == 0, "Late result or stale inspection continued")
        return
      } catch let error as LiveFailure where error == LiveFileInspection.busy {
        try await Task.sleep(for: .milliseconds(5))
      }
    }
    throw LiveFailure("Inspector did not recover after resolving the file-access prompt")
  }

  static func fixture() async throws {
    let fm = FileManager.default
    guard let path = realpath(fm.temporaryDirectory.path, nil) else { throw LiveFailure("Missing temp folder") }
    defer { free(path) }
    let folder = URL(fileURLWithPath: String(cString: path)).appending(path: UUID().uuidString)
    let inbox = folder.appending(path: "inbox")
    try fm.createDirectory(at: inbox, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: folder) }
    let script = folder.appending(path: "fixture.py")
    let instructions = folder.standardizedFileURL.appending(path: "instructions.md")
    let contents = Data("Inspect local fixtures only.".utf8)
    let item = "synthetic/local"
    try contents.write(to: instructions)
    try Data("raise RuntimeError('Never execute this file')".utf8).write(to: script)
    try Data(#"[{"eligible":true,"repo":"synthetic/local","branch":"main"}]"#.utf8)
      .write(to: folder.appending(path: "inventory.json"))
    let queue = try await LiveFileInspection.read { try LiveQueue(script: script) }
    let flow = LiveObjective.Workflow(script: queue.script.path, scriptHash: queue.scriptSHA256,
      inventoryHash: queue.inventorySHA256, instructions: instructions.path, instructionsHash: LiveFiles.hash(contents),
      bundle: "synthetic.destination", routes: [.init(item: item, project: "Local", label: "Check")],
      phases: [.init(name: "Inspect", task: "Inspect fixture.", weight: 1)], reportingSeconds: 30,
      template: "{ticket} {item} {checkout} {phase} {deadline} {task}", account: NSUserName(), marker: "CHECK")
    let now = Date()
    let plan = LiveObjective(title: "Inspection", original: "Read the fixture", startsAt: now,
      endsAt: now.addingTimeInterval(3600), restrictions: [], applications: [flow.bundle],
      allowSystem: false, steps: [], workflow: flow)
    let target = folder.appending(path: "Inspection.json")
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    try encoder.encode(plan).write(to: target)
    let (loaded, missing) = try await LiveFileInspection.read {
      let named = try LiveObjective.named("Inspection")
      try require(named.lastPathComponent == target.lastPathComponent, "Named objective changed")
      let loaded = try LiveObjective.load(target, now: now)
      return (loaded, try loaded.workflow?.queue?.preflight())
    }
    try require(loaded.userSource == target.path && missing == [item], "Invalid local preflight")
    try require(try fm.contentsOfDirectory(atPath: inbox.path).isEmpty, "Read-only check modified the inbox")
    if getuid() != 0 {
      for url in [target, script] {
        try require(chmod(url.path, 0) == 0, "Could not prepare denied-access fixture")
        defer { chmod(url.path, 0o600) }
        do {
          _ = try await LiveFileInspection.read { try LiveObjective.load(target, now: now) }
          throw LiveFailure("Unreadable input was accepted")
        } catch let error as LocalizedError where error.errorDescription?.contains("Files and Folders") == true {}
      }
    }
    try Data("changed".utf8).write(to: script)
    do {
      _ = try await LiveFileInspection.read { try LiveObjective.load(target, now: now) }
      throw LiveFailure("Changed queue accepted")
    } catch let error as LiveFailure where error.message.contains("Queue, instructions") {}
    print("Plan load, pinned preflight and changed-script refusal passed.")
  }

  @MainActor static func main() async {
    do {
      try await fixture()
      try await blocked(cancel: true)
      try await blocked(cancel: false)
      let cancelled = Task {
        withUnsafeCurrentTask { $0?.cancel() }
        _ = try await LiveFileInspection.read { fatalError("Cancelled read started") }
      }
      do { _ = try await cancelled.value; throw LiveFailure("Lost pre-cancellation") }
      catch is CancellationError {}
      print("Late returns ignored, 500 retries refused while blocked, next inspection succeeded.")
    } catch { print("FAILED", error); exit(1) }
  }
}
