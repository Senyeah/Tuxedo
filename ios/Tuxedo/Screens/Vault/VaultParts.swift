// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI

/// A round 44 pt button at the end of a row.
struct RowIcon: View {
    var title: String
    var symbol: String
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).dynamicTypeSize(...DynamicTypeSize.xxxLarge).frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(title)
    }
}

/// Copies, and shows for a moment that it did.
struct CopyIcon: View {
    var what: String
    var text: () -> String?
    @State private var done = false

    var body: some View {
        RowIcon(title: "Copy \(what)", symbol: done ? "checkmark" : "doc.on.doc") {
            guard let text = text() else { return }
            VaultPasteboard.copy(text)
            done = true
        }
        .task(id: done) {
            guard done else { return }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            done = false
        }
    }
}

/// Text that must be read exactly. A line that breaks in a word gets a hyphen from the system, which looks like a part of a password;
/// with a zero-width space after each character it gets none.
struct ExactText: View {
    var text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(verbatim: text.map(String.init).joined(separator: "\u{200B}")).accessibilityLabel(Text(verbatim: text).speechSpellsOutCharacters(spells))
    }

    private var spells = false
    func spelled() -> ExactText { var t = self; t.spells = true; return t }
}

/// A name, its value and what can be done with it. The value goes under the name when the text is large or long.
struct ValueRow<Tools: View>: View {
    var name: String
    var value: String
    /// Sentences, which break between words.
    var prose = false
    @ViewBuilder var tools: Tools

    var body: some View {
        HStack(spacing: 4) {
            VStack(alignment: .leading, spacing: 2) {
                Text(name).font(.subheadline).foregroundStyle(.secondary)
                if prose { Text(verbatim: value) } else { ExactText(value) }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            tools
        }
        .frame(minHeight: 44)
    }
}

/// A password: dots until the person asks.
struct SecretRow: View {
    var name = "Password"
    /// nil: it is not read, or cannot be.
    var secret: String?
    @Binding var shown: Bool

    var body: some View {
        HStack(spacing: 4) {
            VStack(alignment: .leading, spacing: 2) {
                Text(name).font(.subheadline).foregroundStyle(.secondary)
                if shown, let secret {
                    ExactText(secret).spelled().font(.body.monospaced()).privacySensitive()
                } else {
                    Text(verbatim: "••••••••").accessibilityLabel("Hidden")
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            RowIcon(title: shown ? "Hide \(name)" : "Show \(name)", symbol: shown ? "eye.slash" : "eye") { shown.toggle() }
            CopyIcon(what: name) { secret }
        }
        .frame(minHeight: 44)
        .disabled(secret == nil)
    }
}

/// A field with its name, which stays when the field is full.
struct FieldRow<Field: View>: View {
    var name: String
    /// The name over the field, as at the large text sizes: a shown password needs the width.
    var stacked = false
    @ViewBuilder var field: Field
    @ScaledMetric private var column = 92.0
    @FocusState private var focused: Bool
    @Environment(\.dynamicTypeSize) private var type

    var body: some View {
        let over = stacked || type.isAccessibilitySize
        let layout = over ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4)) : AnyLayout(HStackLayout(spacing: 12))
        layout {
            Text(name).frame(minWidth: over ? nil : column, alignment: .leading).accessibilityHidden(true)
                .onTapGesture { focused = true }
            field.autocorrectionDisabled().focused($focused).accessibilityLabel(name) // a prompt takes the title's place
        }
    }
}

/// A search field only when there is something to search.
struct SearchField: ViewModifier {
    @Binding var text: String
    var on: Bool

    func body(content: Content) -> some View {
        Group { if on { content.searchable(text: $text) } else { content } }
            .onChange(of: on) { if !on { text = "" } }
    }
}

/// Small text after an orange symbol: orange text is too pale on white.
struct NoteLabel: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) { configuration.icon.foregroundStyle(.orange).accessibilityHidden(true); configuration.title }.font(.footnote)
    }
}
