import BridgeCore
import Foundation

/// The words for how good the link is.
public struct LinkQuality: Equatable {
    public struct Row: Equatable {
        public let title: String
        public let value: String
    }

    public let rows: [Row]

    public init(_ status: BridgeStatus, route: Route?) {
        var rows: [Row] = []
        if let rtt = status.rtt { rows.append(Row(title: "Delay", value: "\(rtt) ms")) }
        rows.append(Row(title: "Loss", value: status.loss.map(Self.loss) ?? "Measuring…"))
        if let speed = status.speed { rows.append(Row(title: "Speed", value: Self.speed(speed))) }
        if let route {
            rows.append(Row(title: "Route", value: route == .direct ? "Direct" : "Relayed by Tailscale, may be slower"))
        }
        self.rows = rows
    }

    private static func loss(_ share: Double) -> String {
        if share == 0 { return "None" }
        return share < 0.001 ? "Under 0.1%" : String(format: "%.1f%%", share * 100)
    }

    /// Decks and rekordbox always chat a little, even when no track is loading.
    private static func speed(_ bytes: Int) -> String {
        if bytes < 20_000 { return "Idle" }
        return bytes < 1_000_000 ? "\(bytes / 1000) KB/s" : String(format: "%.1f MB/s", Double(bytes) / 1_000_000)
    }
}
