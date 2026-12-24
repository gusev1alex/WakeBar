import Foundation
import IOKit.ps

/// A read-only adapter for the Mac's internal battery. External UPS devices
/// are ignored; unavailable or invalid measurements are never guessed.
enum BatteryInfo {
    static func percentage(current: Int, maximum: Int) -> Int? {
        guard maximum > 0, current >= 0, current <= maximum else { return nil }
        return Int((100 * Double(current) / Double(maximum)).rounded())
    }

    static func currentPercentage() -> Int? {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef]
        else { return nil }
        for source in list {
            guard let description = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
                  description[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
                  let current = (description[kIOPSCurrentCapacityKey] as? NSNumber)?.intValue,
                  let maximum = (description[kIOPSMaxCapacityKey] as? NSNumber)?.intValue
            else { continue }
            if let result = percentage(current: current, maximum: maximum) { return result }
        }
        return nil
    }

    static func symbol(for percentage: Int?) -> String {
        switch percentage {
        case .some(0...5): return "battery.0percent"
        case .some(6...35): return "battery.25percent"
        case .some(36...65): return "battery.50percent"
        case .some(66...90): return "battery.75percent"
        case .some(91...100): return "battery.100percent"
        default: return "battery.75percent"
        }
    }
}

/// Preference remains local and only accepts the actual selectable steps.
enum WakeScale {
    static let options = [80, 90, 100, 110, 120]
    static let defaultsKey = "wakebar.uiScalePercent"
    static func validated(_ percent: Int) -> Int { options.contains(percent) ? percent : 100 }
    static func factor(_ percent: Int) -> CGFloat { CGFloat(validated(percent)) / 100 }
}
