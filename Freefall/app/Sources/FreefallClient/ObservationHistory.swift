import Foundation

/// The newest masked observation of one approved capture, and the one from
/// before the last change worth comparing with. A gap retires even a very
/// recent picture synchronously.
public final class ObservationHistory: @unchecked Sendable {
    private let lock = NSLock()
    private var generation = UUID()
    private var latest: CapturedFrame?
    private var previous: CapturedFrame?
    private var cutoff = -Double.infinity

    /// A change over no more than this share of the frame (a caret blink, a
    /// pointer move, a few typed characters) keeps the earlier picture: the
    /// comparison then shows it and the larger change before it.
    static let smallChange = 0.005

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
            let prior = latest
            expireLocked(at: frame.ts)
            if let prior, prior.display != frame.display {
                generation = UUID()
                previous = nil
            } else if frame.changedRect?.isEmpty == false, previous == nil || !Self.isSmall(frame) {
                previous = latest
            }
            latest = frame
        }
    }

    /// The changed cells decide: the rectangle around a caret and a pointer
    /// far apart can cover most of the frame.
    private static func isSmall(_ frame: CapturedFrame) -> Bool {
        if let mask = frame.changeMask { return mask.share <= smallChange }
        guard let r = frame.changedRect, r.count == 4, frame.width > 0, frame.height > 0 else { return false }
        return Double(r[2]) * Double(r[3]) <= smallChange * Double(frame.width) * Double(frame.height)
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
