import Foundation
import QuartzCore
import os

final class ScanLog: Sendable {
    static let shared = ScanLog()
    static let capacity = 200

    private struct Entries {
        var lines: [String] = []
        var origin = CACurrentMediaTime()
    }

    private let state = OSAllocatedUnfairLock(initialState: Entries())

    var count: Int {
        state.withLock { $0.lines.count }
    }

    func reset(header: String) {
        state.withLock {
            $0.lines.removeAll(keepingCapacity: true)
            $0.origin = CACurrentMediaTime()
        }
        add(header)
    }

    func add(_ text: String) {
        let now = CACurrentMediaTime()
        state.withLock {
            let stamp = String(format: "%6.2f", now - $0.origin)
            $0.lines.append("\(stamp) \(text)")
            if $0.lines.count > Self.capacity { $0.lines.removeFirst($0.lines.count - Self.capacity) }
        }
    }

    func text() -> String {
        state.withLock { $0.lines.joined(separator: "\n") }
    }
}

enum ScanDiagnostics {
    private static let current = OSAllocatedUnfairLock(initialState: "")

    static var line: String {
        current.withLock { $0 }
    }

    static func publish(_ text: String) {
        current.withLock { $0 = text }
    }

    static func clear() {
        publish("")
    }
}
