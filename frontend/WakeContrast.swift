import SwiftUI

/// Adaptive control and text colors. The ordinary panel leaves Apple's
/// native popover material intact; accessibility settings may add a backing.
struct WakeRGB: Equatable {
    let red: Double
    let green: Double
    let blue: Double

    init(_ red: Int, _ green: Int, _ blue: Int) {
        self.init(red: Double(red) / 255, green: Double(green) / 255, blue: Double(blue) / 255)
    }
    private init(red: Double, green: Double, blue: Double) {
        self.red = red; self.green = green; self.blue = blue
    }

    var color: Color { Color(.sRGB, red: red, green: green, blue: blue, opacity: 1) }
    var luminance: Double {
        func linear(_ v: Double) -> Double { v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
        return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
    }
    func mixed(over background: WakeRGB, opacity: Double) -> WakeRGB {
        WakeRGB(red: red * opacity + background.red * (1 - opacity),
                green: green * opacity + background.green * (1 - opacity),
                blue: blue * opacity + background.blue * (1 - opacity))
    }
    func contrast(with other: WakeRGB) -> Double {
        (max(luminance, other.luminance) + 0.05) / (min(luminance, other.luminance) + 0.05)
    }
}

struct WakeContrast {
    let dark: Bool
    let increased: Bool

    var panelRGB: WakeRGB { dark ? WakeRGB(25, 27, 31) : WakeRGB(245, 247, 250) }
    // The native NSPopover supplies the material in ordinary appearance.
    // A nearly opaque backing is reserved for accessibility contrast/transparency.
    var panelAlpha: Double { increased ? 0.97 : 0 }
    var primaryRGB: WakeRGB { dark ? WakeRGB(249, 250, 251) : WakeRGB(24, 28, 33) }
    var secondaryRGB: WakeRGB { dark ? WakeRGB(221, 226, 233) : WakeRGB(57, 62, 70) }
    var fieldRGB: WakeRGB { dark ? WakeRGB(69, 74, 84) : WakeRGB(243, 245, 248) }
    var borderRGB: WakeRGB { dark ? WakeRGB(194, 202, 214) : WakeRGB(94, 103, 118) }
    var trackRGB: WakeRGB { dark ? WakeRGB(182, 191, 205) : WakeRGB(91, 100, 114) }
    var warningRGB: WakeRGB { dark ? WakeRGB(255, 213, 155) : WakeRGB(133, 60, 0) }
    var successRGB: WakeRGB { dark ? WakeRGB(166, 245, 192) : WakeRGB(19, 96, 54) }

    var panelTint: Color { panelRGB.color.opacity(panelAlpha) }
    var primary: Color { primaryRGB.color }
    var secondary: Color { secondaryRGB.color }
    var surface: Color { fieldRGB.color.opacity(increased ? 1 : 0.90) }
    var boundary: Color { borderRGB.color }
    var track: Color { trackRGB.color }
    var warning: Color { warningRGB.color }
    var success: Color { successRGB.color }
    var separator: Color { borderRGB.color.opacity(0.65) }
}

enum WakeSliderMath {
    static let minimum = 0.0
    static let maximum = 95.0

    static func clampedStep(_ raw: Double) -> Double {
        min(maximum, max(minimum, raw.rounded()))
    }
    static func xOffset(for value: Double, width: CGFloat, thumb: CGFloat) -> CGFloat {
        let span = max(0, width - thumb)
        return span * CGFloat(clampedStep(value) / maximum)
    }
    static func value(for position: CGFloat, width: CGFloat, thumb: CGFloat) -> Double {
        let span = max(1, width - thumb)
        let fraction = min(1, max(0, (position - thumb / 2) / span))
        return clampedStep(Double(fraction) * maximum)
    }
}
