import Foundation

/// Explicit typed requests only. Never derive a server, executable, or arguments
/// from a model response, screen, speech transcript or queued turn.
struct LiveMCP: Sendable {
  let alias: String
  let query: String

  init?(_ value: String) {
    guard value.hasPrefix("/mcp "), value.utf8.count <= 2086,
          LiveFiles.reviewable(value) else { return nil }
    let fields = value.dropFirst(5).split(separator: " ", maxSplits: 1)
    guard let first = fields.first, first.wholeMatch(of: #/[a-z][a-z0-9_-]{0,31}/#) != nil else { return nil }
    alias = String(first)
    query = fields.count == 2 ? String(fields[1]) : ""
    guard query.utf8.count <= 2048 else { return nil }
  }

  struct Reply: Decodable {
    let command, tool, configID, text, error: String?
  }

  func invoke(configID: String? = nil, resources: URL, config: URL) async throws -> Reply {
    let process = Process()
    process.executableURL = resources.appending(path: "brain/python/bin/python3")
    process.arguments = ["-IB", resources.appending(path: "sidekick-mcp.py").path, config.path]
    process.environment = ["PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8"]
    process.currentDirectoryURL = URL(fileURLWithPath: "/")
    let input = Pipe(), output = Pipe()
    process.standardInput = input
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    // A bridge that exits before it reads must not end Sidekick with SIGPIPE.
    guard fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else { throw LiveFailure("MCP failed.") }
    var payload: [String: Any] = ["alias": alias, "query": query, "inspect": configID == nil]
    if let configID { payload["configID"] = configID }
    let data = try JSONSerialization.data(withJSONObject: payload) + Data([10])
    try Task.checkCancellation()
    try process.run()
    // The bridge stops itself after eight seconds. This covers one that never got that far.
    let watchdog = Task.detached {
      do { try await Task.sleep(for: .seconds(10)) } catch { return }
      if process.isRunning { process.terminate() }
    }
    defer { watchdog.cancel() }
    return try await withTaskCancellationHandler {
      let reply = try await Task.detached(priority: .userInitiated) {
        defer { if process.isRunning { process.terminate() } }
        try input.fileHandleForWriting.write(contentsOf: data)
        try input.fileHandleForWriting.close()
        let bytes = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard !bytes.isEmpty else { throw LiveFailure("The MCP lookup stopped before it answered.") }
        guard bytes.count <= 32768 else { throw LiveFailure("MCP response too large.") }
        let result = try JSONDecoder().decode(Reply.self, from: bytes)
        guard process.terminationStatus == 0, result.error == nil else {
          throw LiveFailure(result.error ?? "MCP failed.")
        }
        return result
      }.value
      try Task.checkCancellation()
      return reply
    } onCancel: {
      if process.isRunning { process.terminate() }
    }
  }
}
