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

    /// Low Power Mode is on (System Settings → Battery).
    static var lowPower: Bool { ProcessInfo.processInfo.isLowPowerModeEnabled }
}
