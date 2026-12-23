// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI
import UniformTypeIdentifiers

/// The vault while its screens are up: the lock, and the entries without their passwords.
@MainActor
final class VaultSession: ObservableObject {
    static let shared = VaultSession()

    @Published private(set) var lock = VaultLock()
    @Published private(set) var message: String?
    @Published private(set) var entries: [VaultEntry] = []
    @Published private(set) var unreadable = false
    private var screens = 0

    private init() {
        for name in [UIApplication.didEnterBackgroundNotification, UIApplication.protectedDataWillBecomeUnavailableNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated {
                    AppLock.shared.leave()
                    VaultSession.shared.leave()
                }
            }
        }
    }

    // MARK: Lock

    func enter() {
        screens += 1
        askIfNeeded()
    }

    /// A push takes one screen away and brings another: only the last one closes the vault.
    func exit() {
        screens -= 1
        Task {
            try? await Task.sleep(nanoseconds: 400_000_000)
            if screens == 0 { leave(closed: true) }
        }
    }

    func leave(closed: Bool = false) {
        lock.leave(closed: closed)
        guard !lock.isOpen else { return }
        entries = []
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }

    func askIfNeeded() {
        #if DEBUG
        if VaultDebug.staysLocked { return }
        #endif
        if screens > 0, lock.asksByItself { ask() }
    }

    func ask() {
        message = nil
        guard let ticket = lock.ask(approved: AppLock.shared.holds()) else { return load() }
        Task {
            var outcome = await AppLock.shared.ask("the vault", reason: "Open the vault.")
            #if DEBUG
            if VaultDebug.refuses { outcome = .failed("Face ID was cancelled.") }
            #endif
            switch outcome {
            case .passed: lock.checked(ticket, passed: true)
            case .failed(let text):
                lock.checked(ticket, passed: false)
                message = text
            }
            if lock.isOpen { load() }
        }
    }

    // MARK: Entries

    func load() {
        guard lock.isOpen else { return }
        do { (entries, unreadable) = (try VaultStore.list(), false) } catch { unreadable = true }
    }

    func entry(_ id: UUID) -> VaultEntry? { entries.first { $0.id == id } }

    func secret(_ id: UUID) -> VaultSecret? { lock.isOpen ? try? VaultStore.secret(id) : nil }

    func save(_ entry: VaultEntry, _ secret: VaultSecret) -> Bool {
        guard lock.isOpen, VaultRules.problem(entry, secret) == nil else { return false }
        var e = VaultRules.cleaned(entry)
        e.modified = Date()
        guard (try? VaultStore.save(e, secret)) != nil else { return false }
        changed()
        return true
    }

    func delete(_ id: UUID) -> Bool {
        guard lock.isOpen, (try? VaultStore.delete(id)) != nil else { return false }
        changed()
        return true
    }

    private func changed() {
        load()
        KeychainStore.changed()
    }
}

enum VaultPasteboard {
    static let seconds = 60.0

    /// Not to the person's other devices, and gone after a minute.
    static func copy(_ text: String) {
        UIPasteboard.general.setItems([[UTType.utf8PlainText.identifier: text]],
                                      options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(seconds)])
        AccessibilityNotification.Announcement("Copied").post()
    }
}

/// Hides a screen of the vault until the check passes, and from the app switcher.
struct VaultCover: ViewModifier {
    /// A sheet has no bar over the cover: it needs its own way out.
    var close: (() -> Void)?
    @ObservedObject private var vault = VaultSession.shared
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        let covered = vault.lock.covers(active: scenePhase == .active)
        content
            .opacity(covered ? 0 : 1)
            .allowsHitTesting(!covered)
            .accessibilityHidden(covered)
            .overlay { if covered { cover } }
            .onAppear { vault.enter() }
            .onDisappear { vault.exit() }
            .onChange(of: scenePhase) { _, phase in
                if phase == .background {
                    AppLock.shared.leave()
                    vault.leave()
                } else if phase == .active {
                    AppLock.shared.comeBack()
                    vault.askIfNeeded()
                }
            }
    }

    private var cover: some View {
        ScrollView {
            VStack(spacing: 16) {
                Image(systemName: "key.fill").font(.largeTitle).foregroundStyle(.tint).accessibilityHidden(true)
                if vault.lock.phase == .refused || vault.lock.phase == .locked {
                    Text("The Vault Is Locked").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                    if let message = vault.message { Text(message).foregroundStyle(.secondary) }
                    WideButton("Unlock", symbol: "lock.open") { vault.ask() }.frame(maxWidth: 320)
                }
            }
            .multilineTextAlignment(.center)
            .padding(24)
            .containerRelativeFrame([.horizontal, .vertical])
        }
        .scrollBounceBehavior(.basedOnSize)
        .background(Color(.systemGroupedBackground), ignoresSafeAreaEdges: .all)
        .overlay(alignment: .topLeading) { // where the bar has Done or Cancel
            if let close { Button("Close", action: close).tuxGlass().controlSize(.large).tint(.primary).dynamicTypeSize(...DynamicTypeSize.xLarge).padding(16) }
        }
    }
}
