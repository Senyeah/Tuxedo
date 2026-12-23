// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI

/// A round 44 pt button at the end of a row.
struct RowIcon: View {
    var title: String
    var symbol: String
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).frame(width: 44, height: 44).contentShape(Rectangle())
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

/// A name, its value and what can be done with it. The value goes under the name when the text is large or long.
struct ValueRow<Tools: View>: View {
    var name: String
    var value: String
    @ViewBuilder var tools: Tools

    var body: some View {
        HStack(spacing: 4) {
            VStack(alignment: .leading, spacing: 2) {
                Text(name).font(.subheadline).foregroundStyle(.secondary)
                Text(value)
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
                    Text(secret).font(.body.monospaced()).speechSpellsOutCharacters().privacySensitive()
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
