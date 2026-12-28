import SwiftUI

private typealias W = Look.Window

/// The window's glass with the page on it. The glass shows what is behind the window.
struct GlassWindow: ViewModifier {
    var wash = AnyShapeStyle(W.glass)
    var solid = W.solid
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        content
            .foregroundStyle(W.ink)
            .font(W.text)
            .background {
                let shape = RoundedRectangle(cornerRadius: W.radius, style: .continuous)
                if reduceTransparency { shape.fill(solid) } else { shape.fill(wash).glassEffect(.regular, in: shape) }
            }
            .overlay { RoundedRectangle(cornerRadius: W.radius, style: .continuous).strokeBorder(W.rim).allowsHitTesting(false) }
            .ignoresSafeArea()
    }
}

/// The calm surface that holds a page.
struct PageSurface: ViewModifier {
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: W.pageRadius, style: .continuous)
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(W.page, in: shape)
            .clipShape(shape)
            .overlay { shape.strokeBorder(W.edge) }
    }
}

extension View {
    func glassWindow(wash: AnyShapeStyle = AnyShapeStyle(W.glass), solid: Color = W.solid) -> some View { modifier(GlassWindow(wash: wash, solid: solid)) }
    func pageSurface() -> some View { modifier(PageSurface()) }
    /// A card on the page.
    func card(padding: CGFloat = 16) -> some View {
        let shape = RoundedRectangle(cornerRadius: W.cardRadius, style: .continuous)
        return self.padding(padding).frame(maxWidth: .infinity, alignment: .leading)
            .background(W.card, in: shape).overlay { shape.strokeBorder(W.lit) }
    }
}

/// A button as a small capsule; `strong` for the one that matters most.
struct PillStyle: ButtonStyle {
    var strong = false
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(W.button)
            .lineLimit(1)
            .foregroundStyle(strong ? W.onStrong : W.ink)
            .padding(.horizontal, 13)
            .frame(height: W.control)
            .background(strong ? W.barStrong : configuration.isPressed ? W.tilePressed : W.tile, in: Capsule())
            .overlay { if !strong { Capsule().strokeBorder(W.lit) } }
            .contentShape(Capsule())
            .opacity(!enabled ? 0.45 : strong && configuration.isPressed ? 0.8 : 1)
    }
}

/// A round button with one symbol.
struct RoundStyle: ButtonStyle {
    var size = W.control
    var strong = false
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(W.button)
            .foregroundStyle(strong ? W.onStrong : W.ink)
            .frame(width: size, height: size)
            .background(strong ? W.barStrong : configuration.isPressed ? W.tilePressed : W.tile, in: Circle())
            .overlay { if !strong { Circle().strokeBorder(W.lit) } }
            .contentShape(Circle())
            .opacity(!enabled ? 0.45 : strong && configuration.isPressed ? 0.8 : 1)
    }
}

/// A row that shows it can be clicked.
struct RowStyle: ButtonStyle {
    var selected = false
    var radius = W.sidebarRowRadius
    @State private var over = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(selected || configuration.isPressed ? W.tile : over ? W.tile.opacity(0.5) : .clear,
                        in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            .overlay { if selected { RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(W.lit) } }
            .contentShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
            .onHover { over = $0 }
    }
}

/// A switch in the window's own colours.
struct SwitchStyle: ToggleStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        Button { configuration.isOn.toggle() } label: {
            Capsule().fill(configuration.isOn ? W.barStrong : W.track)
                .frame(width: 42, height: 25)
                .overlay(alignment: configuration.isOn ? .trailing : .leading) {
                    Circle().fill(configuration.isOn ? W.onStrong : .white)
                        .shadow(color: .black.opacity(0.25), radius: 2, y: 1)
                        .padding(3)
                }
                .contentShape(Capsule())
                .animation(Look.shape(reduceMotion: reduceMotion), value: configuration.isOn)
        }
        .buttonStyle(.plain)
        .accessibilityRepresentation { Toggle(isOn: configuration.$isOn) { configuration.label } }
    }
}

/// One choice out of a few, side by side.
struct Segments<Value: Hashable>: View {
    let name: String
    let options: [(Value, String)]
    @Binding var choice: Value

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options, id: \.0) { value, title in
                let on = value == choice
                Button { choice = value } label: {
                    Text(title).font(W.button).lineLimit(1).fixedSize()
                        .foregroundStyle(on ? W.ink : W.dim)
                        .padding(.horizontal, 11)
                        .frame(height: W.control - 4)
                        .background(on ? W.tilePressed : .clear, in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .padding(2)
        .background(W.tile, in: Capsule())
        .accessibilityElement(children: .contain)
        .accessibilityLabel(name)
    }
}

/// A menu as a pill that shows the current choice.
struct PillMenu<Items: View>: View {
    let title: String
    let name: String
    @ViewBuilder var items: () -> Items

    var body: some View {
        Menu(content: items) { PillMenuLabel(title: title) }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(PillStyle())
        .fixedSize()
        .accessibilityLabel("\(name): \(title)")
    }
}

/// A title with the arrow of a menu.
struct PillMenuLabel: View {
    let title: String

    var body: some View {
        HStack(spacing: 6) {
            Text(title).frame(maxWidth: 220).help(title)
            Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(W.dim).accessibilityHidden(true)
        }
    }
}

/// A small heading above a group of rows.
struct GroupTitle: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text).font(W.button).foregroundStyle(W.dim).accessibilityAddTraits(.isHeader)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Rows with a hairline between them.
struct Rows<Content: View>: View {
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(spacing: 0) {
            Group(subviews: content()) { rows in
                ForEach(rows) { row in
                    if row.id != rows.first?.id { W.line.frame(height: 1) }
                    row
                }
            }
        }
    }
}

/// A name, what it means, and its control at the right.
struct SettingRow<Control: View>: View {
    let title: String
    var detail: String?
    @ViewBuilder var control: () -> Control

    var body: some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(W.body)
                if let detail, !detail.isEmpty {
                    Text(detail).font(W.secondary).foregroundStyle(W.dim).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
            control()
        }
        .padding(.vertical, 8)
        .frame(minHeight: W.row)
    }
}

/// What to say when a list has nothing to show.
struct EmptyNote<Action: View>: View {
    let symbol: String
    let title: String
    let detail: String
    @ViewBuilder var action: () -> Action

    init(_ symbol: String, _ title: String, _ detail: String, @ViewBuilder action: @escaping () -> Action = { EmptyView() }) {
        (self.symbol, self.title, self.detail, self.action) = (symbol, title, detail, action)
    }

    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: symbol).font(.system(size: 26, weight: .regular)).foregroundStyle(W.dim).padding(.bottom, 6).accessibilityHidden(true)
            Text(title).font(W.cardTitle)
            Text(detail).font(W.secondary).foregroundStyle(W.dim).multilineTextAlignment(.center).frame(maxWidth: 340)
                .fixedSize(horizontal: false, vertical: true)
            action().padding(.top, 10)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Something the user should know, above the page's content, with the one thing that helps.
struct Notice<Action: View>: View {
    let title: String
    var detail = ""
    var bad = false
    @ViewBuilder var action: () -> Action

    var body: some View {
        HStack(spacing: 12) {
            if bad { Image(systemName: "exclamationmark.circle.fill").font(.system(size: 17)).foregroundStyle(Look.failure).accessibilityHidden(true) }
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(W.body)
                if !detail.isEmpty {
                    Text(detail).font(W.secondary).foregroundStyle(W.dim).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
            action()
        }
        .card(padding: 12)
    }
}

/// The prompt of a text field while it is empty: macOS 26 draws the field's own prompt in a weaker grey than ours.
private struct Prompt: ViewModifier {
    let text: String, shown: Bool, color: Color
    /// Letters an input method has not finished are in the field, but not yet in its text. Only the selection tells of them.
    @State private var composing = false

    func body(content: Content) -> some View {
        content
            .background(alignment: .leading) { if shown, !composing { Text(text).foregroundStyle(color).lineLimit(1).accessibilityHidden(true) } }
            .onReceive(NotificationCenter.default.publisher(for: NSTextView.didChangeSelectionNotification)) {
                composing = ($0.object as? NSTextView).map { $0.hasMarkedText() && !$0.string.isEmpty } ?? false
            }
    }
}

extension View {
    func prompt(_ text: String, shown: Bool, _ color: Color = W.dim) -> some View { modifier(Prompt(text: text, shown: shown, color: color)) }
}

struct SearchField: View {
    let placeholder: String
    @Binding var text: String
    let onSubmit: () -> Void

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass").foregroundStyle(W.dim).accessibilityHidden(true)
            TextField(placeholder, text: $text, prompt: Text(verbatim: "")).prompt(placeholder, shown: text.isEmpty)
                .textFieldStyle(.plain).lineLimit(1).onSubmit(onSubmit)
            if !text.isEmpty {
                Button {
                    text = ""
                    onSubmit()
                } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(W.dim) }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear search")
            }
        }
        .font(W.secondary)
        .padding(.horizontal, 11)
        .frame(height: W.control)
        .background(W.tile, in: Capsule())
        .overlay { Capsule().strokeBorder(W.lit) }
        .frame(maxWidth: .infinity)
    }
}
