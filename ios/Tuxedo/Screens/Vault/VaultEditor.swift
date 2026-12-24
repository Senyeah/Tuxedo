// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI

/// What the editor opens with: a new entry, one to change, or one from a machine.
struct VaultDraft: Identifiable {
    let id = UUID()
    var entry = VaultEntry(title: "")
    var secret = VaultSecret()
    var isNew = true

    init() {}
    init(_ entry: VaultEntry, _ secret: VaultSecret, isNew: Bool = false) { (self.entry, self.secret, self.isNew) = (entry, secret, isNew) }
}

struct VaultEditor: View {
    let draft: VaultDraft
    @State private var entry: VaultEntry
    @State private var secret: VaultSecret
    @State private var shown = false
    @State private var failed = false
    @State private var discard = false
    @State private var generates = false
    @Environment(\.dismiss) private var dismiss

    init(draft: VaultDraft) {
        self.draft = draft
        _entry = State(initialValue: draft.entry)
        _secret = State(initialValue: draft.secret)
    }

    private var problem: VaultRules.Problem? { VaultRules.problem(entry, secret) }
    private var changed: Bool { entry != draft.entry || secret != draft.secret }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    FieldRow(name: "Title") { TextField("Title", text: $entry.title, prompt: Text("Required")).textInputAutocapitalization(.words) }
                    FieldRow(name: "User Name") { TextField("User Name", text: $entry.user, prompt: Text("Optional")).textInputAutocapitalization(.never).keyboardType(.emailAddress) }
                    FieldRow(name: "Website") { TextField("Website", text: $entry.website, prompt: Text("Optional")).textInputAutocapitalization(.never).keyboardType(.URL) }
                } footer: {
                    Text("A server takes a URL such as sftp://nas.local.")
                }
                Section {
                    HStack(spacing: 4) {
                        FieldRow(name: "Password", stacked: true) {
                            Group {
                                if shown { TextField("Password", text: $secret.password, prompt: Text("Required")).font(.body.monospaced()) }
                                else { SecureField("Password", text: $secret.password, prompt: Text("Required")) }
                            }
                            .textInputAutocapitalization(.never).privacySensitive()
                        }
                        RowIcon(title: shown ? "Hide Password" : "Show Password", symbol: shown ? "eye.slash" : "eye") { shown.toggle() }
                    }
                    Button("Generate a Password…") { generates = true }
                } footer: {
                    if let text = problem?.text { warning(text) }
                }
                Section {
                    Toggle(isOn: $entry.inLinux) { RowLabel(title: "Use in Linux", subtitle: "Listed in the KDE wallet and the Secret Service") }
                }
                Section {
                    TextField("Notes", text: $secret.notes, axis: .vertical).lineLimit(3...12).accessibilityLabel("Notes")
                } footer: {
                    Text("Notes never go to Linux.")
                }
                if failed { Section { warning("The entry could not be saved. Try again.") } }
            }
            .navigationTitle(draft.isNew ? "New Entry" : "Edit Entry")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { if changed { discard = true } else { dismiss() } } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { if VaultSession.shared.save(entry, secret) { dismiss() } else { failed = true } }.disabled(problem != nil || (!changed && !draft.isNew))
                }
            }
            .navigationDestination(isPresented: $generates) {
                PasswordPage { secret.password = $0; shown = true }
            }
            .alert("Discard the Changes?", isPresented: $discard) {
                Button("Discard", role: .destructive) { dismiss() }
                Button("Cancel", role: .cancel) {}
            }
        }
        .interactiveDismissDisabled(changed)
        .modifier(VaultCover { dismiss() })
        .onDisappear { secret = VaultSecret() }
        #if DEBUG
        .task { if VaultDebug.generates { generates = true } }
        #endif
    }

    private func warning(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle.fill").labelStyle(NoteLabel()).foregroundStyle(.primary)
    }
}

/// A new password, as long and as mixed as the site wants.
struct PasswordPage: View {
    var use: (String) -> Void
    @State private var recipe = PasswordRecipe()
    @State private var word = PasswordRecipe().make()
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Form {
            Section {
                ExactText(word).spelled().font(.title3.monospaced()).privacySensitive()
                    .frame(maxWidth: .infinity, minHeight: 60, alignment: .leading)
                Button { word = recipe.make() } label: { Label("Another One", systemImage: "arrow.clockwise") }
            }
            Section {
                SettingRow(title: "Length") {
                    ValueStepper(label: "Length", value: "\(recipe.length)",
                                 canLower: recipe.length > PasswordRecipe.lengths.lowerBound, canRaise: recipe.length < PasswordRecipe.lengths.upperBound,
                                 lower: { recipe.length -= 1 }, raise: { recipe.length += 1 })
                }
                Toggle("Digits", isOn: $recipe.digits)
                Toggle("Symbols", isOn: $recipe.symbols)
            }
        }
        .navigationTitle("Password")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Use") { use(word); dismiss() } } }
        .onChange(of: recipe) { _, r in word = r.make() }
    }
}
