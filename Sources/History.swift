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
  private let file: URL
  private let defaults: UserDefaults
  private var timer: Timer?
  private var readable = true
  // Serialize writes. A late autosave must never recreate a deleted history.
  private let writer = DispatchQueue(label: "sidekick.history", qos: .utility)
  private var revision: UInt64 = 0
  private var pending: DispatchWorkItem?
  private var onDisk = false

  init(
    directory: URL = URL.applicationSupportDirectory.appending(path: "Sidekick"),
    defaults: UserDefaults = .standard
  ) {
    self.defaults = defaults
    file = directory.appending(path: "transcripts.json")
    retention = Retention(rawValue: defaults.object(forKey: "retention") as? Int ?? 1) ?? .day
    if FileManager.default.fileExists(atPath: file.path) {
      onDisk = true
      do { entries = try JSONDecoder().decode([Entry].self, from: Data(contentsOf: file)) } catch {
        readable = false
        problem = "History couldn’t be read. Delete All to reset it."
      }
    }
    expire()
  }

  func set(_ value: Retention) {
    expire()
    retention = value
    defaults.set(value.rawValue, forKey: "retention")
    expire()
  }

  @discardableResult func add(_ text: String, at now: Date = Date()) -> UUID? {
    guard retention != .off, readable, !text.isEmpty else { return nil }
    expire(now)
    let id = UUID()
    entries.insert(Entry(id: id, date: now, text: text), at: 0)
    schedule()
    let snapshot = entries
    revision += 1
    let token = revision
    pending?.cancel()
    onDisk = true
    let job = DispatchWorkItem { [weak self, file] in
      let success = Self.persist(snapshot, to: file)
      DispatchQueue.main.async {
        guard let self, self.revision == token else { return }
        self.pending = nil
        self.problem = success ? nil : "Couldn’t save history. New dictations are only in memory."
      }
    }
    pending = job
    writer.async(execute: job)
    return id
  }

  func flush() { writer.sync {} }
  func remove(_ id: UUID) { save(entries.filter { $0.id != id }) }
  func clear() { save([]) }

  func expire(_ now: Date = Date()) {
    if retention == .off {
      if onDisk || !entries.isEmpty { clear() }
      return
    }
    let kept = entries.filter { entry in entry.expiry(retention).map { $0 > now } ?? true }
    if kept.count != entries.count {
      save(kept)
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
  private func save(_ updated: [Entry]) {
    revision += 1
    pending?.cancel()
    pending = nil
    guard writer.sync(execute: { Self.persist(updated, to: file) }) else {
      problem = "Couldn’t update history on disk. Check available space and try again."
      return
    }
    onDisk = !updated.isEmpty
    problem = nil
    readable = true
    entries = updated
    didPrune?(updated)
    schedule()
  }

  nonisolated private static func persist(_ updated: [Entry], to file: URL) -> Bool {
    do {
      if updated.isEmpty {
        // Delete only the transcript file. FileManager.removeItem would recursively
        // erase an unexpected directory at this path, including during startup.
        return file.withUnsafeFileSystemRepresentation { path in
          guard let path else { return false }
          return unlink(path) == 0 || errno == ENOENT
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
      return true
    } catch { return false }
  }
}
