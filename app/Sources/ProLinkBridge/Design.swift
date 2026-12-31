import AppKit
import BridgeCore
import BridgeKit
import SwiftUI

/// Design tokens. Views use these instead of literal values; see
/// docs/design-system.md for how to choose between them.
enum Space {
    static let tight: CGFloat = 2
    static let small: CGFloat = 6
    static let medium: CGFloat = 12
    static let large: CGFloat = 20
    /// Makes the space between forms the same as between the sections of one.
    static let betweenForms: CGFloat = -30
}

enum Size {
    static let menuGlyph: CGFloat = 18
    static let statusGlyph: CGFloat = 36
    static let deviceIcon: CGFloat = 20
    static let menuWidth: CGFloat = 290
    /// Lines up with the text of standard menu items.
    static let menuInset: CGFloat = 14
    static let settingsWidth: CGFloat = 480
    static let activityHeight: CGFloat = 320
    static let setHeight: CGFloat = 400
    static let prepareHeight: CGFloat = 260
    /// Characters of a track's name in the menu, so a long one doesn't widen it.
    static let menuName = 38
    /// Computers in the menu before the rest move to a submenu.
    static let menuComputers = 6
    static let chartHeight: CGFloat = 48
    /// The strip under the chart where the link is poor.
    static let chartStrip: CGFloat = 6
    /// Room for the numbers on each side of the chart.
    static let chartScale: CGFloat = 52
    static let chartTip: CGFloat = 36
    static let computerListWidth: CGFloat = 320
    static let computerListHeight: CGFloat = 300
}

extension Font {
    static let statusTitle = Font.headline
    static let statusDetail = Font.callout
    static let log = Font.system(.caption, design: .monospaced)
    static let chart = Font.caption
}

extension Color {
    static let chartGrid = Color(nsColor: .separatorColor)
    static let chartDelay = Color(light: 0x4A90C2, dark: 0x8FC1E3)
    static let chartTip = Color(nsColor: .windowBackgroundColor) // Solid, or the lines show through.

    init(light: UInt32, dark: UInt32) {
        self.init(nsColor: NSColor(name: nil) { appearance in
            let hex = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255,
                           blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        })
    }
}

extension LinkHealth {
    /// Muted, because the chart is always there, and mostly green.
    var color: Color {
        switch self {
        case .good: return Color(light: 0x37816A, dark: 0x5FA088)
        case .fair: return Color(light: 0xB98B3A, dark: 0xD3B16C)
        case .poor: return Color(light: 0xA14A48, dark: 0xBF6B66)
        }
    }

    var stripHeight: CGFloat {
        switch self {
        case .good: return Size.chartStrip * 0.4
        case .fair: return Size.chartStrip * 0.7
        case .poor: return Size.chartStrip
        }
    }
}

extension Tone {
    /// System colours, so they adapt to dark mode and increased contrast.
    var color: Color {
        switch self {
        case .idle: return .secondary
        case .working: return .accentColor
        case .ready: return .green
        case .attention: return .orange
        }
    }

    /// Colour never carries the meaning alone; this is what VoiceOver says.
    var accessibilityName: String {
        switch self {
        case .idle: return "Off"
        case .working: return "In progress"
        case .ready: return "Linked"
        case .attention: return "Needs attention"
        }
    }
}

/// Two decks and the link between them, drawn in one colour for the menu bar.
/// Each tone has its own shape, so it reads without colour:
/// neither joined, one joined, both linked, or interrupted.
enum LinkGlyph {
    static func image(_ tone: Tone, size: CGFloat = Size.menuGlyph) -> NSImage {
        let image = NSImage(size: NSSize(width: size, height: size), flipped: false) { _ in
            NSGraphicsContext.current?.cgContext.scaleBy(x: size / 18, y: size / 18)
            NSColor.black.set()
            draw(tone)
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "ProLink Bridge: \(tone.accessibilityName)"
        return image
    }

    /// Drawn on an 18-point grid.
    static func draw(_ tone: Tone) {
        let left = NSPoint(x: 4, y: 9), right = NSPoint(x: 14, y: 9)
        switch tone {
        case .idle:
            ring(left, 3.1)
            ring(right, 3.1)
        case .working:
            disc(left)
            ring(right, 3.1)
        case .ready:
            disc(left)
            disc(right)
            NSBezierPath(rect: NSRect(x: 7, y: 8.2, width: 4, height: 1.6)).fill()
        case .attention:
            ring(NSPoint(x: 3.4, y: 9), 2.6)
            ring(NSPoint(x: 14.6, y: 9), 2.6)
            NSBezierPath(roundedRect: NSRect(x: 8.1, y: 7.4, width: 1.8, height: 7), xRadius: 0.9, yRadius: 0.9).fill()
            circle(NSPoint(x: 9, y: 4.7), 1.1).fill()
        }
    }

    /// A deck that has joined: a record with its centre hole.
    private static func disc(_ center: NSPoint) {
        let path = circle(center, 3.8)
        path.append(circle(center, 1.1))
        path.windingRule = .evenOdd
        path.fill()
    }

    /// A deck that hasn't.
    private static func ring(_ center: NSPoint, _ radius: CGFloat) {
        let path = circle(center, radius)
        path.lineWidth = 1.4
        path.stroke()
    }

    private static func circle(_ center: NSPoint, _ radius: CGFloat) -> NSBezierPath {
        NSBezierPath(ovalIn: NSRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
    }
}
