import AppKit
import BridgeCore
import BridgeKit
import Combine
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let model: AppModel
    private let menu = NSMenu()
    private var statusItem: NSStatusItem!
    private var changes: AnyCancellable?
    private var shown: [AnyHashable] = []
    private lazy var settingsWindow = SettingsWindow(
        model: model, tallest: (NSScreen.screens.map(\.visibleFrame.height).min() ?? .infinity) - Size.settingsBar)

    init(model: AppModel) { self.model = model }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = Self.mainMenu(quit: #selector(quit))
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.menu = menu
        menu.delegate = self
        menu.autoenablesItems = false
        changes = model.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] in self?.update() }
        update()
        model.refresh()
        // Keeps the computers in the menu up to date, also while it's open.
        let timer = Timer(timeInterval: 15, repeats: true) { [weak self] _ in
            if self?.model.offersComputers == true { self?.model.refresh(retries: 0) }
        }
        timer.tolerance = 3
        RunLoop.main.add(timer, forMode: .common)
        if model.settings == nil { settingsWindow.show() }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        openSettings()
        return true
    }

    func menuWillOpen(_ menu: NSMenu) { model.refresh() }

    private func update() {
        let summary = model.summary
        statusItem.button?.image = LinkGlyph.image(summary.tone)
        statusItem.button?.appearsDisabled = summary.tone == .idle
        statusItem.button?.toolTip = "ProLink Bridge: \(summary.title)"
        rebuildMenu(model.menuSummary)
    }

    private func rebuildMenu(_ summary: Summary) {
        // Status arrives every second. Replacing the items of an open menu
        // drops the highlight, so only do it when something visible changed.
        // The tempo changes all the time, so the menu leaves it out.
        let players = model.players.map { ["\($0.number)  \($0.name)", $0.symbol] }
        let computers = model.computersToConnect
        let visible: [AnyHashable] = [summary.title, summary.detail, model.phase.isActive, model.devices, players,
                                      model.offersComputers, computers.map { $0.map { [$0.id, $0.name] } }, model.noComputersReason]
        guard visible != shown else { return }
        shown = visible

        let header = NSMenuItem()
        let view = NSHostingView(rootView: MenuHeader(summary: summary))
        view.frame.size = view.fittingSize
        header.view = view

        var items = [header, .separator()]
        if !model.devices.isEmpty {
            items += model.devices.map { device in
                let item = NSMenuItem(title: device.name, action: nil, keyEquivalent: "")
                item.image = NSImage(systemSymbolName: device.kind.symbol, accessibilityDescription: nil)
                item.isEnabled = false
                return item
            }
            items.append(.separator())
        }
        if !players.isEmpty {
            items += players.map { player in
                let name = player[0].count > Size.menuName ? player[0].prefix(Size.menuName) + "…" : player[0]
                let item = NSMenuItem(title: String(name), action: nil, keyEquivalent: "")
                item.image = NSImage(systemSymbolName: player[1], accessibilityDescription: nil)
                item.isEnabled = false
                return item
            }
            items.append(.separator())
        }
        switch model.phase {
        case .needsSetup: break
        case .starting: items.append(item("Cancel", #selector(disconnect)))
        case .running: items.append(item("Disconnect", #selector(disconnect)))
        case .off, .failed: if !model.offersComputers { items.append(item("Connect", #selector(connect))) }
        }
        if model.offersComputers { items += computerItems(computers) + [.separator()] }
        items.append(item("Settings…", #selector(openSettings), ","))
        items.append(.separator())
        items.append(item("Quit ProLink Bridge", #selector(quit), "q"))
        menu.items = items
    }

    /// Each computer is its own Connect. Those that don't fit are in a submenu.
    private func computerItems(_ computers: [[Peer]]) -> [NSMenuItem] {
        func label(_ title: String) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.isEnabled = false
            return item
        }
        let header: NSMenuItem
        if #available(macOS 14, *) { header = .sectionHeader(title: "Connect to") } else { header = label("Connect to") }
        guard !computers.isEmpty else { return [header, label(model.noComputersReason)] }
        var items = computers.map { peers in
            let item = item(ListFormatter.localizedString(byJoining: peers.map(\.name)), #selector(connectTo))
            item.image = NSImage(systemSymbolName: "desktopcomputer", accessibilityDescription: nil)
            item.representedObject = peers.map(\.id)
            return item
        }
        if items.count > Size.menuComputers {
            let more = NSMenuItem(title: "More Computers", action: nil, keyEquivalent: "")
            more.submenu = NSMenu()
            more.submenu?.items = Array(items[Size.menuComputers...])
            items = items[..<Size.menuComputers] + [more]
        }
        return [header] + items
    }

    private func item(_ title: String, _ action: Selector, _ key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        return item
    }

    @objc private func connect() { model.connect() }

    @objc private func connectTo(_ item: NSMenuItem) {
        if let ids = item.representedObject as? [String] { model.connect(to: ids) }
    }

    @objc private func disconnect() { model.disconnect() }

    @objc private func openSettings() { settingsWindow.show() }

    @objc private func quit() { NSApp.terminate(nil) }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard case .running(let status) = model.phase, status.up else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "Quit and disconnect?"
        alert.informativeText = "Your decks will lose rekordbox, and tracks that are playing may stop."
        alert.addButton(withTitle: "Quit")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertFirstButtonReturn ? .terminateNow : .terminateCancel
    }

    func applicationWillTerminate(_ notification: Notification) { model.disconnect() }

    /// Never visible, but it gives the settings window its usual shortcuts.
    private static func mainMenu(quit: Selector) -> NSMenu {
        let main = NSMenu()
        func add(_ title: String, _ items: [(String, Selector, String)]) {
            let menu = NSMenu(title: title)
            items.forEach { menu.addItem(withTitle: $0.0, action: $0.1, keyEquivalent: $0.2) }
            let item = NSMenuItem()
            item.submenu = menu
            main.addItem(item)
        }
        add("ProLink Bridge", [("Quit ProLink Bridge", quit, "q")])
        add("Edit", [("Copy", #selector(NSText.copy(_:)), "c"), ("Select All", #selector(NSText.selectAll(_:)), "a")])
        add("Window", [("Close", #selector(NSWindow.performClose(_:)), "w")])
        return main
    }
}
