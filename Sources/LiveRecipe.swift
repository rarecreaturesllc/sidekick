import Darwin
import Foundation

/// Explicit consent to execute trusted Swift package code is required. This
/// restricts the invocation and pins the selected folder and manifests. It is
/// not a sandbox for packages, dependencies, plugins or test code.
struct LiveRecipe: Sendable {
  enum Action: String, Sendable { case build, test }
  struct Outcome: Sendable {
    let exitCode: Int32
    let timedOut: Bool
    let log: URL
    let truncated: Bool
    let elapsed: TimeInterval
    var success: Bool { !timedOut && exitCode == 0 }
  }

  let directory: URL
  let action: Action
  private let identity: Identity

  private struct Identity: Sendable, Equatable {
    let device: dev_t
    let inode: ino_t
    let manifests: [String: String]

    init(_ directory: URL, fd: Int32) throws {
      var info = stat()
      guard fd >= 0, fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid(),
        directory.standardizedFileURL.path == directory.resolvingSymlinksInPath().path
      else { throw LiveFailure("Choose a local Swift package folder you own without symbolic links.") }
      device = info.st_dev
      inode = info.st_ino
      let names = try FileManager.default.contentsOfDirectory(atPath: directory.path).filter {
        $0 == "Package.swift" || ($0.hasPrefix("Package@swift-") && $0.hasSuffix(".swift"))
      }
      guard names.contains("Package.swift"), names.count <= 32 else {
        throw LiveFailure("Select a Swift package containing Package.swift.")
      }
      var pins = [String: String]()
      for name in names {
        var file = stat()
        guard fstatat(fd, name, &file, AT_SYMLINK_NOFOLLOW) == 0, file.st_mode & S_IFMT == S_IFREG,
          file.st_nlink == 1 else { throw LiveFailure("Choose a package without linked manifests.") }
        pins[name] = LiveFiles.hash(try LiveFiles.read(directory.appending(path: name), limit: 1_048_576))
      }
      manifests = pins
    }
  }

  init(directory: URL, action: Action) throws {
    guard directory.isFileURL, directory.host?.isEmpty != false else {
      throw LiveFailure("Choose a local Swift package.")
    }
    let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
    defer { if fd >= 0 { close(fd) } }
    self.identity = try Identity(directory, fd: fd)
    self.directory = directory
    self.action = action
  }

  func run(timeout: Duration = .seconds(900)) async throws -> Outcome {
    try Task.checkCancellation()
    guard timeout > .zero else { throw LiveFailure("Choose a positive timeout.") }
    let cancelled = Pipe()
    let outcome: Outcome = try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        DispatchQueue.global(qos: .utility).async {
          continuation.resume(with: Result {
            try execute(timeout: timeout, cancelled: cancelled.fileHandleForReading.fileDescriptor)
          })
        }
      }
    } onCancel: { try? cancelled.fileHandleForWriting.close() }
    try Task.checkCancellation()
    return outcome
  }

  // Bind cwd to the inspected directory descriptor. Atomically create a new
  // process group so cancellation never signals other Swift builds.
  private func launch(folder: Int32, output: Int32) throws -> pid_t {
    let failure = LiveFailure("Unable to launch the Swift toolchain.")
    var files: posix_spawn_file_actions_t?
    var attrs: posix_spawnattr_t?
    guard posix_spawn_file_actions_init(&files) == 0 else { throw failure }
    defer { posix_spawn_file_actions_destroy(&files) }
    guard posix_spawnattr_init(&attrs) == 0 else { throw failure }
    defer { posix_spawnattr_destroy(&attrs) }
    guard posix_spawnattr_setflags(&attrs, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT)) == 0,
      posix_spawnattr_setpgroup(&attrs, 0) == 0,
      posix_spawn_file_actions_addfchdir(&files, folder) == 0,
      posix_spawn_file_actions_addopen(&files, STDIN_FILENO, "/dev/null", O_RDONLY, 0) == 0,
      posix_spawn_file_actions_adddup2(&files, output, STDOUT_FILENO) == 0,
      posix_spawn_file_actions_adddup2(&files, output, STDERR_FILENO) == 0 else { throw failure }
    let path = "/usr/bin/swift"
    let environment = [
      "HOME=" + FileManager.default.homeDirectoryForCurrentUser.path, "TMPDIR=" + NSTemporaryDirectory(),
      "PATH=/usr/bin:/bin:/usr/sbin:/sbin", "LANG=en_US.UTF-8", "GIT_TERMINAL_PROMPT=0",
      "GIT_ALLOW_PROTOCOL=file", "GIT_CONFIG_NOSYSTEM=1", "GIT_CONFIG_GLOBAL=/dev/null"
    ]
    var argv = [strdup(path), strdup(action.rawValue), nil]
    var envp = environment.map { strdup($0) } + [nil]
    defer { (argv + envp).forEach { free($0) } }
    var pid: pid_t = 0
    guard !argv.dropLast().contains(nil), !envp.dropLast().contains(nil),
      posix_spawn(&pid, path, &files, &attrs, &argv, &envp) == 0, pid > 1 else { throw failure }
    return pid
  }

  private func execute(timeout: Duration, cancelled: Int32) throws -> Outcome {
    let folder = open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
    defer { if folder >= 0 { close(folder) } }
    guard try Identity(directory, fd: folder) == identity else {
      throw LiveFailure("The selected package changed. Review it again before running Swift.")
    }
    let logs = LiveFiles.root.appending(path: "Builds")
    try LiveFiles.prepare(logs)
    let log = logs.appending(path: UUID().uuidString + ".log")
    let fd = open(log.path, O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW | O_WRONLY, 0o600)
    guard fd >= 0 else { throw LiveFailure("Could not create a private build log.") }
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? file.close() }
    let stream = Pipe()
    let reader = stream.fileHandleForReading.fileDescriptor
    var fds = [pollfd(fd: cancelled, events: Int16(POLLIN), revents: 0),
               pollfd(fd: reader, events: Int16(POLLIN), revents: 0)]
    guard poll(&fds, 1, 0) == 0 else { throw CancellationError() }
    let start = ContinuousClock.now
    let pid = try launch(folder: folder, output: stream.fileHandleForWriting.fileDescriptor)
    var status: Int32 = 0
    var reaped = false
    defer {
      if !reaped {
        terminate(pid)
        while waitpid(pid, &status, 0) == -1 && errno == EINTR {}
      }
    }
    try stream.fileHandleForWriting.close()
    var written = 0, truncated = false, timedOut = false
    var bytes = [UInt8](repeating: 0, count: 16_384)
    let failure = LiveFailure("Could not verify the Swift process result.")
    while true {
      let remaining = timeout - start.duration(to: .now)
      if remaining <= .zero { timedOut = true; break }
      let delay = min(remaining, .milliseconds(100))
      let ready = poll(&fds, 2, Int32(delay.components.attoseconds / 1_000_000_000_000_000) + 1)
      if ready < 0 && errno == EINTR { continue }
      guard ready >= 0 else { throw failure }
      if fds[0].revents != 0 { throw CancellationError() }
      if fds[1].revents != 0 {
        let n = Darwin.read(reader, &bytes, bytes.count)
        if n < 0 && errno == EINTR { continue }
        guard n >= 0 else { throw failure }
        if n > 0 {
          let count = min(n, 1_048_576 - written)
          if count > 0 { try file.write(contentsOf: bytes.prefix(count)) }
          written += count
          if count < n { truncated = true }
          continue // Drain even after the log cap so the child cannot block.
        }
        fds[1].fd = -1
      }
      let result = waitpid(pid, &status, WNOHANG)
      if result == 0 || (result < 0 && errno == EINTR) { continue }
      reaped = result == pid || errno == ECHILD
      guard result == pid else { throw failure }
      break
    }
    let elapsed = start.duration(to: .now).components
    let signal = status & 0x7f
    let code = timedOut ? -SIGKILL : (signal == 0 ? (status >> 8) & 0xff : -signal)
    return Outcome(exitCode: code, timedOut: timedOut, log: log, truncated: truncated,
      elapsed: Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18)
  }

  /// SwiftPM starts XCTest in its own process group. Freeze the owned job
  /// before walking direct children, then terminate from the leaves inward.
  /// Never search for other jobs by executable name or package path.
  private func terminate(_ pid: pid_t) {
    kill(-pid, SIGSTOP)
    var tree = [pid]
    var index = 0
    var children = [pid_t](repeating: 0, count: 1024)
    while index < tree.count {
      let parent = tree[index]
      index += 1
      let count = proc_listchildpids(parent, &children, Int32(children.count * MemoryLayout<pid_t>.stride))
      for child in children.prefix(max(0, Int(count))) where child > 1 {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(child, PROC_PIDTBSDINFO, 0, &info, size) == size,
          info.pbi_ppid == parent, info.pbi_uid == getuid(), kill(child, SIGSTOP) == 0 else { continue }
        tree.append(child)
      }
    }
    for child in tree.dropFirst().reversed() { kill(child, SIGKILL) }
    kill(-pid, SIGKILL)
  }
}
