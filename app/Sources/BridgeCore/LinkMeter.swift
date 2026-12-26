import Foundation

/// How well the tunnel is doing, over the last half minute.
///
/// Every frame has a number, so gaps show what got lost on the way here. What
/// got lost on the way out, only the other computer knows.
struct LinkMeter {
    static let window = 30
    /// With fewer frames, one lost frame would look like a bad link.
    static let enough = 100

    private struct Second {
        let time: Int
        var expected = 0, arrived = 0, sentBytes = 0, receivedBytes = 0
        var bytes: Int { max(sentBytes, receivedBytes) } // Tracks only go one way.
    }

    private var seconds: [Second] = []
    private var highest: UInt32?

    mutating func received(_ number: UInt32, bytes: Int, now: TimeInterval) {
        let index = second(at: now)
        seconds[index].receivedBytes += bytes
        let step = highest.map { Int(Int32(bitPattern: number &- $0)) } ?? 1
        if step > 0, step < 10000 {
            seconds[index].expected += step
            highest = number
        } else if step <= -1000 || step >= 10000 { // The other side restarted.
            for index in seconds.indices { (seconds[index].expected, seconds[index].arrived) = (0, 0) }
            seconds[index].expected = 1
            highest = number
        } // Otherwise it's only late, and already expected.
        seconds[index].arrived += 1
    }

    mutating func sent(bytes: Int, now: TimeInterval) { seconds[second(at: now)].sentBytes += bytes }

    /// The share of frames that got lost, or nil if it's too early to tell.
    func loss(now: TimeInterval) -> Double? {
        let recent = recent(Self.window, now: now), expected = recent.reduce(0) { $0 + $1.expected }
        guard expected >= Self.enough else { return nil }
        return max(0, 1 - Double(recent.reduce(0) { $0 + $1.arrived }) / Double(expected))
    }

    /// Bytes per second at the moment, in the busier direction.
    func speed(now: TimeInterval) -> Int { recent(5, now: now).reduce(0) { $0 + $1.bytes } / 5 }

    /// The most bytes in one second.
    func topSpeed(now: TimeInterval) -> Int { recent(Self.window, now: now).map(\.bytes).max() ?? 0 }

    /// Leaves out the current second, which isn't over yet.
    private func recent(_ count: Int, now: TimeInterval) -> [Second] {
        let this = Int(now)
        return seconds.filter { this - count ..< this ~= $0.time }
    }

    private mutating func second(at now: TimeInterval) -> Int {
        let time = Int(now)
        if seconds.last?.time != time {
            seconds.removeAll { $0.time < time - Self.window }
            seconds.append(Second(time: time))
        }
        return seconds.count - 1
    }
}
