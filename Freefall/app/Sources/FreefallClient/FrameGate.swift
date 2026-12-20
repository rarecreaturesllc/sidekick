import CoreGraphics
import Foundation
import FreefallCore

/// Cheap change detection for screen frames: a dense 256 x 160 luma sample
/// grid per frame (one point every ~5 px of a 1280 px frame); a frame counts
/// as changed when any point moves by more than `threshold`. Returns the
/// changed region in frame pixels. Pure, unit tested.
///
/// The grid used to be 32 x 20 with four points per cell, which missed small
/// changes such as a few typed characters or a label update. ScreenCaptureKit
/// then stops delivering frames for the idle screen, so the brain planned and
/// verified on a frame from before the action until something else moved.
public struct FrameGate {
    public static let cols = 256, rows = 160
    public var threshold: Int
    public private(set) var last: [UInt8]?
    /// The changed cells of the last change `feed` reported (nil for a first
    /// or unchanged frame). Measured against the same baseline as the rect.
    public private(set) var lastMask: ChangeMask?

    public init(threshold: Int = 6) { self.threshold = threshold }

    /// Sample a luma grid from 32-bit BGRA (or RGBA) pixels.
    public static func grid(bytes: UnsafeRawPointer, width: Int, height: Int, bytesPerRow: Int) -> [UInt8] {
        precondition(cols.isMultiple(of: 4))
        let p = bytes.assumingMemoryBound(to: UInt8.self)
        // Sample at cell centers so a cell's point is not always its first pixel.
        let xs = (0..<cols).map { min(width - 1, ($0 * width + width / 2) / cols) * 4 }
        return [UInt8](unsafeUninitializedCapacity: cols * rows) { result, count in
            let dst = result.baseAddress!
            for r in 0..<rows {
                let row = p + min(height - 1, (r * height + height / 2) / rows) * bytesPerRow
                let line = dst + r * cols
                // Four independent samples, including unaligned source pixels.
                for c in stride(from: 0, to: cols, by: 4) {
                    func pixel(_ i: Int) -> UInt32 {
                        UInt32(littleEndian: UnsafeRawPointer(row + xs[i]).loadUnaligned(as: UInt32.self))
                    }
                    let x = SIMD4(pixel(c), pixel(c + 1), pixel(c + 2), pixel(c + 3))
                    // The high half of (B + R·65536) × (77 + 29·65536)
                    // is 29·B + 77·R. The low product 77·B cannot carry.
                    let br = ((x & 0x00ff00ff) &* 0x001d004d) &>> 16
                    let gray = (br &+ ((x &>> 8) & 255) &* 150) &>> 8
                    let bytes = SIMD4<UInt8>(truncatingIfNeeded: gray)
                    line[c] = bytes[0]; line[c + 1] = bytes[1]
                    line[c + 2] = bytes[2]; line[c + 3] = bytes[3]
                }
            }
            count = cols * rows
        }
    }

    /// Feed a grid; returns nil when unchanged, else the changed rect
    /// `[x, y, w, h]` in a `width` x `height` frame.
    public mutating func feed(_ grid: [UInt8], width: Int, height: Int) -> [Int]? {
        lastMask = nil
        guard let prev = last, prev.count == grid.count else {
            last = grid
            return [0, 0, width, height]
        }
        var minC = Int.max, minR = Int.max, maxC = -1, maxR = -1
        var mask = ChangeMask(cols: Self.cols, rows: grid.count / Self.cols, width: width, height: height)
        // Equal rows need no scan. A changed row contributes only its first
        // and last above-threshold samples to the enclosing rectangle.
        grid.withUnsafeBytes { a in
            prev.withUnsafeBytes { b in
                guard let current = a.baseAddress, let prior = b.baseAddress else { return }
                for start in stride(from: 0, to: grid.count, by: Self.cols) {
                    let end = min(start + Self.cols, grid.count)
                    if threshold >= 0, memcmp(current + start, prior + start, end - start) == 0 { continue }
                    var lo = start
                    while lo < end && abs(Int(a[lo]) - Int(b[lo])) <= threshold { lo += 1 }
                    if lo == end { continue }
                    var hi = end - 1
                    while hi > lo && abs(Int(a[hi]) - Int(b[hi])) <= threshold { hi -= 1 }
                    for i in lo...hi where abs(Int(a[i]) - Int(b[i])) > threshold {
                        mask.set(col: i - start, row: start / Self.cols)
                    }
                    minC = min(minC, lo - start); maxC = max(maxC, hi - start)
                    minR = min(minR, start / Self.cols); maxR = start / Self.cols
                }
            }
        }
        guard maxC >= 0 else { return nil }
        lastMask = mask
        // Keep the baseline until a change is reported so successive small
        // updates can accumulate instead of disappearing into heartbeats.
        last = grid
        let cw = Double(width) / Double(Self.cols), rh = Double(height) / Double(Self.rows)
        let x = Int(Double(minC) * cw), y = Int(Double(minR) * rh)
        // A fractional far edge must include the last sampled pixel.
        return [x, y, min(width, Int(ceil(Double(maxC + 1) * cw))) - x,
                min(height, Int(ceil(Double(maxR + 1) * rh))) - y]
    }

    public mutating func reset() { last = nil; lastMask = nil }
    /// Measure against this earlier, published picture again.
    public mutating func restore(_ grid: [UInt8]?) { last = grid; lastMask = nil }
}
