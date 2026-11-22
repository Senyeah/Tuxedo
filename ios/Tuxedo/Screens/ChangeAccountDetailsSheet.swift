// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI

/// Change Account Details (design 3.9d): a new name and password for the steps that are not done. Face ID asks before it opens.
struct ChangeAccountDetailsSheet: View {
    let machineName: String
    @State var userName: String
    /// Names the guest refused: blocked for this edit only.
    let blocked: Set<String>
    /// Rewrites the plan and the Keychain item; false when the Keychain refused.
    var save: (String, String) -> Bool
    @State private var password = ""
    @State private var confirm = ""
    @State private var show = false
    @State private var touched = false
    @State private var failed = false
    @Environment(\.dismiss) private var dismiss

    init(machineName: String, userName: String, blocked: Set<String> = [], save: @escaping (String, String) -> Bool) {
        self.machineName = machineName
        _userName = State(initialValue: userName)
        self.blocked = blocked
        self.save = save
    }

    private var userProblem: String? { NewMachineModel.userNameProblem(userName, image: nil, extra: blocked) }
    private var passwordProblem: String? { NewMachineModel.passwordProblem(password) }
    private var confirmProblem: String? { NewMachineModel.confirmProblem(password, confirm) }
    private var valid: Bool { userProblem == nil && passwordProblem == nil && confirmProblem == nil }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Form {
                    Section {
                        LabeledContent("User Name") {
                            TextField("User Name", text: $userName)
                                .textInputAutocapitalization(.never).autocorrectionDisabled().textContentType(.username).multilineTextAlignment(.trailing)
                        }
                        LabeledContent("Password") {
                            HStack(spacing: 8) {
                                field("Password", $password)
                                Button(show ? "Hide" : "Show") { show.toggle() }
                                    .buttonStyle(.borderless)
                                    .accessibilityLabel(show ? "Hide password" : "Show password")
                            }
                        }
                        LabeledContent("Confirm Password") { field("Confirm Password", $confirm) }
                    } footer: {
                        VStack(alignment: .leading, spacing: 6) {
                            if touched { ForEach([userProblem, passwordProblem, confirmProblem].compactMap { $0 }, id: \.self) { warning($0) } }
                            if failed { warning("Tuxedo could not save the password.") }
                        }
                    }
                }
                FirstStartBar {
                    Button {
                        touched = true
                        guard valid else { return }
                        if save(userName, password) { dismiss() } else { failed = true }
                    } label: { Text(FirstStartText.saveAndTryAgain).frame(maxWidth: .infinity) }
                        .tuxProminent()
                }
            }
            .navigationTitle(FirstStartText.changeTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
            .onDisappear { password = ""; confirm = "" } // nothing typed stays in the view
        }
    }

    @ViewBuilder private func field(_ title: String, _ text: Binding<String>) -> some View {
        Group {
            if show { TextField(title, text: text).textInputAutocapitalization(.never).autocorrectionDisabled() } else { SecureField(title, text: text) }
        }
        .textContentType(.newPassword)
        .multilineTextAlignment(.trailing)
    }

    private func warning(_ text: String) -> some View {
        Label { Text(text).foregroundStyle(.primary) } icon: { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
            .font(.footnote)
            .accessibilityLabel("Warning, \(text)")
    }
}
