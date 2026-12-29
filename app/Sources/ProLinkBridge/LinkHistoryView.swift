import BridgeKit
import SwiftUI

/// Speed, delay and loss over time, for one computer.
struct LinkHistoryView: View {
    @ObservedObject var history: LinkHistory
    let names: [String: String]
    /// Whether the bridge is running. Otherwise the chart stays as it was.
    let isLive: Bool
    @State private var range = LinkHistory.Range.minutes
    @State private var chosen: String?
    @State private var pointed: CGFloat?

    private var computer: String? { chosen.flatMap { history.computers.contains($0) ? $0 : nil } ?? history.computers.first }

    var body: some View {
        if let computer, let latest = history.latest(of: computer) {
            let end = isLive ? history.now : latest.time
            let chart = LinkChart(steps: history.steps(of: computer, over: range, until: end), latest: isLive ? latest : nil,
                                  start: end - range.seconds, end: end, pointed: pointed)
            Section {
                VStack(alignment: .leading, spacing: Space.medium) {
                    header(computer)
                    chart
                        .onContinuousHover { phase in
                            if case .active(let point) = phase { pointed = point.x } else { pointed = nil }
                        }
                    footer(chart.pointedStep)
                }
            }
        }
    }

    private func header(_ computer: String) -> some View {
        HStack {
            if history.computers.count > 1 {
                Picker("Computer", selection: Binding(get: { computer }, set: { chosen = $0 })) {
                    ForEach(history.computers, id: \.self) { Text(names[$0] ?? $0).tag($0) }
                }
                .labelsHidden()
                .fixedSize()
            } else {
                Text("Link history")
            }
            Spacer()
            Picker("Time shown", selection: $range) {
                ForEach(LinkHistory.Range.allCases, id: \.self) { Text($0.name).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
        }
    }

    /// The legend, or what the pointer is on.
    private func footer(_ step: LinkHistory.Step?) -> some View {
        HStack(spacing: Space.medium) {
            if let step {
                Text("\(step.time.formatted(date: .omitted, time: .standard)): \(step.details)").monospacedDigit()
            } else {
                ForEach(LinkHealth.allCases, id: \.self) { health in
                    HStack(spacing: Space.small) {
                        HealthMark(health: health)
                        Text(health == .poor ? "Poor or dropped" : health.name)
                    }
                }
            }
        }
        .font(.chart)
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .accessibilityHidden(true)
    }
}

extension LinkHistory.Range {
    var name: String {
        switch self {
        case .minutes: return "5 min"
        case .hour: return "1 hour"
        case .hours: return "4 hours"
        }
    }
}

/// A piece of the strip under the chart. Worse is taller, so it reads without colour.
private struct HealthMark: View {
    let health: LinkHealth

    var body: some View {
        Rectangle()
            .fill(health.color)
            .frame(width: Size.chartStrip, height: health.stripHeight)
            .frame(height: Size.chartStrip, alignment: .bottom)
    }
}

private struct LinkChart: View {
    let steps: [LinkHistory.Step?]
    /// How the link is right now, or nil if there is no connection.
    let latest: LinkHistory.Step?
    let start: Date, end: Date
    let pointed: CGFloat?

    /// One of the graphs, which share the time axis.
    private struct Lane {
        let title: String, now: String?, top: String
        let height: CGFloat
        /// From 0 to 1.
        let values: [(share: Double, health: LinkHealth)?]
    }

    private static let labelHeight: CGFloat = 16
    private static let height = 4 * labelHeight + Size.chartSpeed + Size.chartDelay + Size.chartLoss + 4 * Space.small + Size.chartStrip
    private static let plotWidth = Size.settingsWidth - 4 * Space.large - Size.chartScale

    var pointedStep: LinkHistory.Step? {
        guard let pointed, 0 ..< Self.plotWidth ~= pointed else { return nil }
        return steps[min(Int(pointed / Self.plotWidth * CGFloat(steps.count)), steps.count - 1)]
    }

    var body: some View {
        Canvas { context, _ in draw(context) }
            .frame(width: Self.plotWidth + Size.chartScale, height: Self.height)
            .accessibilityElement()
            .accessibilityLabel("Link history")
            .accessibilityValue(spoken)
    }

    private var spoken: String {
        let now = latest.map { "Now \($0.health.name.lowercased()): \($0.details). " } ?? ""
        return now + "At worst \((steps.compactMap { $0?.health }.max() ?? .good).name.lowercased()), \(drops.count) dropouts."
    }

    private var lanes: [Lane] {
        func lane(_ title: String, _ height: CGFloat, least: Double, _ value: (LinkHistory.Step) -> Double?,
                  _ health: (LinkHistory.Step) -> LinkHealth, now: String?, words: (Double) -> String) -> Lane {
            let top = Self.roundUp(max(least, steps.compactMap { $0.flatMap(value) }.max() ?? 0))
            return Lane(title: title, now: now, top: words(top), height: height,
                        values: steps.map { step in step.flatMap { step in value(step).map { ($0 / top, health(step)) } } })
        }
        let current = latest.flatMap { $0.isDropped ? nil : $0 }
        return [
            lane("Speed", Size.chartSpeed, least: 500_000, { $0.speed.map(Double.init) }, \.health,
                 now: current?.speed.map(LinkQuality.speed), words: { LinkQuality.speed(Int($0)) }),
            lane("Delay", Size.chartDelay, least: 100, { $0.delay.map(Double.init) }, \.delayHealth,
                 now: current?.delay.map(LinkQuality.delay), words: { LinkQuality.delay(Int($0)) }),
            lane("Loss", Size.chartLoss, least: 0.05, \.loss, \.lossHealth,
                 now: current.map { $0.loss.map(LinkQuality.loss) ?? "Measuring…" }, words: { "\(Int(($0 * 100).rounded()))%" }),
        ]
    }

    /// The next of 1, 2 or 5 times a power of ten.
    private static func roundUp(_ value: Double) -> Double {
        let power = pow(10, floor(log10(value)))
        return [1, 2, 5].map { $0 * power }.first { $0 >= value * 0.9999 } ?? 10 * power
    }

    /// Stretches of steps in which the connection dropped.
    private var drops: [Range<Int>] {
        steps.indices.reduce(into: []) { drops, index in
            guard steps[index]?.isDropped == true else { return }
            if let last = drops.last, last.upperBound == index {
                drops[drops.count - 1] = last.lowerBound ..< index + 1
            } else {
                drops.append(index ..< index + 1)
            }
        }
    }

    private func x(_ index: Int) -> CGFloat { CGFloat(index) / CGFloat(steps.count) * Self.plotWidth }

    private func draw(_ context: GraphicsContext) {
        func text(_ string: String, _ x: CGFloat, _ y: CGFloat, _ anchor: UnitPoint, _ color: Color = .secondary) {
            context.draw(Text(string).font(.chart).monospacedDigit().foregroundColor(color), at: CGPoint(x: x, y: y), anchor: anchor)
        }
        let width = Self.plotWidth, drops = drops
        var y: CGFloat = 0
        for lane in lanes {
            text(lane.title, 0, y, .topLeading)
            if let now = lane.now { text(now, width, y, .topTrailing, .primary) }
            y += Self.labelHeight
            for line in [y, y + lane.height] {
                context.stroke(Path { $0.move(to: CGPoint(x: 0, y: line)); $0.addLine(to: CGPoint(x: width, y: line)) },
                               with: .color(.chartGrid), lineWidth: 1)
            }
            text(lane.top, width + Space.small, y, .leading)
            for drop in drops {
                context.fill(Path(CGRect(x: x(drop.lowerBound), y: y, width: x(drop.count), height: lane.height)),
                             with: .color(LinkHealth.poor.color.opacity(0.2)))
            }
            draw(lane, at: y, context)
            y += lane.height + Space.small
        }
        if let drop = drops.last, let step = steps[drop.lowerBound] {
            let isLeft = x(drop.upperBound) > width * 0.6
            text("Dropped \(step.time.formatted(date: .omitted, time: .shortened))",
                 isLeft ? x(drop.lowerBound) - Space.small : x(drop.upperBound) + Space.small,
                 Self.labelHeight + Space.tight, isLeft ? .topTrailing : .topLeading)
        }
        for (index, step) in steps.enumerated() {
            guard let health = step?.health else { continue }
            context.fill(Path(CGRect(x: x(index), y: y + Size.chartStrip - health.stripHeight, width: x(1) + 0.5, height: health.stripHeight)),
                         with: .color(health.color))
        }
        y += Size.chartStrip
        if let pointed, pointedStep != nil {
            context.stroke(Path { $0.move(to: CGPoint(x: pointed, y: Self.labelHeight)); $0.addLine(to: CGPoint(x: pointed, y: y)) },
                           with: .style(.secondary), lineWidth: 1)
        }
        y += Space.small
        func time(_ date: Date) -> String { date.formatted(date: .omitted, time: .shortened) }
        text(time(start), 0, y, .topLeading)
        text(time(start + end.timeIntervalSince(start) / 2), width / 2, y, .top)
        text(latest == nil ? time(end) : "Now", width, y, .topTrailing)
    }

    /// The line, in the colour of its health, over a faint area. Breaks where there's no value.
    private func draw(_ lane: Lane, at top: CGFloat, _ context: GraphicsContext) {
        func point(_ index: Int, _ share: Double) -> CGPoint {
            CGPoint(x: (x(index) + x(index + 1)) / 2, y: top + lane.height * (1 - share))
        }
        var lines: [LinkHealth: Path] = [:], areas: [LinkHealth: Path] = [:]
        for (index, value) in lane.values.enumerated() {
            guard let value else { continue }
            let to = point(index, value.share)
            guard index > 0, let before = lane.values[index - 1] else {
                lines[value.health, default: Path()].move(to: to)
                lines[value.health]!.addLine(to: CGPoint(x: to.x + 0.1, y: to.y)) // So that a single value shows.
                continue
            }
            let from = point(index - 1, before.share), health = max(before.health, value.health), bottom = top + lane.height
            lines[health, default: Path()].move(to: from)
            lines[health]!.addLine(to: to)
            areas[health, default: Path()].addLines([CGPoint(x: from.x, y: bottom), from, to, CGPoint(x: to.x, y: bottom)])
        }
        for (health, area) in areas { context.fill(area, with: .color(health.color.opacity(0.12))) }
        for health in LinkHealth.allCases {
            guard let line = lines[health] else { continue }
            context.stroke(line, with: .color(health.color), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
        }
    }
}
