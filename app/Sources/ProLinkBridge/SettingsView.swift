import BridgeCore
import BridgeKit
import SwiftUI

struct GeneralSettings: View {
    @ObservedObject var model: AppModel
    /// Called with its new height.
    var onResize: (CGFloat) -> Void = { _ in }

    /// Separate forms, because one with something as tall as the chart in it squeezes its other rows.
    var body: some View {
        VStack(spacing: Space.betweenForms) {
            status.settingsForm().padding(.bottom, Space.medium) // Or the next form covers part of the button.
            LinkHistoryView(history: model.linkHistory, names: model.computerNames, isLive: model.status != nil)
            choices.settingsForm()
        }
        .frame(width: Size.settingsWidth)
        .background(GeometryReader { space in
            Color.clear.onChange(of: space.size.height, perform: onResize)
        })
        // Until the window follows, it would be centred, and jump.
        .frame(minHeight: 0, maxHeight: .infinity, alignment: .top)
    }

    private var status: some View {
        Form {
            Section {
                StatusSummary(summary: model.summary)
                DeviceList(devices: model.devices)
                if let link = model.link { LinkDetails(link: link) }
            } footer: {
                HStack {
                    if model.needsReconnect {
                        Text("Reconnect to use your changes.").foregroundStyle(.secondary)
                    }
                    Spacer()
                    ConnectButton(model: model)
                }
            }
        }
    }

    private var choices: some View {
        Form {
            Section {
                Picker("This Mac", selection: $model.role) {
                    if model.role == nil { Text("Choose…").tag(Role?.none) }
                    Text("Is wired to the decks").tag(Role?.some(.decks))
                    Text("Runs rekordbox").tag(Role?.some(.rekordbox))
                }
                if model.role == .decks {
                    Picker("rekordbox computer", selection: $model.peerID) {
                        if model.peer == nil { Text("Choose…").tag(model.peerID) }
                        ForEach(model.peers) { peer in
                            Text(peer.label).tag(String?.some(peer.id))
                        }
                    }
                    Picker(selection: $model.otherPeerID) {
                        Text("None").tag(String?.none)
                        ForEach(model.peers.filter { $0.id != model.peerID }) { peer in
                            Text(peer.label).tag(String?.some(peer.id))
                        }
                    } label: {
                        Text("Second rekordbox computer")
                        Text("Experimental. Both can load tracks on the decks.")
                    }
                    MenuComputersRow(model: model)
                    Picker("Ethernet port", selection: $model.port) {
                        Text("Automatic").tag(String?.none)
                        ForEach(model.ports) { port in
                            Text(port.name).tag(String?.some(port.id))
                        }
                        if let port = model.port, !model.ports.contains(where: { $0.id == port }) {
                            Text("\(port) (unplugged)").tag(String?.some(port))
                        }
                    }
                }
            } footer: {
                if model.tailscaleIsOff {
                    Text("Tailscale is off. Open it and connect.").foregroundStyle(.secondary)
                }
            }

            if model.role == .decks {
                Section {
                    Toggle(isOn: $model.readsAhead) {
                        Text("Load tracks ahead")
                        Text("Experimental. Turn this off if tracks don't load.")
                    }
                }
            }

            Section {
                Toggle(isOn: Binding(get: { model.helperState != .missing }, set: { model.setHelper(installed: $0) })) {
                    Text("Connect without a password")
                    Text("Only this app can use this. macOS asks once more after an update.")
                }
                .disabled(model.phase.isActive || model.isChangingHelper)
                Toggle("Open at login", isOn: Binding(get: { model.opensAtLogin }, set: { model.opensAtLogin = $0 }))
            } footer: {
                if let error = model.helperError ?? model.loginItemError { Text(error).foregroundStyle(.secondary) }
            }
        }
    }
}

extension View {
    /// A form that is as tall as what's in it.
    func settingsForm() -> some View {
        formStyle(.grouped)
            .scrollDisabled(true)
            .scrollContentBackground(.hidden) // The space around one form covers the next.
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// Which computers the menu lists, for when there are many.
private struct MenuComputersRow: View {
    @ObservedObject var model: AppModel
    @State private var isChoosing = false

    var body: some View {
        let shown = model.peers.filter(model.showsInMenu).count
        LabeledContent("Computers in the menu") {
            Button(shown == model.peers.count ? "All…" : "\(shown) of \(model.peers.count)…") { isChoosing = true }
                .disabled(model.peers.isEmpty)
                .popover(isPresented: $isChoosing, arrowEdge: .bottom) { MenuComputersList(model: model) }
        }
    }
}

struct MenuComputersList: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: Space.medium) {
            Text("Show in menu").font(.statusTitle)
            VStack(alignment: .leading, spacing: Space.small) {
                Toggle("All computers", sources: model.peers.map(shows), isOn: \.self) // Shows a dash if only some are on.
                ViewThatFits(in: .vertical) {
                    toggles
                    ScrollView { toggles }
                }
                .frame(maxHeight: Size.computerListHeight)
                .padding(.leading, Space.large)
            }
            .toggleStyle(.checkbox)
            Text("Only online computers appear. New ones are added automatically.")
                .font(.statusDetail)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        // The settings row it opens from aligns its text right and makes it grey.
        .multilineTextAlignment(.leading)
        .foregroundStyle(.primary)
        .padding(Space.large)
        .frame(width: Size.computerListWidth, alignment: .leading)
    }

    private func shows(_ peer: Peer) -> Binding<Bool> {
        Binding(get: { model.showsInMenu(peer) }, set: { model.setShowsInMenu($0, peer) })
    }

    private var toggles: some View {
        VStack(alignment: .leading, spacing: Space.small) {
            ForEach(model.peers) { peer in
                Toggle(isOn: shows(peer)) {
                    Text(peer.label).lineLimit(1).truncationMode(.middle) // Keeps "(offline)" in view.
                }
                .help(peer.label)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The one main action: Connect, Cancel or Disconnect.
struct ConnectButton: View {
    @ObservedObject var model: AppModel

    var body: some View {
        if model.phase.isActive {
            Button(model.phase == .starting ? "Cancel" : "Disconnect") { model.disconnect() }
        } else {
            Button("Connect") { model.connect() }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(model.settings == nil)
        }
    }
}

/// What the bridge has been doing, for when something needs working out.
struct ActivityView: View {
    @ObservedObject var bridge: Bridge

    private var text: String { bridge.log.map { "\($0.time)  \($0.text)" }.joined(separator: "\n") }

    var body: some View {
        VStack(alignment: .trailing, spacing: Space.medium) {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading) {
                        Text(text.isEmpty ? "Nothing yet. Connect to see what the bridge is doing." : text)
                            .font(.log)
                            .foregroundStyle(text.isEmpty ? .secondary : .primary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Color.clear.frame(height: 1).id("end")
                    }
                    .padding(Space.small)
                }
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: Space.small))
                .onChange(of: bridge.log.last?.id) { _ in proxy.scrollTo("end") }
                .onAppear { proxy.scrollTo("end") }
            }
            Button("Copy All") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            }
            .disabled(text.isEmpty)
        }
        .padding(Space.large)
        .frame(width: Size.settingsWidth, height: Size.activityHeight)
    }
}

/// Fits the window to its tab at once. By itself it waits for the next change.
private final class WindowFitter {
    weak var window: NSWindow?
    weak var tab: NSViewController?

    func fit(_ height: CGFloat) {
        DispatchQueue.main.async { [self] in // It's still laying itself out.
            guard let window, let tab, tab.view.window === window else { return } // Or another tab is open.
            let growth = height - tab.view.frame.height
            guard growth != 0 else { return }
            var frame = window.frame
            frame.size.height += growth
            frame.origin.y -= growth // Keeps the top in place, unless the bottom would leave the screen.
            if let screen = window.screen?.visibleFrame { frame.origin.y = max(frame.origin.y, min(screen.minY, screen.maxY - frame.height)) }
            window.setFrame(frame, display: true)
        }
    }
}

final class SettingsWindow: NSWindowController, NSWindowDelegate {
    private let model: AppModel

    init(model: AppModel, tab: Int = 0) {
        self.model = model
        let tabs = NSTabViewController()
        tabs.tabStyle = .toolbar
        func add<Content: View>(_ title: String, _ symbol: String, _ content: Content) {
            let controller = NSHostingController(rootView: content)
            controller.sizingOptions = .preferredContentSize
            controller.title = title
            let item = NSTabViewItem(viewController: controller)
            item.label = title
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            tabs.addTabViewItem(item)
        }
        let fitter = WindowFitter()
        add("General", "gearshape", GeneralSettings(model: model, onResize: fitter.fit))
        add("Set", "music.note.list", SetView(model: model, history: model.history))
        add("Prepare", "square.and.arrow.down", PrepareView(model: model))
        add("Activity", "list.bullet.rectangle", ActivityView(bridge: model.bridge))
        tabs.selectedTabViewItemIndex = tab
        let window = NSWindow(contentViewController: tabs)
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.toolbarStyle = .preference
        window.isReleasedWhenClosed = false
        window.center()
        super.init(window: window)
        window.delegate = self
        fitter.window = window
        fitter.tab = tabs.tabViewItems[0].viewController
    }

    /// Picks up changes made elsewhere, such as turning Tailscale on.
    func windowDidBecomeKey(_ notification: Notification) { model.refresh() }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func show() {
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}
