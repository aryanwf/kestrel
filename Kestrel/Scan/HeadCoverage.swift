import Foundation

struct HeadCoverage {
    enum Direction {
        case left
        case right
        case up
        case down
    }

    struct Target: Equatable {
        let bin: Int
        let direction: Direction
    }

    static let columns = 12
    static let rows = 3
    static let binCount = columns * rows
    static let degreesPerColumn: Float = 15
    static let pitchRowLimit: Float = 10
    static let finishPercent = 85

    private static let sweeps: [(direction: Direction, bins: [Int])] = [
        (.left, [5, 4, 3, 2].map { 1 * HeadCoverage.columns + $0 }),
        (.right, [6, 7, 8, 9].map { 1 * HeadCoverage.columns + $0 }),
        (.up, [5, 6, 4, 7, 3, 8].map { 0 * HeadCoverage.columns + $0 }),
        (.down, [5, 6, 4, 7, 3, 8].map { 2 * HeadCoverage.columns + $0 })
    ]

    private static let required: [Int] = sweeps.flatMap { $0.bins }

    private(set) var filled = [Bool](repeating: false, count: binCount)

    var filledCount: Int { filled.reduce(0) { $0 + ($1 ? 1 : 0) } }

    var percent: Int {
        let done = Self.required.reduce(0) { $0 + (filled[$1] ? 1 : 0) }
        return min(100, done * 100 / Self.required.count)
    }

    var sweepIndex: Int? {
        Self.sweeps.firstIndex { sweep in sweep.bins.contains { !filled[$0] } }
    }

    var target: Target? {
        guard let index = sweepIndex else { return nil }
        let sweep = Self.sweeps[index]
        guard let bin = sweep.bins.first(where: { !filled[$0] }) else { return nil }
        return Target(bin: bin, direction: sweep.direction)
    }

    static func bin(yaw: Float, pitch: Float) -> Int? {
        let column = Int(((yaw + 90) / degreesPerColumn).rounded(.down))
        guard column >= 0, column < columns else { return nil }
        let row = pitch < -pitchRowLimit ? 0 : (pitch > pitchRowLimit ? 2 : 1)
        return row * columns + column
    }

    mutating func record(yaw: Float, pitch: Float) -> Bool {
        guard let index = Self.bin(yaw: yaw, pitch: pitch), !filled[index] else { return false }
        filled[index] = true
        return true
    }

    func guidance() -> String {
        switch sweepIndex {
        case 0: return "Turn slowly to your left"
        case 1: return "Now turn slowly to your right"
        case 2: return "Tilt your head up a little"
        case 3: return "Tilt your head down a little"
        default: return "Looks complete. Tap stop to finish"
        }
    }
}
