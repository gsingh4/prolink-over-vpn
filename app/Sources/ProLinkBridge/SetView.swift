import AppKit
import BridgeCore
import BridgeKit
import SwiftUI

extension BridgeStatus.Player {
    var symbol: String { isPlaying ? "play.fill" : "pause.fill" }
    var tempo: String { bpm.map { String(format: "%.1f BPM", $0) } ?? "" }
}

/// What a player has loaded.
struct PlayerRow: View {
    let player: BridgeStatus.Player

    var body: some View {
        HStack(spacing: Space.small) {
            Image(systemName: player.symbol)
                .foregroundStyle(player.isPlaying ? .primary : .secondary)
                .frame(width: Size.deviceIcon)
            Text("\(player.number)").foregroundStyle(.secondary).monospacedDigit()
            Text(player.name).lineLimit(1).truncationMode(.tail)
            Spacer(minLength: Space.medium)
            Group {
                if let fetched = player.fetchedText { Text(fetched) }
                Text(player.tempo)
            }
            .foregroundStyle(.secondary).monospacedDigit().fixedSize()
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Player \(player.number), \(player.isPlaying ? "playing" : "paused"), \(player.name), "
            + (player.fetchedText.map { "\($0), " } ?? "") + player.tempo)
    }
}

/// What is playing, and what was.
struct SetView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var history: SetHistory
    @State private var chosen: UUID?
    @State private var isDeleting = false
    @State private var problem: String?

    private var set: SetHistory.DJSet? {
        let sets = history.sets
        return sets.first { $0.id == chosen } ?? sets.first
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.medium) {
            if !model.players.isEmpty {
                VStack(spacing: Space.small) { ForEach(model.players, id: \.number, content: PlayerRow.init) }
                Divider()
            }
            if let set {
                Picker("Set", selection: Binding(get: { set.id }, set: { chosen = $0 })) {
                    ForEach(history.sets) { Text(Self.title($0)).tag($0.id) }
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: Space.small) {
                        ForEach(set.entries) { entry in
                            HStack(alignment: .firstTextBaseline, spacing: Space.medium) {
                                Text(set.offset(entry)).foregroundStyle(.secondary).monospacedDigit()
                                Text(entry.name).textSelection(.enabled)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(Space.small)
                }
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: Space.small))
                HStack {
                    Button("Delete…") { isDeleting = true }
                    Spacer()
                    Button("Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(set.tracklist, forType: .string)
                    }
                    Button("Export…") { export(set) }
                }
                .confirmationDialog("Delete this tracklist?", isPresented: $isDeleting) {
                    Button("Delete", role: .destructive) { history.remove(set) }
                } message: { Text("You can't undo this.") }
            } else {
                Text("Tracks appear here once they've played for half a minute.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if let problem = history.problem {
                Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(Space.large)
        .frame(width: Size.settingsWidth, height: Size.setHeight)
        .alert("Couldn't save the tracklist", isPresented: Binding(get: { problem != nil }, set: { _ in problem = nil })) {
        } message: { Text(problem ?? "") }
    }

    private static func title(_ set: SetHistory.DJSet) -> String {
        "\(set.started.formatted(date: .abbreviated, time: .shortened)), \(set.entries.count) track\(set.entries.count == 1 ? "" : "s")"
    }

    private func export(_ set: SetHistory.DJSet) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.plainText]
        panel.nameFieldStringValue = "Set \(set.started.formatted(Date.ISO8601FormatStyle(timeZone: .current).year().month().day())).txt"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try set.tracklist.write(to: url, atomically: true, encoding: .utf8) } catch { problem = error.localizedDescription }
    }
}
