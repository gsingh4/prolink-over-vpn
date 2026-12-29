import BridgeKit
import SwiftUI

/// Speed and delay over the last five minutes, for one computer.
struct LinkHistoryView: View {
    @ObservedObject var history: LinkHistory
    let names: [String: String]
    /// Whether the bridge is running. Otherwise the chart stays as it was.
    let isLive: Bool
    @AppStorage("showsLinkHistory") private var isOpen = true
    @AppStorage("showsLinkSpeed") private var showsSpeed = true
    @AppStorage("showsLinkDelay") private var showsDelay = true
    @State private var chosen: String?
    @State private var pointed: CGPoint?

    private var computer: String? { chosen.flatMap { history.computers.contains($0) ? $0 : nil } ?? history.computers.first }

    var body: some View {
        if let computer, let latest = history.latest(of: computer) {
            let steps = history.steps(of: computer, until: isLive ? history.now : latest.time)
            let chart = LinkChart(steps: steps, latest: isLive ? latest : nil, showsSpeed: showsSpeed, showsDelay: showsDelay, pointed: pointed)
            Form {
                VStack(alignment: .leading, spacing: Space.small) {
                    header(computer, isLive ? latest : nil)
                    if isOpen {
                        chart.onContinuousHover { phase in
                            if case .active(let point) = phase { pointed = point } else { pointed = nil }
                        }
                    }
                }
            }
            .settingsForm()
        }
    }

    private func header(_ computer: String, _ latest: LinkHistory.Step?) -> some View {
        HStack(spacing: Space.small) {
            Button {
                isOpen.toggle()
                pointed = nil
            } label: {
                HStack(spacing: Space.small) {
                    Image(systemName: "chevron.right")
                        .font(.chart)
                        .rotationEffect(.degrees(isOpen ? 90 : 0))
                        .foregroundStyle(.secondary)
                    Text("Networking").fixedSize()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isOpen ? "Hide networking" : "Show networking")
            Spacer(minLength: 0)
            if isOpen {
                let isOnlyOne = history.computers.count == 1 // Otherwise there's no room for the values.
                if !isOnlyOne {
                    Picker("Computer", selection: Binding(get: { computer }, set: { chosen = $0 })) {
                        ForEach(history.computers, id: \.self) { Text(names[$0] ?? $0).tag($0) }
                    }
                    .labelsHidden()
                }
                LineToggle(title: "Speed", value: isOnlyOne ? latest?.speed.map(LinkQuality.speed) : nil, line: .speed, isOn: $showsSpeed)
                LineToggle(title: "Delay", value: isOnlyOne ? latest?.delay.map(LinkQuality.delay) : nil, line: .delay, isOn: $showsDelay)
            }
        }
        .lineLimit(1)
    }
}

/// What the link was like where the pointer is.
private struct ChartTip: View {
    let step: LinkHistory.Step

    var body: some View {
        VStack(alignment: .leading, spacing: Space.tight) {
            Text(step.time.formatted(date: .omitted, time: .standard)).foregroundStyle(.secondary)
            Text(step.details)
        }
        .font(.chart)
        .monospacedDigit()
        .lineLimit(1)
        .fixedSize()
        .padding(.horizontal, Space.small)
        .frame(height: Size.chartTip)
        .background(Color.chartTip, in: RoundedRectangle(cornerRadius: Space.small))
        .overlay(RoundedRectangle(cornerRadius: Space.small).strokeBorder(Color.chartGrid))
    }
}

/// The two lines differ in shape, because their colour is the health of the link.
private enum ChartLine {
    case speed, delay

    var style: StrokeStyle {
        StrokeStyle(lineWidth: 1.5, lineCap: self == .speed ? .round : .butt, lineJoin: .round, dash: self == .speed ? [] : [3, 2])
    }
}

/// Shows or hides a line, and says what it's at.
private struct LineToggle: View {
    let title: String, value: String?
    let line: ChartLine
    @Binding var isOn: Bool

    var body: some View {
        Button { isOn.toggle() } label: {
            HStack(spacing: Space.small) {
                Path { $0.move(to: CGPoint(x: 0, y: 1)); $0.addLine(to: CGPoint(x: Size.chartKey, y: 1)) }
                    .stroke(style: line.style)
                    .frame(width: Size.chartKey, height: 2)
                Text(title).strikethrough(!isOn)
                if isOn, let value { Text(value).monospacedDigit().foregroundStyle(.secondary) }
            }
            .font(.chart)
            .foregroundStyle(isOn ? .primary : .tertiary)
            .padding(.horizontal, Space.small)
            .padding(.vertical, Space.tight)
            .background(.quaternary.opacity(isOn ? 1 : 0), in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(isOn ? "Hide \(title.lowercased())" : "Show \(title.lowercased())")
        .accessibilityLabel(title)
        .accessibilityValue([isOn ? "Shown" : "Hidden", value].compactMap { $0 }.joined(separator: ", "))
    }
}

/// Delay reads on the left and speed on the right.
private struct LinkChart: View {
    let steps: [LinkHistory.Step?]
    /// How the link is right now, or nil if there is no connection.
    let latest: LinkHistory.Step?
    let showsSpeed: Bool, showsDelay: Bool
    let pointed: CGPoint?

    private typealias Value = (share: Double, health: LinkHealth)

    private static let plot = CGRect(x: Size.chartScale, y: Space.small, width: Size.settingsWidth - 4 * Space.large - 2 * Size.chartScale,
                                     height: Size.chartHeight)
    private static let height = plot.maxY + Space.tight + Size.chartStrip

    private static let width = plot.maxX + Size.chartScale

    private var isPointedLeft: Bool { (pointed?.x ?? 0) < Self.width / 2 }

    /// Beside the pointer, on the side with more room.
    @ViewBuilder private var tip: some View {
        if let pointed, let step = pointedStep {
            ChartTip(step: step)
                .offset(x: isPointedLeft ? pointed.x + Space.medium : pointed.x - Self.width - Space.medium,
                        y: min(max(pointed.y - Size.chartTip / 2, 0), Self.height - Size.chartTip))
                .allowsHitTesting(false)
        }
    }

    var pointedStep: LinkHistory.Step? {
        guard let pointed = pointed?.x, Self.plot.minX ..< Self.plot.maxX ~= pointed else { return nil }
        return steps[min(Int((pointed - Self.plot.minX) / Self.plot.width * CGFloat(steps.count)), steps.count - 1)]
    }

    var body: some View {
        Canvas { context, _ in draw(context) }
            .frame(width: Self.width, height: Self.height)
            .overlay(alignment: isPointedLeft ? .topLeading : .topTrailing) { tip }
            .accessibilityElement()
            .accessibilityLabel("Link history")
            .accessibilityValue(spoken)
    }

    private var spoken: String {
        let now = latest.map { "Now \($0.health.name.lowercased()): \($0.details). " } ?? ""
        return now + "At worst \((steps.compactMap { $0?.health }.max() ?? .good).name.lowercased()), \(drops.count) dropouts."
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

    private func x(_ index: Int) -> CGFloat { Self.plot.minX + CGFloat(index) / CGFloat(steps.count) * Self.plot.width }

    private func draw(_ context: GraphicsContext) {
        func text(_ string: String, _ x: CGFloat, _ y: CGFloat, _ anchor: UnitPoint) {
            context.draw(Text(string).font(.chart).monospacedDigit().foregroundColor(.secondary), at: CGPoint(x: x, y: y), anchor: anchor)
        }
        let plot = Self.plot
        for y in [plot.minY, plot.maxY] {
            context.stroke(Path { $0.move(to: CGPoint(x: plot.minX, y: y)); $0.addLine(to: CGPoint(x: plot.maxX, y: y)) },
                           with: .color(.chartGrid), lineWidth: 1)
        }
        for drop in drops {
            context.fill(Path(CGRect(x: x(drop.lowerBound), y: plot.minY, width: x(drop.upperBound) - x(drop.lowerBound), height: plot.height)),
                         with: .color(LinkHealth.poor.color.opacity(0.2)))
        }
        if showsSpeed {
            let top = Self.roundUp(max(500_000, Double(steps.compactMap { $0?.speed }.max() ?? 0)))
            text(LinkQuality.speed(Int(top)), plot.maxX + Space.small, plot.minY, .leading)
            draw(.speed, steps.map { step in step?.speed.map { (Double($0) / top, step!.health) } }, context)
        }
        if showsDelay {
            let top = Self.roundUp(max(100, Double(steps.compactMap { $0?.delay }.max() ?? 0)))
            text(LinkQuality.delay(Int(top)), plot.minX - Space.small, plot.minY, .trailing)
            draw(.delay, steps.map { step in step?.delay.map { (Double($0) / top, step!.delayHealth) } }, context)
        }
        for (index, step) in steps.enumerated() {
            guard let health = step?.health else { continue }
            context.fill(Path(CGRect(x: x(index), y: Self.height - health.stripHeight, width: x(index + 1) - x(index) + 0.5,
                                     height: health.stripHeight)), with: .color(health.color))
        }
        if let pointed = pointed?.x, pointedStep != nil {
            context.stroke(Path { $0.move(to: CGPoint(x: pointed, y: plot.minY)); $0.addLine(to: CGPoint(x: pointed, y: Self.height)) },
                           with: .style(.secondary), lineWidth: 1)
        }
    }

    /// In the colour of its health. Breaks where there's no value.
    private func draw(_ line: ChartLine, _ values: [Value?], _ context: GraphicsContext) {
        func point(_ index: Int, _ share: Double) -> CGPoint {
            CGPoint(x: (x(index) + x(index + 1)) / 2, y: Self.plot.maxY - Self.plot.height * share)
        }
        var pieces: [(health: LinkHealth, points: [CGPoint])] = []
        var before: Value?
        for (index, value) in values.enumerated() {
            defer { before = value }
            guard let value else { continue }
            let to = point(index, value.share)
            guard let before else {
                pieces.append((value.health, [to, CGPoint(x: to.x + 0.1, y: to.y)])) // So that a single value shows.
                continue
            }
            let health = max(before.health, value.health)
            // One long piece keeps its dashes even.
            if pieces.last?.health != health { pieces.append((health, [point(index - 1, before.share)])) }
            pieces[pieces.count - 1].points.append(to)
        }
        for piece in pieces {
            if line == .speed, let first = piece.points.first, let last = piece.points.last {
                let area = [CGPoint(x: first.x, y: Self.plot.maxY)] + piece.points + [CGPoint(x: last.x, y: Self.plot.maxY)]
                context.fill(Path { $0.addLines(area) }, with: .color(piece.health.color.opacity(0.15)))
            }
            context.stroke(Path { $0.addLines(piece.points) }, with: .color(piece.health.color), style: line.style)
        }
    }
}
