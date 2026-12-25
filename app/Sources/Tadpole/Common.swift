import SwiftUI
import TadpoleCore

struct Problem: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Label(text, systemImage: "exclamationmark.triangle.fill").symbolRenderingMode(.multicolor)
            .font(.callout).fixedSize(horizontal: false, vertical: true)
    }
}

struct Footnote: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text).font(.subheadline).foregroundStyle(.primary.opacity(0.65)).fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Takes effect when the field is left. Shows the allowed range next to anything else.
struct NumberRow: View {
    let title: String
    let unit: String
    @ObservedObject var number: NumberEditor
    @FocusState private var isFocused: Bool

    var body: some View {
        LabeledContent(title) {
            HStack(spacing: 6) {
                if let hint = number.hint {
                    Label { Text(hint) } icon: { Image(systemName: "exclamationmark.triangle.fill").symbolRenderingMode(.multicolor) }.font(.callout)
                }
                TextField(title, text: $number.text).labelsHidden().accessibilityLabel("\(title), \(unit)").accessibilityHint(number.hint ?? "").multilineTextAlignment(.trailing).frame(width: 56)
                    .textFieldStyle(.roundedBorder).focused($isFocused).onSubmit { number.commit() }
                Text(unit).foregroundStyle(.secondary).frame(width: 56, alignment: .leading)
            }
        }
        .onChange(of: isFocused) { if !isFocused { number.commit() } }
        .onDisappear { number.commit() }
    }
}

/// A symbol, a title and what it means, with room for a control at the end.
struct InfoRow<Trailing: View>: View {
    /// Without one, the mark for done.
    var symbol: String?
    let title: String
    let detail: String
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(spacing: 12) {
            Group { if let symbol { Image(systemName: symbol).foregroundStyle(.secondary) } else { DoneMark() } }.font(.title2).frame(width: 30).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(detail).font(.callout).foregroundStyle(.secondary).monospacedDigit().fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 12)
            trailing
        }
        .padding(.vertical, 2)
    }
}

/// The surface of the setup, close to a section of a grouped form.
struct Card: ViewModifier {
    var isSelected = false
    @Environment(\.colorSchemeContrast) private var contrast
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        content
            .background(isSelected ? AnyShapeStyle(Color.accentColor.opacity(0.08)) : AnyShapeStyle(Color.primary.opacity(0.04)), in: shape)
            .overlay { shape.strokeBorder(isSelected ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(Color.primary.opacity(contrast == .increased ? 0.6 : 0.08)), lineWidth: isSelected ? 2 : 1) }
    }
}

extension View {
    func card(isSelected: Bool = false) -> some View { modifier(Card(isSelected: isSelected)) }
}

/// The check mark is white in light and dark mode. Without a palette, it takes the colour of what is behind it.
struct DoneMark: View {
    var body: some View { Image(systemName: "checkmark.circle.fill").symbolRenderingMode(.palette).foregroundStyle(.white, .green) }
}
