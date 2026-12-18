import Testing
@testable import FreefallClient

struct FrameGateCoverageTests {
    @Test func paddedAndUnalignedRowsMatchScalarLuma() {
        for (w, h, pad) in [(1, 1, 0), (117, 73, 5), (257, 161, 1), (1280, 831, 32)] {
            let pitch = 4 * w + pad
            var pixels = [UInt8](repeating: 0, count: pitch * h + 3)
            for i in pixels.indices { pixels[i] = UInt8(truncatingIfNeeded: i * 63 + (i >> 3)) }
            let samples = pixels.withUnsafeBytes {
                FrameGate.grid(bytes: $0.baseAddress! + 3, width: w, height: h, bytesPerRow: pitch)
            }
            var expected = [UInt8]()
            for y in 0..<FrameGate.rows {
                let row = (2 * y + 1) * h / (2 * FrameGate.rows)
                for x in 0..<FrameGate.cols {
                    let col = (2 * x + 1) * w / (2 * FrameGate.cols)
                    let i = 3 + pitch * row + 4 * col
                    let b = Int(pixels[i]), g = Int(pixels[i + 1]), r = Int(pixels[i + 2])
                    expected.append(UInt8((29 * b + 150 * g + 77 * r) / 256))
                }
            }
            #expect(samples == expected)
        }
    }

    @Test func everyReportedRegionIncludesItsChangedSample() throws {
        let cols = FrameGate.cols, rows = FrameGate.rows
        for (w, h) in [(160, 120), (257, 161), (913, 577), (1280, 831)] {
            var gate = FrameGate()
            var grid = [UInt8](repeating: 0, count: cols * rows)
            _ = gate.feed(grid, width: w, height: h)
            for i in 0..<max(cols, rows) {
                let col = i % cols, row = i % rows
                let x = ((2 * col + 1) * w) / (2 * cols)
                let y = ((2 * row + 1) * h) / (2 * rows)
                grid[row * cols + col] = 255
                let change = gate.feed(grid, width: w, height: h)
                let r = try #require(change)
                #expect(r[0] <= x && x < r[0] + r[2] && r[0] + r[2] <= w)
                #expect(r[1] <= y && y < r[1] + r[3] && r[1] + r[3] <= h)
            }
        }
    }

    @Test func rowExtremesMatchAFullScanAcrossAccumulatedChanges() {
        let w = FrameGate.cols, h = FrameGate.rows
        var seed: UInt64 = 0x7e57
        func random(_ bound: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1
            return Int((seed >> 32) % UInt64(bound))
        }
        for threshold in [-1, 0, 1, 6, 254, 255] {
            var grid = [UInt8](repeating: 100, count: w * h)
            var baseline = grid, gate = FrameGate(threshold: threshold)
            #expect(gate.feed(grid, width: w, height: h) == [0, 0, w, h])
            for cycle in 0..<40 {
                if cycle < 8 { grid[w - 1] += 1 }
                else {
                    for _ in 0..<random(128) { grid[random(grid.count)] = UInt8(random(256)) }
                }
                var x0 = w, y0 = h, x1 = -1, y1 = -1
                for i in grid.indices where abs(Int(grid[i]) - Int(baseline[i])) > threshold {
                    x0 = min(x0, i % w); x1 = max(x1, i % w)
                    y0 = min(y0, i / w); y1 = max(y1, i / w)
                }
                let expected = x1 < 0 ? nil : [x0, y0, x1 - x0 + 1, y1 - y0 + 1]
                #expect(gate.feed(grid, width: w, height: h) == expected)
                if expected != nil { baseline = grid }
                #expect(gate.last == baseline)
            }
        }
    }
}
