import Foundation
import IOKit.ps

// MARK: - On battery? (8.5)
//
// Pilot Mail checks Gmail less often when the Mac isn't plugged in, and less again in Low Power Mode:
// every 30 seconds on the charger, every minute on battery, every 2 minutes in Low Power Mode.

enum PowerState {
    /// Running on the battery (a MacBook not plugged in). Desktops always say no.
    static var onBattery: Bool {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() else { return false }
        return (type as String) == kIOPMBatteryPowerKey
    }

    /// Current battery charge fraction (0.0...1.0), or nil on desktops / when unavailable.
    static var batteryLevel: Double? {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return nil }
        for source in list {
            guard let desc = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
                  let cur = desc[kIOPSCurrentCapacityKey as String] as? Double,
                  let max = desc[kIOPSMaxCapacityKey as String] as? Double,
                  max > 0 else { continue }
            return cur / max
        }
        return nil
    }

    /// Low Power Mode is on (System Settings → Battery).
    static var lowPower: Bool { ProcessInfo.processInfo.isLowPowerModeEnabled }

    /// On battery with less than 20% charge remaining.
    static var isLowBattery: Bool {
        onBattery && (batteryLevel ?? 1.0) < 0.20
    }

    /// True when Pilot Mail should throttle background polling (Low Power Mode or < 20% battery).
    static var shouldThrottle: Bool { lowPower || isLowBattery }
}
