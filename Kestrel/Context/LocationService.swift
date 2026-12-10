import CoreLocation
import Foundation
import UIKit

struct LocationSnapshot {
    enum Fix {
        case notDetermined
        case denied
        case searching
        case fix
    }

    var fix: Fix = .notDetermined
    var latitude = 0.0
    var longitude = 0.0
    /// Meters, nil if unknown.
    var horizontalAccuracy: Double?
    /// Meters per second, nil when the speed is invalid (negative) or stale.
    var speedMps: Double?
    /// Degrees clockwise from north of travel direction, nil when invalid.
    var course: Double?
    /// Compass heading in degrees (true north when available, else magnetic).
    var heading: Double?
    var headingIsTrue = false
    var timestamp: Date?
}

/// When-in-use location + compass. Create and use on the main thread.
final class LocationService: NSObject, CLLocationManagerDelegate {
    /// Called on the main thread whenever anything in the snapshot changes.
    var onChange: ((LocationSnapshot) -> Void)?

    private let manager = CLLocationManager()
    private var snapshot = LocationSnapshot()

    private let lock = NSLock()
    private var speedValue: Double?
    private var speedTime: Date?

    /// Ego speed in m/s from the latest GPS fix. Thread-safe. Nil if no valid or recent (<5 s) speed.
    var egoSpeedMps: Double? {
        lock.lock()
        defer { lock.unlock() }
        guard let speed = speedValue, let time = speedTime, Date().timeIntervalSince(time) < 5 else { return nil }
        return speed
    }

    func start() {
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        manager.distanceFilter = kCLDistanceFilterNone
        manager.activityType = .automotiveNavigation
        manager.pausesLocationUpdatesAutomatically = false
        manager.headingFilter = 2
        observeOrientation()
        updateAuthorization(manager.authorizationStatus)
    }

    private var orientationObserver: NSObjectProtocol?

    /// Keeps the compass correct in portrait and both landscapes. Core Location needs the device orientation.
    private func observeOrientation() {
        let device = UIDevice.current
        device.beginGeneratingDeviceOrientationNotifications()
        applyOrientation(device.orientation)
        orientationObserver = NotificationCenter.default.addObserver(
            forName: UIDevice.orientationDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.applyOrientation(UIDevice.current.orientation)
        }
    }

    private func applyOrientation(_ orientation: UIDeviceOrientation) {
        let mapped: CLDeviceOrientation
        switch orientation {
        case .portrait: mapped = .portrait
        case .landscapeLeft: mapped = .landscapeLeft
        case .landscapeRight: mapped = .landscapeRight
        default: return
        }
        if manager.headingOrientation != mapped { manager.headingOrientation = mapped }
    }

    private func updateAuthorization(_ status: CLAuthorizationStatus) {
        switch status {
        case .notDetermined:
            snapshot.fix = .notDetermined
            manager.requestWhenInUseAuthorization()
        case .denied, .restricted:
            snapshot.fix = .denied
        default:
            if snapshot.fix == .notDetermined || snapshot.fix == .denied { snapshot.fix = .searching }
            manager.startUpdatingLocation()
            if CLLocationManager.headingAvailable() { manager.startUpdatingHeading() }
        }
        onChange?(snapshot)
    }

    // MARK: CLLocationManagerDelegate

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        updateAuthorization(manager.authorizationStatus)
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let location = locations.last else { return }
        let valid = location.horizontalAccuracy >= 0
        snapshot.fix = valid ? .fix : .searching
        if valid {
            snapshot.latitude = location.coordinate.latitude
            snapshot.longitude = location.coordinate.longitude
            snapshot.horizontalAccuracy = location.horizontalAccuracy
            snapshot.timestamp = location.timestamp
        }
        snapshot.speedMps = location.speed >= 0 ? location.speed : nil
        snapshot.course = location.course >= 0 ? location.course : nil

        lock.lock()
        speedValue = snapshot.speedMps
        speedTime = location.timestamp
        lock.unlock()

        onChange?(snapshot)
    }

    func locationManager(_ manager: CLLocationManager, didUpdateHeading newHeading: CLHeading) {
        guard newHeading.headingAccuracy >= 0 else { return }
        if newHeading.trueHeading >= 0 {
            snapshot.heading = newHeading.trueHeading
            snapshot.headingIsTrue = true
        } else {
            snapshot.heading = newHeading.magneticHeading
            snapshot.headingIsTrue = false
        }
        onChange?(snapshot)
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        if let clError = error as? CLError, clError.code == .denied {
            snapshot.fix = .denied
            onChange?(snapshot)
        }
    }
}
