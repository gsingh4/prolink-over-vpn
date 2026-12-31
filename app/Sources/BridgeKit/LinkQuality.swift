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

    /// All there is to say about one computer, or a row for each of several.
    public init(_ links: [BridgeStatus.Link], names: [String: String], routes: [String: Route]) {
        rows = links.count == 1 ? Self.details(links[0], routes[links[0].ip]) : links.map { Self.row($0, names, routes) }
    }

    private static func details(_ link: BridgeStatus.Link, _ route: Route?) -> [Row] {
        var rows: [Row] = []
        if let route {
            rows.append(Row(title: "Route", value: route == .direct ? "Direct" : "Relayed by Tailscale, may be slower"))
        }
        if let speed = link.speed { rows.append(Row(title: "Speed", value: Self.speed(speed))) }
        if let rtt = link.rtt { rows.append(Row(title: "Delay", value: delay(rtt))) }
        rows.append(Row(title: "Loss", value: link.loss.map(loss) ?? "Measuring…"))
        return rows
    }

    private static func row(_ link: BridgeStatus.Link, _ names: [String: String], _ routes: [String: Route]) -> Row {
        let title = names[link.ip] ?? link.ip
        guard link.up else { return Row(title: title, value: "Not connected") }
        let route = routes[link.ip].map { $0 == .direct ? "direct" : "relayed" }
        return Row(title: title, value: [link.rtt.map(delay), link.loss.map(lossInSentence), route].compactMap { $0 }.joined(separator: ", "))
    }

    public static func delay(_ milliseconds: Int) -> String { "\(milliseconds) ms" }

    static func lossInSentence(_ share: Double) -> String { share == 0 ? "no loss" : "\(loss(share)) lost" }

    static func loss(_ share: Double) -> String {
        if share == 0 { return "None" }
        return share < 0.001 ? "Under 0.1%" : String(format: "%.1f%%", share * 100)
    }

    /// Decks and rekordbox always chat a little, even when no track is loading.
    public static func speed(_ bytes: Int) -> String {
        if bytes < 20_000 { return "Idle" }
        return bytes < 1_000_000 ? "\(bytes / 1000) KB/s" : String(format: "%.1f MB/s", Double(bytes) / 1_000_000)
    }
}
