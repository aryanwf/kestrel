import Foundation
import SwiftUI
import os

protocol SettingValue: Sendable {
    static func read(from defaults: UserDefaults, name: String) -> Self?
    func write(to defaults: UserDefaults, name: String)
}

extension Bool: SettingValue {
    static func read(from defaults: UserDefaults, name: String) -> Bool? {
        defaults.object(forKey: name) == nil ? nil : defaults.bool(forKey: name)
    }

    func write(to defaults: UserDefaults, name: String) { defaults.set(self, forKey: name) }
}

extension Int: SettingValue {
    static func read(from defaults: UserDefaults, name: String) -> Int? {
        defaults.object(forKey: name) == nil ? nil : defaults.integer(forKey: name)
    }

    func write(to defaults: UserDefaults, name: String) { defaults.set(self, forKey: name) }
}

extension Double: SettingValue {
    static func read(from defaults: UserDefaults, name: String) -> Double? {
        defaults.object(forKey: name) == nil ? nil : defaults.double(forKey: name)
    }

    func write(to defaults: UserDefaults, name: String) { defaults.set(self, forKey: name) }
}

extension String: SettingValue {
    static func read(from defaults: UserDefaults, name: String) -> String? {
        defaults.string(forKey: name)
    }

    func write(to defaults: UserDefaults, name: String) { defaults.set(self, forKey: name) }
}

extension SettingValue where Self: RawRepresentable, RawValue == String {
    static func read(from defaults: UserDefaults, name: String) -> Self? {
        defaults.string(forKey: name).flatMap(Self.init(rawValue:))
    }

    func write(to defaults: UserDefaults, name: String) { defaults.set(rawValue, forKey: name) }
}

protocol SettingName: Sendable {
    var name: String { get }
}

struct SettingKey<Value: SettingValue>: SettingName {
    let name: String
    let defaultValue: Value
    let normalise: @Sendable (Value) -> Value

    init(_ name: String, default defaultValue: Value, normalise: @escaping @Sendable (Value) -> Value = { $0 }) {
        self.name = name
        self.defaultValue = defaultValue
        self.normalise = normalise
    }
}

extension SettingKey where Value == String {
    static func nonEmpty(_ name: String, default defaultValue: String) -> SettingKey<String> {
        SettingKey(name, default: defaultValue) { $0.isEmpty ? defaultValue : $0 }
    }
}

extension SettingKey where Value == Double {
    static func clamped(_ name: String, default defaultValue: Double, to range: ClosedRange<Double>) -> SettingKey<Double> {
        SettingKey(name, default: defaultValue) { min(max($0, range.lowerBound), range.upperBound) }
    }
}

final class SettingsStore: Sendable {
    static let standard = SettingsStore(defaults: .standard)

    nonisolated(unsafe) let defaults: UserDefaults

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    subscript<Value: SettingValue>(key: SettingKey<Value>) -> Value {
        get { storedValue(key).map(key.normalise) ?? key.defaultValue }
        set { newValue.write(to: defaults, name: key.name) }
    }

    func storedValue<Value: SettingValue>(_ key: SettingKey<Value>) -> Value? {
        Value.read(from: defaults, name: key.name)
    }

    func isSet(_ key: some SettingName) -> Bool {
        defaults.object(forKey: key.name) != nil
    }

    func reset(_ key: some SettingName) {
        defaults.removeObject(forKey: key.name)
    }

    func observe(_ keys: [any SettingName], handler: @escaping @Sendable () -> Void) -> SettingsObservation {
        observe(keys, queue: nil, handler: handler)
    }

    func observeOnMain(_ keys: [any SettingName], handler: @escaping @MainActor @Sendable () -> Void) -> SettingsObservation {
        observe(keys, queue: .main) {
            MainActor.assumeIsolated { handler() }
        }
    }

    private func observe(_ keys: [any SettingName], queue: OperationQueue?, handler: @escaping @Sendable () -> Void) -> SettingsObservation {
        let names = keys.map(\.name)
        let lastSeen = OSAllocatedUnfairLock(initialState: fingerprint(of: names))
        let token = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: queue
        ) { [self] _ in
            let current = fingerprint(of: names)
            let changed = lastSeen.withLock { previous in
                defer { previous = current }
                return previous != current
            }
            if changed { handler() }
        }
        return SettingsObservation(token: token)
    }

    private func fingerprint(of names: [String]) -> [String] {
        names.map { name in defaults.object(forKey: name).map { String(describing: $0) } ?? "" }
    }
}

final class SettingsObservation {
    private let token: NSObjectProtocol

    init(token: NSObjectProtocol) {
        self.token = token
    }

    deinit {
        NotificationCenter.default.removeObserver(token)
    }
}

extension AppStorage {
    init(_ key: SettingKey<Value>) where Value == Bool {
        self.init(wrappedValue: key.defaultValue, key.name)
    }

    init(_ key: SettingKey<Value>) where Value == Int {
        self.init(wrappedValue: key.defaultValue, key.name)
    }

    init(_ key: SettingKey<Value>) where Value == Double {
        self.init(wrappedValue: key.defaultValue, key.name)
    }

    init(_ key: SettingKey<Value>) where Value == String {
        self.init(wrappedValue: key.defaultValue, key.name)
    }

    init(_ key: SettingKey<Value>) where Value: RawRepresentable & SettingValue, Value.RawValue == String {
        self.init(wrappedValue: key.defaultValue, key.name)
    }
}
