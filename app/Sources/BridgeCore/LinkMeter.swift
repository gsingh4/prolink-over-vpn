import Foundation

/// How well the tunnel is doing, over the last half minute. For loss that can
/// be longer, because without a track loading, little is sent.
///
/// Every frame has a number, so gaps show what got lost on the way here. What
/// got lost on the way out, only the other computer knows.
struct LinkMeter {
    static let window = 30, longest = 120
    /// With fewer frames, one lost frame would look like a bad link.
    static let enough = 100
    /// How many numbers a frame can be late.
    private static let latest = 1000

    private struct Second {
        let time: Int
        var expected = 0, arrived = 0, sentBytes = 0, receivedBytes = 0
        var bytes: Int { max(sentBytes, receivedBytes) } // Tracks only go one way.
    }

    private var seconds: [Second] = []
    /// The first and the highest number from this run of the other side.
    private var numbers: (first: UInt32, highest: UInt32)?
    /// The latest numbers that arrived, to notice what comes twice.
    private var seen: Set<UInt32> = []

    mutating func received(_ number: UInt32, bytes: Int, now: TimeInterval) {
        let index = second(at: now)
        seconds[index].receivedBytes += bytes
        if let highest = numbers?.highest, Self.isRestart(number, after: highest) { forgetNumbers() }
        guard let known = numbers else {
            numbers = (number, number)
            seen = [number]
            seconds[index].expected += 1
            seconds[index].arrived += 1
            return
        }
        let step = Self.steps(from: known.highest, to: number)
        if step > 0 { // However many are missing in between, they got lost.
            seconds[index].expected += step
            numbers!.highest = number
        } else if Self.steps(from: known.first, to: number) < 0 { // Late, and never expected.
            return
        }
        guard seen.insert(number).inserted else { return } // It came twice.
        seconds[index].arrived += 1
        if seen.count > 2 * Self.latest { seen = seen.filter { Self.steps(from: $0, to: numbers!.highest) < Self.latest } }
    }

    /// The other side counts from 1 each time it starts. Frames can also be
    /// late, but not by that much. If it had only just started before, the
    /// numbers look like repeats until they catch up.
    private static func isRestart(_ number: UInt32, after highest: UInt32) -> Bool {
        let step = steps(from: highest, to: number)
        return step <= -latest || step <= -100 && number < 100
    }

    private static func steps(from: UInt32, to: UInt32) -> Int { Int(Int32(bitPattern: to &- from)) }

    /// Call when the link comes up, as the other side may have started again.
    mutating func forgetNumbers() {
        for index in seconds.indices { (seconds[index].expected, seconds[index].arrived) = (0, 0) }
        (numbers, seen) = (nil, [])
    }

    mutating func sent(bytes: Int, now: TimeInterval) { seconds[second(at: now)].sentBytes += bytes }

    /// The share of frames that got lost, or nil if it's too early to tell.
    func loss(now: TimeInterval) -> Double? {
        var expected = 0, arrived = 0
        for second in recent(Self.longest, now: now).reversed() {
            if second.time < Int(now) - Self.window, expected >= Self.enough { break }
            expected += second.expected
            arrived += second.arrived
        }
        guard expected >= Self.enough else { return nil }
        return max(0, 1 - Double(arrived) / Double(expected))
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
            seconds.removeAll { $0.time < time - Self.longest }
            seconds.append(Second(time: time))
        }
        return seconds.count - 1
    }
}
