import AppKit
import BridgeCore
import BridgeKit
import SwiftUI
import UniformTypeIdentifiers

/// Fetches a playlist to this Mac before a set.
struct PrepareView: View {
    @ObservedObject var model: AppModel
    @State private var isRemoving = false
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: Space.medium) {
            if model.shownSettings?.role == .rekordbox {
                note("Prepare a playlist on the Mac that's wired to the decks.")
            } else if let playlist = model.bridge.playlist {
                let summary = PreparationSummary(playlist, readsAhead: model.preparesTracks, status: model.status)
                VStack(alignment: .leading, spacing: Space.tight) {
                    Text(summary.title).font(.statusTitle).monospacedDigit()
                    Text(summary.detail).font(.statusDetail).foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
                if let progress = summary.progress { ProgressView(value: progress).accessibilityLabel("Preparing") }
                if model.missingTracks.isEmpty {
                    Spacer(minLength: 0)
                } else {
                    Text("Not found")
                    ScrollView {
                        VStack(alignment: .leading, spacing: Space.small) {
                            ForEach(Array(model.missingTracks.enumerated()), id: \.offset) { Text($1).textSelection(.enabled) }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(Space.small)
                    }
                    .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: Space.small))
                }
            } else {
                note("Copy a playlist's tracks to this Mac before a set. They load faster, and can keep playing if the "
                    + "connection drops.\n\nIn rekordbox, export the playlist as an M3U8 file and send it to this Mac.")
            }
            if model.shownSettings?.role != .rekordbox {
                HStack {
                    Button("Remove Tracks…") { isRemoving = true }.disabled(model.status == nil || !model.preparesTracks)
                        .help("Connect with Load tracks ahead on to remove them. Only the bridge can open them.")
                    Spacer()
                    if model.bridge.playlist != nil { Button("Close Playlist") { model.bridge.prepare(nil) } }
                    Button("Choose Playlist…", action: choose)
                }
                .confirmationDialog("Remove all saved tracks from this Mac?", isPresented: $isRemoving) {
                    Button("Remove", role: .destructive) { model.bridge.removePreparedTracks() }
                } message: { Text("That includes tracks that were kept after loading. The originals stay on the rekordbox computer.") }
            }
        }
        .padding(Space.large)
        .frame(width: Size.settingsWidth, height: Size.prepareHeight)
        .alert("Couldn't open the playlist", isPresented: Binding(get: { problem != nil }, set: { _ in problem = nil })) {
        } message: { Text(problem ?? "") }
    }

    private func note(_ text: String) -> some View {
        Text(text).foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = ["m3u8", "m3u"].compactMap { UTType(filenameExtension: $0) }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { model.bridge.prepare(try Playlist(contentsOf: url)) } catch { problem = error.localizedDescription }
    }
}
