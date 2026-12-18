import Darwin
import Foundation

struct Entry: Identifiable, Codable, Equatable {
  let id: UUID
  let date: Date
  let text: String
  // An imported transcript must not outlive its original retention period.
  var sourceExpiry: Date? = nil

  func expiry(_ retention: Retention) -> Date? {
    guard retention != .off else { return .distantPast }
    guard retention != .forever else { return sourceExpiry }
    let local = date.addingTimeInterval(Double(retention.rawValue) * 86400)
    return min(local, sourceExpiry ?? local)
  }
}

enum Retention: Int, CaseIterable {
  case off = -1
  case day = 1
  case two = 2
  case week = 7
  case forever = 0
  var label: String {
    switch self {
    case .off: "Off"
    case .day: "1 day"
    case .two: "2 days"
    case .week: "7 days"
    case .forever: "Forever"
    }
  }
}

@MainActor final class History: ObservableObject {
  @Published private(set) var entries: [Entry] = []
  @Published private(set) var retention: Retention
  @Published private(set) var problem: String?
  // Let a recovery overlay drop its staged copy when an entry expires or
  // is explicitly removed, including entries hidden by the search filter.
  var didPrune: (([Entry]) -> Void)?
  private let disk: HistoryFile
  private let defaults: UserDefaults
  private var timer: Timer?
  private var epoch = UUID()
  var recordingPermit: UUID? { retention != .off && readable && current ? epoch : nil }
  // One generation followed by unresolved row IDs. Never store text in defaults.
  nonisolated private static let deletionKey = "historyDeletion"
  private var generation: String?
  private var revoked = Set<UUID>()
  private var current: Bool { defaults.stringArray(forKey: Self.deletionKey)?.first == generation }
  private var readable = true
  // Serialize writes. A late autosave must never recreate a deleted history.
  private static let writer = DispatchQueue(label: "sidekick.history", qos: .utility)
  private var revision: UInt64 = 0
  private var pending: DispatchWorkItem?
  private var onDisk = false

  init(
    directory: URL = URL.applicationSupportDirectory.appending(path: "Sidekick"),
    defaults: UserDefaults = .standard
  ) {
    self.defaults = defaults
    disk = HistoryFile(directory.appending(path: "transcripts.json"))
    retention = Retention(rawValue: defaults.object(forKey: "retention") as? Int ?? 1) ?? .day
    if let state = defaults.stringArray(forKey: Self.deletionKey) {
      generation = state.first
      revoked = Set(state.dropFirst().compactMap(UUID.init(uuidString:)))
    }
    if disk.exists {
      onDisk = true
      do { entries = try disk.read().filter { !revoked.contains($0.id) } } catch {
        readable = false
        problem = "History couldn’t be read. Delete All to reset it."
      }
    }
    expire()
  }

  func set(_ value: Retention) {
    guard current else { return }
    if value != .off {
      expire()
      guard retention != .off || !onDisk else { return }
    }
    retention = value
    defaults.set(value.rawValue, forKey: "retention")
    if value == .off { clear() } else { expire() }
  }

  @discardableResult func add(_ text: String, at now: Date = Date()) -> UUID? {
    guard recordingPermit != nil, !text.isEmpty else { return nil }
    expire(now)
    let id = UUID()
    entries.insert(Entry(id: id, date: now, text: text), at: 0)
    schedule()
    // Keep new text in memory until a blocked cleanup can merge the disk rows.
    guard revoked.isEmpty else { return id }
    let snapshot = entries
    revision += 1
    let token = revision
    pending?.cancel()
    onDisk = true
    let job = DispatchWorkItem { [weak self, disk, defaults, generation] in
      let success = defaults.stringArray(forKey: Self.deletionKey)?.first == generation
        && !disk.changed && disk.persist(snapshot)
      DispatchQueue.main.async {
        guard let self, self.revision == token else { return }
        self.pending = nil
        self.problem = success ? nil : "Couldn’t save history. New dictations are only in memory."
      }
    }
    pending = job
    Self.writer.async(execute: job)
    return id
  }

  func flush() { Self.writer.sync {} }
  func remove(_ id: UUID) {
    if retention == .off { clear() }
    else { save(entries.filter { $0.id != id }) }
  }

  func clear() {
    epoch = UUID()
    save([], all: true)
  }

  func expire(_ now: Date = Date()) {
    guard current else { return }
    if retention == .off {
      if onDisk || !entries.isEmpty { clear() }
      return
    }
    let kept = entries.filter { entry in entry.expiry(retention).map { $0 > now } ?? true }
    if kept.count != entries.count || (!revoked.isEmpty && readable) {
      save(kept, now: now)
      return
    }
    schedule()
  }

  private func schedule() {
    timer?.invalidate()
    guard let due = entries.compactMap({ $0.expiry(retention) }).min() else { return }
    let timer = Timer(fire: due, interval: 0, repeats: false) { [weak self] _ in
      Task { @MainActor in self?.expire() }
    }
    RunLoop.main.add(timer, forMode: .common)
    self.timer = timer
  }

  // Expiration, Off and Delete All are barriers. Once they return, no earlier
  // write can race them, and an error is immediately visible to the user.
  private func save(_ kept: [Entry], now: Date = Date(), all: Bool = false) {
    guard current else { return }
    revision += 1
    pending?.cancel()
    pending = nil
    var updated = kept
    let success = Self.writer.sync {
      // Only reread an independently changed snapshot, including after a blocked cleanup.
      if !all && disk.changed && disk.exists {
        guard let rows = try? disk.read() else { return false }
        let known = Set(entries.map(\.id)).union(revoked)
        let fresh = rows.filter { row in
          guard !known.contains(row.id) else { return false }
          if let due = row.expiry(retention), due <= now {
            revoked.insert(row.id)
            return false
          }
          return true
        }
        updated = fresh + kept
      }
      return disk.persist(updated)
    }
    if success {
      revoked.removeAll()
      onDisk = !updated.isEmpty
      readable = true
    } else {
      let retained = Set(kept.map(\.id))
      revoked.formUnion(entries.lazy.map(\.id).filter { !retained.contains($0) })
    }
    let next = UUID().uuidString
    generation = next
    defaults.set([next] + revoked.map(\.uuidString), forKey: Self.deletionKey)
    problem = success ? nil : "Couldn’t update history on disk. Check available space and try again."
    entries = updated
    didPrune?(updated)
    schedule()
  }
}

// Accessed on the shared history writer after initialization. A replaced
// snapshot must not be overwritten by a queued autosave from an older store.
private final class HistoryFile {
  private struct Stamp: Equatable {
    let inode: ino_t
    let time: time_t
    let nanos: Int
    init?(_ file: URL) {
      var info = stat()
      guard lstat(file.path, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else { return nil }
      inode = info.st_ino
      time = info.st_mtimespec.tv_sec
      nanos = info.st_mtimespec.tv_nsec
    }
  }

  private let file: URL
  private var stamp: Stamp?
  init(_ file: URL) {
    self.file = file
    stamp = Stamp(file)
  }

  var exists: Bool { FileManager.default.fileExists(atPath: file.path) }
  var changed: Bool { stamp != Stamp(file) }

  func read() throws -> [Entry] {
    guard Stamp(file) != nil else { throw CocoaError(.fileReadUnknown) }
    return try JSONDecoder().decode([Entry].self, from: Data(contentsOf: file))
  }

  func persist(_ updated: [Entry]) -> Bool {
    do {
      if updated.isEmpty {
        // Delete only the transcript file. FileManager.removeItem would recursively
        // erase an unexpected directory at this path, including during startup.
        return file.withUnsafeFileSystemRepresentation { path in
          guard let path else { return false }
          let removed = unlink(path) == 0 || errno == ENOENT
          if removed { stamp = nil }
          return removed
        }
      } else {
        try FileManager.default.createDirectory(
          at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(updated).write(to: file, options: .atomic)
        var location = file
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try? location.setResourceValues(flags)
      }
      stamp = Stamp(file)
      return true
    } catch { return false }
  }
}
