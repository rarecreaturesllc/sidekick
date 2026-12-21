import CryptoKit
import Darwin
import Foundation
import Synchronization

/// The installation directory is an immutable snapshot, ready for MLX to
/// load directly. A sibling staging directory survives cancellation or restart.
struct ModelDownload: Sendable {
  struct File: Sendable {
    let name: String
    let bytes: Int64
    let sha256: String
  }
  let repo: String
  let revision: String
  let hasAudio: Bool
  let files: [File]
  var totalBytes: Int64 { files.reduce(0) { $0 + $1.bytes } }
  private var marker: Data { Data((repo + "\n" + revision).utf8) }
  private static let stamp = ".sidekick-model"

  func isInstalled(at location: URL) -> Bool {
    guard (try? Data(contentsOf: location.appending(path: Self.stamp))) == marker else { return false }
    return files.allSatisfy { item in
      (try? Self.size(location.appending(path: item.name))) == item.bytes
    }
  }

  func install(to destination: URL, progress: @escaping @Sendable (Int64, Int64) -> Void) async throws {
    try await install(to: destination, configuration: .ephemeral, progress: progress)
  }

  func install(to destination: URL, configuration: URLSessionConfiguration,
               progress: @escaping @Sendable (Int64, Int64) -> Void) async throws {
    try Task.checkCancellation()
    let fm = FileManager.default
    let parent = destination.deletingLastPathComponent()
    let name = destination.lastPathComponent
    try fm.createDirectory(at: parent, withIntermediateDirectories: true)
    let fd = open(parent.appending(path: ".\(name).lock").path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw Failure.storage }
    defer { close(fd) }
    guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw Failure.busy }
    let total = totalBytes
    if isInstalled(at: destination) {
      progress(total, total)
      return
    }
    // Clean-up tools can leave the folder behind without its files. This removes only an empty one.
    rmdir(destination.path)
    let replacing = fm.fileExists(atPath: destination.path)
    if replacing {
      guard (try destination.resourceValues(forKeys: [.isSymbolicLinkKey])).isSymbolicLink == false,
        let contents = try? String(contentsOf: destination.appending(path: Self.stamp), encoding: .utf8),
        contents.hasPrefix(repo + "\n") else { throw Failure.occupied }
    }
    var stage = parent.appending(path: ".\(name)-\(revision).partial", directoryHint: .isDirectory)
    try fm.createDirectory(at: stage, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    guard try stage.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false else { throw Failure.storage }
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try? stage.setResourceValues(values)
    var completed: Int64 = 0
    for file in files {
      let path = stage.appending(path: file.name)
      let length = try Self.size(path)
      if length > file.bytes { try fm.removeItem(at: path) } else { completed += length }
    }
    let remaining = total - completed
    if let space = try parent.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
      .volumeAvailableCapacityForImportantUsage, space < remaining + 1_073_741_824 {
      throw Failure.space(remaining + 1_073_741_824)
    }
    progress(completed, total)
    for file in files {
      try Task.checkCancellation()
      let path = stage.appending(path: file.name)
      let start = completed - (try Self.size(path))
      for attempt in 0...3 {
        try Task.checkCancellation()
        do {
          let offset = try Self.size(path)
          if offset < file.bytes {
            let url = URL(string: "https://huggingface.co/\(repo)/resolve/\(revision)/\(file.name)")!
            try await Transfer.fetch(url: url, to: path, file: file, offset: offset, configuration: configuration) {
              progress(start + $0, total)
            }
          }
          guard try Self.verify(file, at: path) else {
            try fm.removeItem(at: path)
            throw Failure.checksum(file.name)
          }
          break
        } catch {
          try Task.checkCancellation()
          let transient = (error as? Failure)?.retryable ?? (error is URLError)
          guard transient && attempt < 3 else { throw error }
          try await Task.sleep(for: .seconds(1 << attempt))
        }
      }
      completed = start + file.bytes
      progress(completed, total)
    }
    try Task.checkCancellation()
    try marker.write(to: stage.appending(path: Self.stamp), options: .atomic)
    if replacing {
      // Exchange directories on the same volume without exposing partial files.
      guard renamex_np(stage.path, destination.path, UInt32(RENAME_SWAP)) == 0 else { throw Failure.storage }
      try? fm.removeItem(at: stage)
    } else {
      try fm.moveItem(at: stage, to: destination)
    }
  }

  private static func size(_ path: URL) throws -> Int64 {
    var info = stat()
    if lstat(path.path, &info) != 0 {
      if errno == ENOENT { return 0 }
      throw Failure.storage
    }
    guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else { throw Failure.storage }
    return info.st_size
  }

  private static func verify(_ file: File, at path: URL) throws -> Bool {
    guard try size(path) == file.bytes else { throw Failure.truncated }
    let input = try FileHandle(forReadingFrom: path)
    defer { try? input.close() }
    var hasher = SHA256()
    while let bytes = try autoreleasepool(invoking: { try input.read(upToCount: 4 * 1024 * 1024) }) {
      try Task.checkCancellation()
      hasher.update(data: bytes)
    }
    return hasher.finalize().map { String(format: "%02x", $0) }.joined() == file.sha256
  }

  private enum Failure: LocalizedError {
    case storage, occupied, busy, truncated, space(Int64), checksum(String), response(Int)
    var retryable: Bool {
      switch self {
      case .truncated: true
      case .response(let code): code == 429 || code >= 500
      default: false
      }
    }
    var errorDescription: String? {
      switch self {
      case .storage: "Sidekick couldn’t write to the local model folder."
      case .occupied: "The selected model folder already contains other data."
      case .busy: "Sidekick is already installing this model."
      case .truncated: "The transfer stopped early. Retry to resume."
      case .space(let bytes): "Installation needs " + ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) + " of free space."
      case .checksum(let file): "The download of \(file) failed verification. Retry to download a fresh copy."
      case .response(let status): "The model server returned an unexpected response (\(status)). Retry the download."
      }
    }
  }

  /// Foundation serializes delegate calls on the session's private queue.
  /// Only URLSessionTask.cancel() crosses that boundary.
  private final class Transfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let output: FileHandle
    private let file: File
    private let report: @Sendable (Int64) -> Void
    private let finish: CheckedContinuation<Void, Error>
    private var written: Int64
    private var failure: Error?
    private var lastProgress = ContinuousClock.now

    private init(output: FileHandle, file: File, offset: Int64, report: @escaping @Sendable (Int64) -> Void,
                 finish: CheckedContinuation<Void, Error>) {
      self.output = output
      self.file = file
      self.written = offset
      self.report = report
      self.finish = finish
    }

    static func fetch(url: URL, to path: URL, file: File, offset: Int64, configuration: URLSessionConfiguration,
                      report: @escaping @Sendable (Int64) -> Void) async throws {
      let fd = open(path.path, O_CREAT | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
      guard fd >= 0 else { throw Failure.storage }
      let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
      defer { try? handle.close() }
      try handle.seek(toOffset: UInt64(offset))
      var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 90)
      request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
      if offset > 0 { request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range") }
      let session = URLSession(configuration: configuration)
      defer { session.finishTasksAndInvalidate() }
      let task = session.dataTask(with: request)
      // Cancel only after the delegate is installed. Otherwise cancellation
      // during startup could complete the task before anyone is listening.
      let started = Mutex(false)
      try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
          started.withLock { active in
            guard !Task.isCancelled else {
              continuation.resume(throwing: CancellationError())
              return
            }
            task.delegate = Transfer(output: handle, file: file, offset: offset, report: report, finish: continuation)
            task.resume()
            active = true
          }
        }
      } onCancel: {
        if started.withLock({ $0 }) { task.cancel() }
      }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
      let http = response as? HTTPURLResponse
      do {
        switch http?.statusCode {
        case 200:
          // Some CDNs ignore Range. Start over rather than appending the whole file.
          if written != 0 { try output.truncate(atOffset: 0); written = 0 }
        case 206:
          guard http?.value(forHTTPHeaderField: "Content-Range") == "bytes \(written)-\(file.bytes - 1)/\(file.bytes)" else {
            throw Failure.response(206)
          }
        default: throw Failure.response(http?.statusCode ?? 0)
        }
        completionHandler(.allow)
      } catch {
        failure = error
        completionHandler(.cancel)
      }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
      guard failure == nil else { return }
      do {
        guard written + Int64(data.count) <= file.bytes else { throw Failure.response(200) }
        try output.write(contentsOf: data)
        written += Int64(data.count)
        if ContinuousClock.now - lastProgress > .milliseconds(120) {
          report(written)
          lastProgress = .now
        }
      } catch {
        failure = error
        dataTask.cancel()
      }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
      if let problem = failure ?? error { finish.resume(throwing: problem) }
      else { finish.resume() }
    }
  }
}
