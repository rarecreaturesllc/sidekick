import CryptoKit
import Foundation
import Synchronization

/// Intercept every request, including unexpected URLs. Never contact the Hub.
private final class FixtureProtocol: URLProtocol, @unchecked Sendable {
  static let pending = AsyncStream<Void>.makeStream()
  static let retries = Mutex(0)

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func stopLoading() {}

  override func startLoading() {
    let url = request.url!
    let name = url.lastPathComponent
    precondition(url.absoluteString == "https://huggingface.co/fake/fake/resolve/v1/\(name)")
    precondition(request.value(forHTTPHeaderField: "Range") == "bytes=3-")
    let status: Int
    let body: String
    var headers: [String: String] = [:]
    switch name {
    case "pause":
      Self.pending.continuation.yield()
      return
    case "resume", "bad-range":
      status = 206
      headers["Content-Range"] = name == "resume" ? "bytes 3-5/6" : "bytes 1-5/6"
      body = "def"
    case "retry":
      status = Self.retries.withLock { attempts in
        attempts += 1
        return attempts == 1 ? 503 : 200
      }
      body = status == 503 ? "" : "abcdef"
    case "ignored-range", "bad-hash":
      status = 200
      body = name == "bad-hash" ? "ABCDEF" : "abcdef"
    default: preconditionFailure("Unexpected request for \(url)")
    }
    let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers)!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: Data(body.utf8))
    client?.urlProtocolDidFinishLoading(self)
  }
}

@main
struct ModelDownloadChecks {
  static func main() async throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? fm.removeItem(at: root) }
    let hash = SHA256.hash(data: Data("abcdef".utf8)).map { String(format: "%02x", $0) }.joined()
    for name in ["resume", "ignored-range", "retry", "bad-hash", "bad-range", "pause"] {
      let config = URLSessionConfiguration.ephemeral
      config.protocolClasses = [FixtureProtocol.self]
      let model = ModelDownload(repo: "fake/fake", revision: "v1", hasAudio: true,
                                files: [.init(name: name, bytes: 6, sha256: hash)])
      let directory = root.appending(path: name)
      let stage = root.appending(path: ".\(name)-v1.partial")
      let stagedFile = stage.appending(path: name)
      try fm.createDirectory(at: stage, withIntermediateDirectories: true)
      try Data("abc".utf8).write(to: stagedFile)
      let task = Task {
        try await model.install(to: directory, configuration: config) { current, total in
          precondition(total == 6 && (0...6).contains(current))
        }
      }
      if name == "pause" {
        for await _ in FixtureProtocol.pending.stream { break }
        task.cancel()
      }
      do {
        try await task.value
        precondition(["resume", "ignored-range", "retry"].contains(name))
        precondition(model.isInstalled(at: directory) && !fm.fileExists(atPath: stage.path))
        let result = try Data(contentsOf: directory.appending(path: name))
        precondition(result == Data("abcdef".utf8))
        try await model.install(to: directory, configuration: config) { current, total in
          precondition(current == total)
        }
      } catch {
        precondition(!fm.fileExists(atPath: directory.path))
        switch name {
        case "pause":
          precondition(error is CancellationError)
          let saved = try Data(contentsOf: stagedFile)
          precondition(saved == Data("abc".utf8))
        case "bad-hash":
          precondition(error.localizedDescription.contains("verification") && !fm.fileExists(atPath: stagedFile.path))
        case "bad-range":
          precondition(error.localizedDescription.contains("206"))
        default: throw error
        }
      }
    }
    // An emptied model folder installs again. One with other data is left alone.
    let staged = ModelDownload(repo: "fake/fake", revision: "v2", hasAudio: true,
                               files: [.init(name: "weights", bytes: 6, sha256: hash)])
    for occupied in [false, true] {
      let directory = root.appending(path: "emptied-\(occupied)")
      let stage = root.appending(path: ".emptied-\(occupied)-v2.partial")
      for folder in [directory, stage] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
      try Data("abcdef".utf8).write(to: stage.appending(path: "weights"))
      let other = directory.appending(path: "notes")
      if occupied { try Data("mine".utf8).write(to: other) }
      do {
        try await staged.install(to: directory) { _, _ in }
        precondition(!occupied && staged.isInstalled(at: directory))
      } catch {
        precondition(occupied && fm.fileExists(atPath: other.path), "\(error)")
      }
    }
    precondition(FixtureProtocol.retries.withLock { $0 } == 2)
    print("Offline model download checks passed")
  }
}
