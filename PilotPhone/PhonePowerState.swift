import Foundation
import UIKit

/// Battery and Low Power Mode awareness on iOS, mirroring macOS `PowerState`.
@MainActor
enum PhonePowerState {
    static var lowPower: Bool {
        ProcessInfo.processInfo.isLowPowerModeEnabled
    }

    /// Current battery level (0.0...1.0), or nil if unavailable (e.g. Simulator).
    static var batteryLevel: Float? {
        let device = UIDevice.current
        if !device.isBatteryMonitoringEnabled { device.isBatteryMonitoringEnabled = true }
        let level = device.batteryLevel
        return level >= 0 ? level : nil
    }

    static var isUnplugged: Bool {
        let device = UIDevice.current
        if !device.isBatteryMonitoringEnabled { device.isBatteryMonitoringEnabled = true }
        return device.batteryState == .unplugged
    }

    static var isLowBattery: Bool {
        isUnplugged && (batteryLevel ?? 1.0) < 0.20
    }

    /// True when Low Power Mode is active or the device is unplugged below 20% battery.
    static var shouldThrottle: Bool {
        lowPower || isLowBattery
    }

    /// Foreground inbox polling interval: 5 minutes when throttled, 2 minutes normally.
    static var pollIntervalSeconds: Int {
        shouldThrottle ? 300 : 120
    }
}
