import BridgeCore
import BridgeKit
import SwiftUI

/// The glyph in its tone's colour.
struct StatusGlyph: View {
    let tone: Tone
    var size = Size.statusGlyph

    var body: some View {
        Image(nsImage: LinkGlyph.image(tone, size: size))
            .foregroundStyle(tone.color)
            .accessibilityLabel(tone.accessibilityName)
    }
}

/// What is happening and what to do next. The one place status is explained,
/// used in both the menu and the settings window.
struct StatusSummary: View {
    let summary: Summary

    var body: some View {
        HStack(alignment: .center, spacing: Space.medium) {
            StatusGlyph(tone: summary.tone)
            VStack(alignment: .leading, spacing: Space.tight) {
                Text(summary.title).font(.statusTitle)
                Text(summary.detail)
                    .font(.statusDetail)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }
}

/// The status summary as the first item of the menu.
struct MenuHeader: View {
    let summary: Summary

    var body: some View {
        StatusSummary(summary: summary)
            .padding(.horizontal, Size.menuInset)
            .padding(.vertical, Space.small)
            .frame(width: Size.menuWidth, alignment: .leading)
    }
}

extension BridgeStatus.Device.Kind {
    var symbol: String {
        switch self {
        case .deck: return "opticaldisc"
        case .rekordbox: return "laptopcomputer"
        }
    }
}

/// Everything that has joined the link.
struct DeviceList: View {
    let devices: [BridgeStatus.Device]

    var body: some View {
        ForEach(devices, id: \.self) { device in
            LabeledContent {
                Text(device.ip).monospacedDigit()
            } label: {
                Label {
                    Text(device.name)
                } icon: {
                    Image(systemName: device.kind.symbol).frame(width: Size.deviceIcon)
                }
            }
        }
    }
}

/// How the computers are reached. How good the link is shows in its history.
struct LinkDetails: View {
    let link: LinkQuality

    var body: some View {
        ForEach(link.rows, id: \.title) { row in
            LabeledContent(row.title) { Text(row.value).monospacedDigit() }
        }
    }
}

extension Peer {
    /// Its name in a list of all computers.
    var label: String { online ? name : "\(name) (offline)" }
}
