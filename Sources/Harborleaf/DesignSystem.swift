import AppKit
import HarborleafCore
import SwiftUI

/// Colours, shapes and the few building blocks every screen shares, so that a
/// card, a notice or a status looks the same wherever it appears.
enum Theme {
    static let accent = adaptive(0x1e6b56, 0x65bba5)
    static let controlAccent = adaptive(0x1e6b56, 0x27735e)
    static let success = adaptive(0x246a55, 0x7fceb8)
    static let attention = adaptive(0x994123, 0xf09a7a)
    static let canvas = adaptive(0xf4f0e4, 0x172724)
    static let sidebar = Color(red: 20 / 255, green: 34 / 255, blue: 32 / 255)
    static let field = adaptive(0xeaedde, 0x223733)
    static let surface = adaptive(0xfcf8ec, 0x1d302c)
    static let ink = adaptive(0x21332e, 0xe6e9e1)
    static let mutedInk = adaptive(0x516359, 0x9aa8a1)
    static let hairline = adaptive(0xbdc8ba, 0x52615b)
    static let cardRadius: CGFloat = 12
    static let rowRadius: CGFloat = 9

    static func display(_ size: CGFloat) -> Font { .system(size: size, weight: .regular, design: .serif) }

    private static func adaptive(_ light: UInt32, _ dark: UInt32) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let hex = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat((hex >> 16) & 255) / 255,
                           green: CGFloat((hex >> 8) & 255) / 255,
                           blue: CGFloat(hex & 255) / 255, alpha: 1)
        })
    }

    static func color(_ tone: ConnectionPresentation.Tone) -> Color {
        switch tone {
        case .accent: return accent
        case .secondary: return .secondary
        case .orange: return attention
        case .red: return .red
        }
    }

    static func color(_ phase: MountPhase) -> Color { color(ConnectionPresentation.tone(phase)) }
    static func color(_ snapshot: MountSnapshot?) -> Color { color(ConnectionPresentation.tone(snapshot)) }
    static func icon(_ kind: RemoteProtocol) -> String {
        switch kind {
        case .webdav: return "globe"
        case .ftp: return "arrow.up.arrow.down"
        case .sftp: return "lock.shield"
        }
    }
}

/// A soft square tile for protocol and action symbols.
struct IconTile: View {
    let symbol: String
    var size: CGFloat = 44
    var color: Color = Theme.accent

    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.22, style: .continuous)
            .fill(color.opacity(0.11))
            .frame(width: size, height: size)
            .overlay {
                Image(systemName: symbol)
                    .font(.system(size: size * 0.46, weight: .medium))
                    .foregroundStyle(color)
            }
            .accessibilityHidden(true)
    }
}

struct AppMark: View {
    var size: CGFloat

    var body: some View {
        let icon: NSImage? = NSApplication.shared.applicationIconImage
        Group {
            if let icon {
                Image(nsImage: icon).resizable().scaledToFit().frame(width: size, height: size)
            } else {
                IconTile(symbol: "leaf", size: size)
            }
        }.accessibilityHidden(true)
    }
}

/// Keeps the artwork in the sidebar and its title readable over any crop.
struct CoastalBrand: View {
    @MainActor private static let artwork: NSImage? = {
        guard let url = Bundle.main.url(forResource: "HarborCoast", withExtension: "jpg") else { return nil }
        return NSImage(contentsOf: url)
    }()

    var body: some View {
        HStack(spacing: 9) {
            AppMark(size: 28)
            Text("Harborleaf").font(Theme.display(23)).foregroundStyle(Color(red: 0.92, green: 0.93, blue: 0.87))
                .accessibilityAddTraits(.isHeader)
        }
        .padding(.horizontal, 16).padding(.bottom, 12)
        .frame(maxWidth: .infinity, minHeight: 110, alignment: .bottomLeading)
        .background {
            GeometryReader { bounds in
                let base = Color(red: 0.065, green: 0.12, blue: 0.11)
                ZStack {
                    base
                    if let artwork = Self.artwork {
                        Image(nsImage: artwork).resizable().scaledToFill()
                            .frame(width: bounds.size.width, height: bounds.size.height, alignment: .trailing)
                            .clipped().opacity(0.85)
                    }
                    LinearGradient(colors: [.clear, base.opacity(0.73)], startPoint: .top, endPoint: .bottom)
                }
            }
            .accessibilityHidden(true)
            .allowsHitTesting(false)
        }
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
        .background(color.opacity(0.07), in: RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous).strokeBorder(Theme.hairline))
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
            Text(title).font(Theme.display(17)).foregroundStyle(Theme.ink).accessibilityAddTraits(.isHeader)
            Spacer(minLength: 8)
            trailing.controlSize(.small)
        }
        .padding(.horizontal, 4)
    }
}

extension SectionHeader where Trailing == EmptyView {
    init(_ title: String) { self.init(title) { EmptyView() } }
}

/// A large card that is itself the button; it lifts slightly under the pointer.
struct CardButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { Surface(configuration: configuration) }

    private struct Surface: View {
        let configuration: ButtonStyleConfiguration
        @State private var hovering = false
        @Environment(\.isEnabled) private var enabled

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous)
            configuration.label
                .background(Theme.surface, in: shape)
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
            .background(Theme.surface,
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
