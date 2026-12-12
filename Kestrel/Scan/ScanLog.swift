import Foundation
import QuartzCore

final class ScanLog {
    static let shared = ScanLog()
    static let capacity = 200

    private let lock = NSLock()
    private var entries: [String] = []
    private var origin = CACurrentMediaTime()

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return entries.count
    }

    func reset(header: String) {
        lock.lock()
        entries.removeAll(keepingCapacity: true)
        origin = CACurrentMediaTime()
        lock.unlock()
        add(header)
    }

    func add(_ text: String) {
        let stamp = String(format: "%6.2f", CACurrentMediaTime() - origin)
        lock.lock()
        entries.append("\(stamp) \(text)")
        if entries.count > Self.capacity { entries.removeFirst(entries.count - Self.capacity) }
        lock.unlock()
    }

    func text() -> String {
        lock.lock()
        defer { lock.unlock() }
        return entries.joined(separator: "\n")
    }
}

enum ScanDiagnostics {
    private static let lock = NSLock()
    private static var current = ""

    static var line: String {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    static func publish(_ text: String) {
        lock.lock()
        current = text
        lock.unlock()
    }

    static func clear() {
        publish("")
    }
}
