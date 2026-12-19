import Foundation

/// The two most recent distinct masked observations of one approved
/// capture. A gap retires even a very recent picture synchronously.
public final class ObservationHistory: @unchecked Sendable {
    private let lock = NSLock()
    private var generation = UUID()
    private var latest: CapturedFrame?
    private var previous: CapturedFrame?
    private var cutoff = -Double.infinity

    public init() {}
    public var epoch: UUID { lock.withLock { generation } }

    public func invalidate(at time: Double) {
        lock.withLock {
            generation = UUID()
            cutoff = max(cutoff, time)
            latest = nil
            previous = nil
        }
    }

    public func record(_ frame: CapturedFrame) {
        lock.withLock {
            guard let time = frame.captured, time >= 0, time <= frame.ts, time > cutoff,
                  time > (latest?.captured ?? -1) else { return }
            if let prior = latest, prior.display != frame.display {
                generation = UUID()
                previous = nil
            } else if frame.changedRect?.isEmpty == false {
                previous = latest
            }
            latest = frame
            expireLocked(at: frame.ts)
        }
    }

    private func expireLocked(at now: Double) {
        if let time = previous?.captured, now - time > 5 { previous = nil }
        if let time = latest?.captured, now - time > 5 { latest = nil }
    }

    func read(at now: Double, previous wantsPrevious: Bool = false) -> CapturedFrame? {
        let result = sample(at: now)
        return wantsPrevious ? result?.previous : result?.current
    }

    public func sample(at now: Double) -> (current: CapturedFrame, previous: CapturedFrame?, epoch: UUID)? {
        lock.withLock {
            expireLocked(at: now)
            guard let latest, let time = latest.captured, time <= now, now - time <= 0.15 else { return nil }
            return (latest, previous, generation)
        }
    }
}
