import Foundation

final class DepthFilter {
    static let width = 192
    static let height = 144
    static let count = width * height

    private let filtered = UnsafeMutablePointer<Float>.allocate(capacity: DepthFilter.count)
    private let misses = UnsafeMutablePointer<UInt8>.allocate(capacity: DepthFilter.count)
    private let ages = UnsafeMutablePointer<UInt8>.allocate(capacity: DepthFilter.count)

    private static let smoothing: Float = 0.35
    private static let holdFrames: UInt8 = 2
    private static let minimumAge: UInt8 = 2
    private static let minimumNeighbours = 2
    private static let holeNeighbours = 6

    init() {
        reset()
    }

    deinit {
        filtered.deallocate()
        misses.deallocate()
        ages.deallocate()
    }

    func reset() {
        filtered.update(repeating: 0, count: Self.count)
        misses.update(repeating: 0, count: Self.count)
        ages.update(repeating: 0, count: Self.count)
    }

    func update(base: UnsafeRawPointer, rowBytes: Int, width: Int, height: Int, isHalf: Bool,
                minRange: Float, maxRange: Float) {
        let gw = Self.width
        let gh = Self.height
        for gy in 0..<gh {
            let y = min(height - 1, (gy * height + height / 2) / gh)
            let row = base.advanced(by: y * rowBytes)
            for gx in 0..<gw {
                let x = min(width - 1, (gx * width + width / 2) / gw)
                let value: Float = isHalf
                    ? Float(row.load(fromByteOffset: x * 2, as: Float16.self))
                    : row.load(fromByteOffset: x * 4, as: Float.self)
                let index = gy * gw + gx
                if value.isFinite, value > minRange, value < maxRange {
                    misses[index] = 0
                    let current = filtered[index]
                    if current <= 0 {
                        filtered[index] = value
                        ages[index] = 1
                    } else {
                        let jump = 0.03 + 0.04 * current
                        if abs(value - current) > jump {
                            filtered[index] = value
                        } else {
                            filtered[index] = current + (value - current) * Self.smoothing
                        }
                        if ages[index] < 255 { ages[index] += 1 }
                    }
                } else if filtered[index] > 0 {
                    misses[index] += 1
                    if misses[index] > Self.holdFrames {
                        filtered[index] = 0
                        ages[index] = 0
                    }
                }
            }
        }
    }

    private func holeValue(gx: Int, gy: Int) -> Float {
        let gw = Self.width
        let gh = Self.height
        var sum: Float = 0
        var smallest = Float.greatestFiniteMagnitude
        var largest: Float = 0
        var count = 0
        for dy in -1...1 {
            let ny = gy + dy
            guard ny >= 0, ny < gh else { continue }
            for dx in -1...1 where dx != 0 || dy != 0 {
                let nx = gx + dx
                guard nx >= 0, nx < gw else { continue }
                let neighbour = ny * gw + nx
                let value = filtered[neighbour]
                guard value > 0, ages[neighbour] >= Self.minimumAge else { continue }
                sum += value
                smallest = min(smallest, value)
                largest = max(largest, value)
                count += 1
            }
        }
        guard count >= Self.holeNeighbours else { return 0 }
        let mean = sum / Float(count)
        return largest - smallest < 0.015 + 0.03 * mean ? mean : 0
    }

    func emit(into target: UnsafeMutablePointer<Float>) {
        let gw = Self.width
        let gh = Self.height
        for gy in 0..<gh {
            for gx in 0..<gw {
                let index = gy * gw + gx
                let depth = filtered[index]
                if depth <= 0 {
                    target[index] = holeValue(gx: gx, gy: gy)
                    continue
                }
                if ages[index] < Self.minimumAge {
                    target[index] = 0
                    continue
                }
                let tolerance = 0.05 + 0.06 * depth
                var close = 0
                var dy = -1
                while dy <= 1 {
                    let ny = gy + dy
                    if ny >= 0, ny < gh {
                        var dx = -1
                        while dx <= 1 {
                            let nx = gx + dx
                            if (dx != 0 || dy != 0), nx >= 0, nx < gw {
                                let other = filtered[ny * gw + nx]
                                if other > 0, abs(other - depth) < tolerance { close += 1 }
                            }
                            dx += 1
                        }
                    }
                    dy += 1
                }
                target[index] = close >= Self.minimumNeighbours ? depth : 0
            }
        }
    }
}
