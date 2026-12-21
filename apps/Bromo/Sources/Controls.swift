import SwiftUI

/// The surface shared by everything somebody types into or chooses from.
///
/// Drawn here rather than left to the system's bezel, which is opaque and sits on a glass sheet like
/// a sticker. One fill, one hairline, and the tint only while the control has the keyboard.
private struct ControlSurface: ViewModifier {
    let focused: Bool
    let cornerRadius: CGFloat

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        content
            .background(shape.fill(Color.primary.opacity(focused ? 0.10 : 0.06)))
            .overlay(
                shape.strokeBorder(
                    focused ? AnyShapeStyle(.tint) : AnyShapeStyle(Color.primary.opacity(0.14)),
                    lineWidth: focused ? 1.5 : 1)
            )
            .animation(.smooth(duration: 0.15), value: focused)
    }
}

extension View {
    /// Dress a plain text field as this app's own, for a caller that owns the focus itself.
    func inputSurface(focused: Bool, height: CGFloat = 36) -> some View {
        self
            .padding(.horizontal, 12)
            .frame(height: height)
            .modifier(ControlSurface(focused: focused, cornerRadius: 10))
    }
}

/// A text field, with room at its trailing edge for something that answers what was typed.
struct InputField<Trailing: View>: View {
    let placeholder: String
    @Binding var text: String
    var height: CGFloat = 36
    @ViewBuilder var trailing: () -> Trailing

    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 8) {
            TextField(placeholder, text: $text)
                .textFieldStyle(.plain)
                .focused($focused)
            trailing()
        }
        .inputSurface(focused: focused, height: height)
        // The whole surface takes the click, not only the line of text inside it.
        .contentShape(Rectangle())
        .onTapGesture { focused = true }
    }
}

extension InputField where Trailing == EmptyView {
    init(_ placeholder: String, text: Binding<String>, height: CGFloat = 36) {
        self.init(placeholder: placeholder, text: text, height: height) { EmptyView() }
    }
}

/// One choice out of a few, shown closed as what is chosen.
struct ChoiceMenu<Value: Hashable>: View {
    let options: [Value]
    @Binding var selection: Value
    let title: (Value) -> String

    var body: some View {
        Menu {
            Picker("", selection: $selection) {
                ForEach(options, id: \.self) { option in
                    Text(title(option)).tag(option)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            HStack(spacing: 8) {
                Text(title(selection))
                    .fontWeight(.medium)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .frame(height: 30)
            .modifier(ControlSurface(focused: false, cornerRadius: 9))
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
    }
}
