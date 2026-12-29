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
    /// How many numbers a frame can be late, and still count.
    private static let latest = 1000
    /// The other side starts from a random number, so a jump this large, in
    /// either direction, means that it started again. Nobody loses this many.
    private static let jump = 1_000_000
    /// Older copies of the bridge start from 1. So this many different old numbers,
    /// with nothing new in between, mean the same.
    private static let restart = 30

    private struct Second {
        let time: Int
        /// How many numbers were first expected in it, and how many of those arrived by now.
        var expected = 0, arrived = 0
        /// The last of them. They have no gaps.
        var highest: UInt32 = 0
        var sentBytes = 0, receivedBytes = 0
        var bytes: Int { max(sentBytes, receivedBytes) } // Tracks only go one way.
    }

    private var seconds: [Second] = []
    /// The first and the highest number from this run of the other side.
    private var numbers: (first: UInt32, highest: UInt32)?
    /// The latest numbers that arrived, to notice what comes twice.
    private var seen: Set<UInt32> = []
    /// The old numbers that came since the last new one.
    private var old: Set<UInt32> = []

    mutating func received(_ number: UInt32, bytes: Int, now: TimeInterval) {
        let index = second(at: now)
        if let known = numbers, abs(Self.steps(from: known.highest, to: number)) >= Self.jump { forgetNumbers() }
        if let known = numbers {
            let step = Self.steps(from: known.highest, to: number)
            if step > 0 { // However many are missing in between, they got lost.
                seconds[index].expected += step
                seconds[index].highest = number
                numbers!.highest = number
                old = []
            } else if step <= -Self.latest || Self.steps(from: known.first, to: number) < 0 || seen.contains(number) {
                // It came twice, or too late, or was never expected.
                old.insert(number)
                guard old.count >= Self.restart else { return }
                forgetNumbers()
            }
        }
        if numbers == nil {
            numbers = (number, number)
            seconds[index].expected += 1
            seconds[index].highest = number
        }
        seen.insert(number)
        // A late one fills a gap from earlier. Counted now, it would hide what got lost since.
        if let home = seconds.lastIndex(where: { 0 ..< $0.expected ~= Self.steps(from: number, to: $0.highest) }) {
            seconds[home].arrived += 1
        }
        seconds[index].receivedBytes += bytes
        if seen.count > 2 * Self.latest { seen = seen.filter { Self.steps(from: $0, to: numbers!.highest) < Self.latest } }
    }

    private static func steps(from: UInt32, to: UInt32) -> Int { Int(Int32(bitPattern: to &- from)) }

    /// Call when the link comes up, as the other side may have started again.
    mutating func forgetNumbers() {
        for index in seconds.indices { (seconds[index].expected, seconds[index].arrived) = (0, 0) }
        (numbers, seen, old) = (nil, [], [])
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
