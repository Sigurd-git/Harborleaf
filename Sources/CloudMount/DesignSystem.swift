import AppKit
import CloudMountCore
import SwiftUI

/// Colours, shapes and the few building blocks every screen shares, so that a
/// card, a notice or a status looks the same wherever it appears.
enum Theme {
    static let accent = Color(red: 0.04, green: 0.62, blue: 0.65)
    static let cardRadius: CGFloat = 14
    static let rowRadius: CGFloat = 9
    /// Hairline around cards; visible in both light and dark appearances.
    static let hairline = Color.primary.opacity(0.08)

    static func color(_ phase: MountPhase) -> Color {
        switch phase {
        case .mounted: return accent
        case .failed: return .red
        case .connecting, .recovering, .draining: return .orange
        case .disconnected: return .secondary
        }
    }
    static func color(_ snapshot: MountSnapshot?) -> Color {
        guard let snapshot else { return .secondary }
        if snapshot.lastSaveFailedAt != nil { return .red }
        if snapshot.identityBlocked || snapshot.actionableTransfers > 0 || snapshot.conflicts > 0 || snapshot.outOfSpace {
            return .orange
        }
        if snapshot.phase == .mounted && snapshot.engineVersion >= 2 && (!snapshot.online || snapshot.paused) {
            return .secondary
        }
        return color(snapshot.phase)
    }
    static func icon(_ kind: RemoteProtocol) -> String {
        switch kind {
        case .webdav: return "globe"
        case .ftp: return "arrow.up.arrow.down"
        case .sftp: return "lock.shield"
        }
    }
}

/// A rounded, filled tile with a white symbol: the face of a connection.
struct IconTile: View {
    let symbol: String
    var size: CGFloat = 44
    var color: Color = Theme.accent

    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
            .fill(color.gradient)
            .frame(width: size, height: size)
            .overlay {
                Image(systemName: symbol)
                    .font(.system(size: size * 0.46, weight: .medium))
                    .foregroundStyle(.white)
            }
            .accessibilityHidden(true)
    }
}

/// A symbol on a soft disc of its own colour.
struct SymbolDisc: View {
    let symbol: String
    var size: CGFloat = 44
    var color: Color = Theme.accent

    var body: some View {
        Circle().fill(color.opacity(0.15)).frame(width: size, height: size)
            .overlay {
                Image(systemName: symbol)
                    .font(.system(size: size * 0.46, weight: .medium))
                    .foregroundStyle(color)
            }
            .accessibilityHidden(true)
    }
}

/// A coloured dot and a short status, on a tinted capsule.
struct StatusPill: View {
    let text: String
    let color: Color

    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(text).font(.callout.weight(.medium)).lineLimit(1)
        }
        .padding(.horizontal, 10).padding(.vertical, 5)
        .background(color.opacity(0.12), in: Capsule())
    }
}

/// A small label on a capsule, such as “最常见” or “改得更晚”.
struct Chip: View {
    let text: String
    var color: Color = .secondary

    var body: some View {
        Text(text).font(.caption2.weight(.semibold)).foregroundStyle(color)
            .padding(.horizontal, 7).padding(.vertical, 2)
            .background(color.opacity(0.14), in: Capsule())
    }
}

/// One line that tells the person something, with room for the buttons that act on it.
struct Notice<Actions: View>: View {
    let text: String
    let symbol: String
    let color: Color
    let actions: Actions

    init(_ text: String, symbol: String, color: Color, @ViewBuilder actions: () -> Actions) {
        self.text = text; self.symbol = symbol; self.color = color; self.actions = actions()
    }

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: symbol).foregroundStyle(color).frame(width: 18)
            Text(text).wrappingDescription()
            actions.controlSize(.small)
        }
        .font(.callout)
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(color.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

extension Notice where Actions == EmptyView {
    init(_ text: String, symbol: String, color: Color) {
        self.init(text, symbol: symbol, color: color) { EmptyView() }
    }
}

/// A heading above a card, with optional controls on its right.
struct SectionHeader<Trailing: View>: View {
    let title: String
    let trailing: Trailing

    init(_ title: String, @ViewBuilder trailing: () -> Trailing) {
        self.title = title; self.trailing = trailing()
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title).font(.headline)
            Spacer(minLength: 8)
            trailing.controlSize(.small)
        }
        .padding(.horizontal, 4)
    }
}

extension SectionHeader where Trailing == EmptyView {
    init(_ title: String) { self.init(title) { EmptyView() } }
}

/// A whole row that can be clicked: a symbol, what it does, and what that means.
struct ActionRow: View {
    let symbol: String
    let title: String
    let detail: String
    let action: () -> Void
    @State private var hovering = false
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        Button(action: action) {
            HStack(alignment: .center, spacing: 12) {
                Image(systemName: symbol).font(.system(size: 17)).foregroundStyle(Theme.accent).frame(width: 26)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.callout.weight(.medium)).foregroundStyle(.primary)
                        .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                    if !detail.isEmpty {
                        Text(detail).font(.caption).foregroundStyle(.secondary)
                            .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 10).padding(.vertical, 8)
            .background(hovering && enabled ? Color.primary.opacity(0.06) : Color.clear,
                        in: RoundedRectangle(cornerRadius: Theme.rowRadius, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: Theme.rowRadius, style: .continuous))
        }
        .buttonStyle(.plain)
        .opacity(enabled ? 1 : 0.5)
        .onHover { hovering = $0 }
    }
}

/// A large card that is itself the button; it lifts slightly under the pointer.
struct CardButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { Surface(configuration: configuration) }

    private struct Surface: View {
        let configuration: ButtonStyleConfiguration
        @State private var hovering = false
        @Environment(\.isEnabled) private var enabled

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
            configuration.label
                .background(Color(nsColor: .controlBackgroundColor), in: shape)
                .overlay(shape.strokeBorder(hovering && enabled ? Theme.accent.opacity(0.6) : Theme.hairline, lineWidth: 1))
                .shadow(color: Color.black.opacity(hovering && enabled ? 0.12 : 0.04), radius: hovering && enabled ? 10 : 3, y: hovering && enabled ? 4 : 1)
                .scaleEffect(configuration.isPressed ? 0.985 : 1)
                .opacity(enabled ? 1 : 0.55)
                .animation(.easeOut(duration: 0.15), value: hovering)
                .onHover { hovering = $0 }
        }
    }
}

extension View {
    /// The standard surface for a group of related content.
    func card(padding: CGFloat = 16) -> some View {
        self.padding(padding).frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(nsColor: .controlBackgroundColor),
                        in: RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous).strokeBorder(Theme.hairline))
    }

    /// A quieter surface for something inside a card or a sheet.
    func inset(padding: CGFloat = 12) -> some View {
        self.padding(padding).frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    func wrappingDescription() -> some View {
        self.lineLimit(nil).multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}
