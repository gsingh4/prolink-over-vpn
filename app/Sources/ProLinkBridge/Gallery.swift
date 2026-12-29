import AppKit
import BridgeCore
import BridgeKit
import SwiftUI

/// Renders the design system and app icon to image files, from the same views
/// the app uses. Run by build.sh and for docs/design-system.md.
enum Gallery {
    static let deck = BridgeStatus.Device(name: "XDJ-XZ", ip: "10.77.83.129", kind: .deck)
    static let rekordbox = BridgeStatus.Device(name: "rekordbox", ip: "10.77.83.183", kind: .rekordbox)

    static let players = [
        BridgeStatus.Player(number: 1, track: 1, title: "Night Drive", artist: "Sample Artist", bpm: 126, isPlaying: true, isOnAir: true,
                            fetched: 1),
        BridgeStatus.Player(number: 2, track: 2, title: "Harbour Lights", artist: "Another Artist", bpm: 125.4, fetched: 0.62),
    ]
    static let history: [SetHistory.Entry] = {
        let names = ["First Artist – Opening", "Second Artist – Slow Build (Extended Mix)", "Third Artist – Low Tide",
                     "Another Artist – Morning Glass", "Sample Artist – Night Drive"]
        let start = DateComponents(calendar: .current, year: 2026, month: 12, day: 26, hour: 21, minute: 4).date!
        return names.enumerated().map { index, name in
            let started = start.addingTimeInterval(Double(index) * 327)
            return SetHistory.Entry(started: started, ended: started.addingTimeInterval(360), name: name)
        }
    }()

    /// Five minutes with three loads, a slowdown and a dropout.
    static let linkHistory: LinkHistory = {
        var now = DateComponents(calendar: .current, year: 2026, month: 12, day: 26, hour: 22, minute: 40).date!
        let history = LinkHistory { now }
        for second in 0 ..< 300 {
            now += 1
            let ripple = Double(second * 37 % 11) / 11
            let trouble = max(0, 1 - abs(Double(second) - 170) / 30)
            let loads = [20 ..< 55, 130 ..< 178, 235 ..< 265].contains { $0.contains(second) }
            let speed = loads ? (1_050_000 + ripple * 150_000) * (1 - 0.7 * trouble) : 9000
            history.update(BridgeStatus(links: [.init(ip: "100.64.0.1", up: !(178 ..< 190).contains(second), rtt: 34 + Int(ripple * 6 + trouble * 220),
                                                      loss: trouble * 0.045, speed: Int(speed))]))
        }
        return history
    }()

    static let playlist = Playlist(name: "Saturday", tracks: ["Opening", "Slow Build", "Low Tide", "Morning Glass"].enumerated().map {
        Playlist.Track(path: "/\($0 + 1)", name: "Sample Artist – \($1)")
    })

    private static let link = BridgeStatus.Link(ip: "100.64.0.1", up: true, rtt: 36, loss: 0, speed: 163_000)
    private static let off = BridgeStatus.Link(ip: "100.64.0.1", up: false)

    static let phases: [Phase] = [
        .needsSetup, .off, .starting,
        .running(BridgeStatus(waiting: true, problems: [.init(.noCable)])),
        .running(BridgeStatus(links: [off])),
        .running(BridgeStatus(links: [link], problems: [.init(.noDecks)])),
        .running(BridgeStatus(links: [link], devices: [deck], problems: [.init(.noRekordbox)])),
        .running(BridgeStatus(links: [link], devices: [deck, rekordbox])),
        .running(BridgeStatus(links: [.init(ip: "100.64.0.1", up: false, isBridgingGap: true)], players: players)),
        .running(BridgeStatus(links: [link], devices: [deck], problems: [.init(.oldAddress, name: "XDJ-XZ")])),
        .running(BridgeStatus(links: [link], problems: [.init(.version)])),
        .failed("The bridge didn't start. Try again."),
        .running(BridgeStatus(links: [link], devices: [deck, rekordbox], problems: [.init(.missingDrive, name: "Music SSD")])),
        .running(BridgeStatus(links: [link], devices: [deck, rekordbox], problems: [.init(.missingFile, name: "Night Drive.wav")])),
        .running(BridgeStatus(links: [link], devices: [deck, rekordbox], problems: [.init(.blocked, name: "Downloads")])),
    ]

    static func render(to folder: URL) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            try save(StatusGallery(), appearance, folder.appendingPathComponent("status-\(name).png"))
            let linked = Phase.running(BridgeStatus(links: [link], devices: [deck, rekordbox],
                                                    players: players,
                                                    preparation: .init(total: 4, ready: 2, missing: ["/3"])))
            let settings = SettingsWindow(model: sampleModel(linked)).window!
            try save(settings, appearance, folder.appendingPathComponent("settings-\(name).png"))
            let set = SettingsWindow(model: sampleModel(linked), tab: 1).window!
            try save(set, appearance, folder.appendingPathComponent("set-\(name).png"))
            let prepare = SettingsWindow(model: sampleModel(linked), tab: 2).window!
            try save(prepare, appearance, folder.appendingPathComponent("prepare-\(name).png"))
        }
    }

    private static func sampleModel(_ phase: Phase) -> AppModel {
        let defaults = UserDefaults(suiteName: "prolink-gallery")!
        defaults.removePersistentDomain(forName: "prolink-gallery")
        let model = AppModel(bridge: Bridge(phase: phase, routes: ["100.64.0.1": .direct]) { _, _ in }, defaults: defaults,
                             peers: [Peer(id: "studio", name: "studio-mac", ip: "100.64.0.1", online: true)],
                             ports: [EthernetPort(id: "en7", name: "USB LAN")],
                             history: SetHistory(file: nil, entries: history), linkHistory: linkHistory)
        model.bridge.prepare(playlist)
        model.role = .decks
        model.peerID = "studio"
        model.readsAhead = true
        return model
    }

    private static func save<Content: View>(_ content: Content, _ appearance: NSAppearance.Name, _ url: URL) throws {
        let view = NSHostingView(rootView: content.background(Color(nsColor: .windowBackgroundColor)))
        let window = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = view
        window.setContentSize(view.fittingSize)
        try save(window, appearance, url)
    }

    private static func save(_ window: NSWindow, _ appearance: NSAppearance.Name, _ url: URL) throws {
        window.appearance = NSAppearance(named: appearance)
        guard let content = window.contentView else { return }
        let view = content.superview ?? content // With the title bar, if there is one.
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        // Sharp even on a display that isn't Retina.
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(view.bounds.width) * 2, pixelsHigh: Int(view.bounds.height) * 2,
                                            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return }
        bitmap.size = view.bounds.size
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try bitmap.representation(using: .png, properties: [:])?.write(to: url)
    }

    static func renderIcon(to iconset: URL) throws {
        try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
        for points in [16, 32, 128, 256, 512] {
            for scale in [1, 2] {
                let pixels = points * scale
                let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
                                              bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                              colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
                drawIcon(size: CGFloat(pixels))
                NSGraphicsContext.restoreGraphicsState()
                let name = "icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"
                try bitmap.representation(using: .png, properties: [:])?.write(to: iconset.appendingPathComponent(name))
            }
        }
    }

    /// The linked glyph on a dark tile, inside the standard macOS icon margins.
    private static func drawIcon(size: CGFloat) {
        let tile = NSRect(x: 0, y: 0, width: size, height: size).insetBy(dx: size * 0.1, dy: size * 0.1)
        NSColor(white: 0.13, alpha: 1).set()
        NSBezierPath(roundedRect: tile, xRadius: tile.width * 0.225, yRadius: tile.width * 0.225).fill()
        let context = NSGraphicsContext.current!.cgContext
        let glyph = tile.width * 0.8
        context.translateBy(x: (size - glyph) / 2, y: (size - glyph) / 2)
        context.scaleBy(x: glyph / 18, y: glyph / 18)
        NSColor.white.set()
        LinkGlyph.draw(.ready)
    }
}

private struct StatusGallery: View {
    var body: some View {
        VStack(alignment: .leading, spacing: Space.large) {
            HStack(spacing: Space.large) {
                ForEach(Tone.allCases, id: \.self) { tone in
                    HStack(spacing: Space.small) {
                        StatusGlyph(tone: tone, size: Size.menuGlyph)
                        Text(tone.accessibilityName).font(.statusDetail)
                    }
                }
            }
            LazyVGrid(columns: [GridItem(.fixed(Size.menuWidth)), GridItem(.fixed(Size.menuWidth))],
                      alignment: .leading, spacing: Space.medium) {
                ForEach(Array(Gallery.phases.enumerated()), id: \.offset) { _, phase in
                    MenuHeader(summary: Summary(phase: phase, settings: BridgeSettings(role: .decks, names: ["100.64.0.1": "studio-mac"])))
                }
            }
        }
        .padding(Space.large)
    }
}
