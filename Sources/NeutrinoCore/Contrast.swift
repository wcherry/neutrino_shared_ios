import Foundation

/// A colour as numbers, for working out whether text in it can be read: WCAG's contrast ratio.
/// `NeutrinoUI` turns the brands' colours into ones that can.
public struct ContrastColor: Equatable, Sendable {

    public var red, green, blue: Double

    public init(red: Double, green: Double, blue: Double) {
        self.red = red
        self.green = green
        self.blue = blue
    }

    public static let white = ContrastColor(red: 1, green: 1, blue: 1)
    public static let black = ContrastColor(red: 0, green: 0, blue: 0)

    private var luminance: Double {
        func linear(_ v: Double) -> Double { v <= 0.03928 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
        return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
    }

    /// From 1 for the same colour to 21 for black on white. Text needs 4.5.
    public func contrast(with other: ContrastColor) -> Double {
        let (a, b) = (luminance, other.luminance)
        return (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }

    /// The nearest colour of the same hue that reaches `ratio` against `background`, which has to be
    /// `.white` or `.black`: darker for the one, lighter for the other.
    public func readable(on background: ContrastColor, ratio: Double = 5) -> ContrastColor {
        let end = background == .white ? ContrastColor.black : .white
        for step in 0...100 where mixed(with: end, Double(step) / 100).contrast(with: background) >= ratio {
            return mixed(with: end, Double(step) / 100)
        }
        return end
    }

    private func mixed(with other: ContrastColor, _ part: Double) -> ContrastColor {
        ContrastColor(red: red + (other.red - red) * part, green: green + (other.green - green) * part,
                      blue: blue + (other.blue - blue) * part)
    }
}
