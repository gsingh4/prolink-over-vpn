import BridgeCore
import BridgeKit
import SwiftUI

struct GeneralSettings: View {
    @ObservedObject var model: AppModel

    var body: some View {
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
                            Text(peer.online ? peer.name : "\(peer.name) (offline)").tag(String?.some(peer.id))
                        }
                    }
                    Picker(selection: $model.otherPeerID) {
                        Text("None").tag(String?.none)
                        ForEach(model.peers.filter { $0.id != model.peerID }) { peer in
                            Text(peer.online ? peer.name : "\(peer.name) (offline)").tag(String?.some(peer.id))
                        }
                    } label: {
                        Text("Second rekordbox computer")
                        Text("Experimental. Both can load tracks on the decks.")
                    }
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
        .formStyle(.grouped)
        .scrollDisabled(true)
        .frame(width: Size.settingsWidth)
        .fixedSize(horizontal: false, vertical: true)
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
        add("General", "gearshape", GeneralSettings(model: model))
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
    }

    /// Picks up changes made elsewhere, such as turning Tailscale on.
    func windowDidBecomeKey(_ notification: Notification) { model.refresh() }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func show() {
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}
