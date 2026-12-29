import BridgeCore
import Foundation

/// How well a link can carry tracks. Speed doesn't count, because it's low whenever nothing loads.
public enum LinkHealth: Int, Comparable, CaseIterable {
    case good, fair, poor

    /// Round trip in milliseconds.
    public init(delay: Int) { self = delay > 200 ? .poor : delay > 100 ? .fair : .good }

    /// The share of frames lost, from 0 to 1.
    public init(loss: Double) { self = loss > 0.03 ? .poor : loss > 0.01 ? .fair : .good }

    public static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }

    public var name: String {
        switch self {
        case .good: return "Good"
        case .fair: return "Fair"
        case .poor: return "Poor"
        }
    }
}

/// How each link has been doing, for the chart. Kept until the app quits.
public final class LinkHistory: ObservableObject {
    public enum Range: CaseIterable {
        case minutes, hour, hours

        public var seconds: TimeInterval {
            switch self {
            case .minutes: return 5 * 60
            case .hour: return 3600
            case .hours: return 4 * 3600
            }
        }

        /// Seconds in one step of the chart. The bridge reports about once a second, so shorter ones could be empty.
        var step: TimeInterval {
            switch self {
            case .minutes: return 3
            case .hour: return 20
            case .hours: return 80
            }
        }
    }

    /// The worst of a stretch of time, and its top speed.
    public struct Step: Equatable {
        public let time: Date
        public private(set) var isDropped: Bool
        public private(set) var speed: Int?
        public private(set) var delay: Int?
        public private(set) var loss: Double?

        init(_ link: BridgeStatus.Link, at time: Date) {
            self.time = time
            isDropped = !link.up
            (speed, delay, loss) = link.up ? (link.speed, link.rtt, link.loss) : (nil, nil, nil)
        }

        mutating func add(_ other: Step) {
            isDropped = isDropped || other.isDropped
            speed = [speed, other.speed].compactMap { $0 }.max()
            delay = [delay, other.delay].compactMap { $0 }.max()
            loss = [loss, other.loss].compactMap { $0 }.max()
        }

        public var delayHealth: LinkHealth { delay.map(LinkHealth.init(delay:)) ?? .good }
        public var lossHealth: LinkHealth { loss.map(LinkHealth.init(loss:)) ?? .good }
        public var health: LinkHealth { isDropped ? .poor : max(delayHealth, lossHealth) }

        public var details: String {
            if isDropped { return "Connection dropped" }
            return [speed.map(LinkQuality.speed), delay.map(LinkQuality.delay), loss.map(LinkQuality.lossInSentence)]
                .compactMap { $0 }.joined(separator: ", ")
        }
    }

    /// The computers of the latest connection that have a history.
    @Published public private(set) var computers: [String] = []
    @Published private var samples: [String: [Step]] = [:]
    /// Computers that were linked during this connection, so that being down means they dropped.
    private var linked: Set<String> = []
    private let clock: () -> Date

    public init(clock: @escaping () -> Date = Date.init) { self.clock = clock }

    public var now: Date { clock() }

    /// Call for each new connection.
    public func start() { linked = [] }

    public func update(_ status: BridgeStatus) {
        let now = clock()
        for link in status.links where !link.ip.isEmpty {
            if link.up { linked.insert(link.ip) }
            guard linked.contains(link.ip) else { continue }
            var known = samples[link.ip] ?? []
            let expired = known.prefix { now.timeIntervalSince($0.time) > Self.longest }.count
            known.removeFirst(expired)
            known.append(Step(link, at: now))
            samples[link.ip] = known
        }
        let found = status.links.map(\.ip).filter { samples[$0] != nil }
        if !found.isEmpty, found != computers { computers = found }
    }

    private static let longest = Range.allCases.map { $0.seconds + $0.step }.max()!

    public func latest(of computer: String) -> Step? { samples[computer]?.last }

    public func sampleCount(of computer: String) -> Int { samples[computer]?.count ?? 0 }

    /// Oldest first, with nil for when there was no connection. Steps start at round
    /// times, so that they keep their contents as the chart moves on.
    public func steps(of computer: String, over range: Range, until end: Date) -> [Step?] {
        let count = Int(range.seconds / range.step)
        func number(_ time: Date) -> Int { Int((time.timeIntervalSince1970 / range.step).rounded(.down)) }
        let first = number(end) - count + 1
        var steps = [Step?](repeating: nil, count: count)
        for sample in samples[computer] ?? [] {
            let index = number(sample.time) - first
            guard steps.indices.contains(index) else { continue }
            if steps[index] == nil { steps[index] = sample } else { steps[index]!.add(sample) }
        }
        return steps
    }
}
