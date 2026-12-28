import SwiftUI

enum ChartPalette {
    struct RGB: Equatable {
        var red: Double
        var green: Double
        var blue: Double

        var color: Color { Color(red: red, green: green, blue: blue) }
        var cgColor: CGColor { CGColor(red: red, green: green, blue: blue, alpha: 1) }

        var relativeLuminance: Double {
            func linear(_ c: Double) -> Double {
                c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
        }

        func rotatingHue(by turns: Double) -> RGB {
            guard turns != 0 else { return self }
            let angle = turns * 2 * .pi
            let (c, s) = (cos(angle), sin(angle))
            let (a, b) = ((1 - c) / 3, s / 3.0.squareRoot())
            func clamp(_ value: Double) -> Double { min(max(value, 0), 1) }
            return RGB(
                red: clamp(red * (c + a) + green * (a - b) + blue * (a + b)),
                green: clamp(red * (a + b) + green * (c + a) + blue * (a - b)),
                blue: clamp(red * (a - b) + green * (a + b) + blue * (c + a))
            )
        }
    }

    private static let branches: [UInt32] = [
        0x4385EB, 0x20B79D, 0xA47AE8, 0xFDA551, 0xEE698E, 0x8AC54C, 0x38B5D8, 0xF0C341
    ]

    static func branch(_ index: Int, hueShift: Double = 0, mix: Double, dark: Bool) -> RGB {
        shade(branches[index % branches.count], hueShift: hueShift, mix: mix, dark: dark)
    }

    static func shade(_ rgb: UInt32, hueShift: Double = 0, mix: Double, dark: Bool) -> RGB {
        func component(_ shift: Int) -> Double { Double((rgb >> shift) & 0xFF) / 255 }
        func shaded(_ value: Double) -> Double {
            dark ? value * (1 - mix) * 0.78 + 0.025 : value * (1 - mix) + mix
        }
        let base = RGB(red: component(16), green: component(8), blue: component(0)).rotatingHue(by: hueShift)
        let fill = RGB(red: shaded(base.red), green: shaded(base.green), blue: shaded(base.blue))
        let scale = dark ? min(1, sqrt(0.15 / fill.relativeLuminance)) : 1
        return RGB(red: fill.red * scale, green: fill.green * scale, blue: fill.blue * scale)
    }

    static func freeSpace(dark: Bool) -> RGB {
        let level = dark ? 0.19 : 0.91
        return RGB(red: level, green: level, blue: level)
    }

    static func ring(branch index: Int, hueShift: Double = 0, depth: Int, dark: Bool) -> RGB {
        branch(index, hueShift: hueShift, mix: 0.12 + Double(depth - 1) * 0.12, dark: dark)
    }
}
