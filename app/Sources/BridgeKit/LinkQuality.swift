import BridgeCore
import Foundation

/// The words for how good the link is.
public struct LinkQuality: Equatable {
    public struct Row: Equatable {
        public let title: String
        public let value: String

        public init(title: String, value: String) {
            self.title = title
            self.value = value
        }
    }

    public let rows: [Row]

    /// How one computer is reached, or a row for each of several.
    public init(_ links: [BridgeStatus.Link], names: [String: String], routes: [String: Route]) {
        rows = links.count == 1 ? Self.details(routes[links[0].ip]) : links.map { Self.row($0, names, routes) }
    }

    /// The chart shows the rest.
    private static func details(_ route: Route?) -> [Row] {
        route.map { [Row(title: "Route", value: $0 == .direct ? "Direct" : "Relayed by Tailscale, may be slower")] } ?? []
    }

    private static func row(_ link: BridgeStatus.Link, _ names: [String: String], _ routes: [String: Route]) -> Row {
        let title = names[link.ip] ?? link.ip
        guard link.up else { return Row(title: title, value: "Not connected") }
        let route = routes[link.ip].map { $0 == .direct ? "direct" : "relayed" }
        return Row(title: title, value: [link.rtt.map(delay), link.loss.map(lossInSentence), route].compactMap { $0 }.joined(separator: ", "))
    }

    public static func delay(_ milliseconds: Int) -> String { "\(milliseconds) ms" }

    static func lossInSentence(_ share: Double) -> String { share == 0 ? "no loss" : "\(loss(share)) lost" }

    public static func loss(_ share: Double) -> String {
        if share == 0 { return "None" }
        return share < 0.001 ? "Under 0.1%" : String(format: "%.1f%%", share * 100)
    }

    /// Decks and rekordbox always chat a little, even when no track is loading.
    public static func speed(_ bytes: Int) -> String {
        if bytes < 20_000 { return "Idle" }
        return bytes < 1_000_000 ? "\(bytes / 1000) KB/s" : String(format: "%.1f MB/s", Double(bytes) / 1_000_000)
    }
}
