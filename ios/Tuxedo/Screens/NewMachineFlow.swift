// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI
import Combine

enum NewMachinePage: Hashable { case setUp, customize, folders }

/// What the System page shows for the list of systems.
enum NewMachineList: Equatable {
    case loading
    case list
    case failed(title: String, hint: String)
}

/// The assistant's state: the model of the two pages, the facts the model needs, and Create. Its password never leaves memory
/// except into the Keychain item.
@MainActor
final class NewMachineStore: ObservableObject {
    enum Field: Hashable { case name, user, password, confirm }

    enum Problem: Identifiable {
        case keychain, noLongerAvailable, failed(String)
        var id: String {
            switch self {
            case .keychain: return "keychain"
            case .noLongerAvailable: return "gone"
            case .failed(let s): return s
            }
        }
    }

    /// The assistant that is open now, for the DEBUG drive script.
    static weak var current: NewMachineStore?

    @Published var model: NewMachineModel
    @Published var touched = Set<Field>()
    @Published var path: [NewMachinePage] = []
    @Published var problem: Problem?
    @Published private(set) var creating = false
    @Published private(set) var storage: NewMachineModel.Storage?
    private(set) var free: Int64 = 0

    private let installer = LinuxInstaller.shared
    private let machines = Machines.shared
    private var bag = Set<AnyCancellable>()

    init() {
        var m = NewMachineModel(extraMB: Self.desktopSizes(), existingNames: Self.names(Machines.shared), suggestedRAMGB: Device.suggestedRAMGB,
                                defaultCPUs: (UserDefaults.standard.object(forKey: "tux.cpus") as? Int) ?? 4, appBuild: LinuxCatalogue.appBuild)
        m.images = Self.images(LinuxInstaller.shared.catalogue)
        model = m
        installer.$catalogue.receive(on: DispatchQueue.main).sink { [weak self] list in
            self?.model.images = Self.images(list)
            self?.model.ensureAvailable()
            self?.refreshStorage()
        }.store(in: &bag)
        installer.$queue.throttle(for: .milliseconds(500), scheduler: DispatchQueue.main, latest: true).sink { [weak self] _ in self?.refreshStorage() }.store(in: &bag)
        #if DEBUG
        NewMachineDebug.prepare(self)
        #endif
        refreshStorage()
    }

    static func images(_ catalogue: LinuxInstaller.Catalogue) -> [LinuxImage] {
        if case .loaded(let all) = catalogue { return all }
        return []
    }

    private static func names(_ machines: Machines) -> [String] { (machines.all + machines.installing + machines.missingDisk).map(\.name) }

    /// MB each desktop adds inside Linux, from the media's actions.json. Empty in a build with no media.
    private static func desktopSizes() -> [String: Int] {
        guard let url = TuxAdditions.mediaURL, let data = try? Data(contentsOf: url.appendingPathComponent("actions.json")),
              let catalogue = AdditionsCatalogue.decode(data) else { return [:] }
        var out: [String: Int] = [:]
        for d in catalogue.desktops where d.sizeMB > 0 { out[d.id] = d.sizeMB }
        return out
    }

    // MARK: The list of systems

    var list: NewMachineList {
        #if DEBUG
        if let forced = NewMachineDebug.forcedList { return forced }
        #endif
        switch installer.catalogue {
        case .none, .loading: return .loading
        case .loaded: return .list
        case .failed(let message):
            guard let failure = installer.catalogueFailure else { return .failed(title: message, hint: "") }
            if failure.kind == .customAddress { return .failed(title: failure.message, hint: "") }
            return .failed(title: failure.kind.title, hint: failure.kind.hint)
        }
    }

    /// A note over a list that stands in for a fresh one.
    var savedNote: String? {
        guard let saved = installer.catalogueOutcome?.saved else { return nil }
        return saved.because == .offline ? "The download starts when the internet returns." : "The list could not be refreshed."
    }

    func retryList() { Task { await installer.refresh() } }

    // MARK: Facts

    func refreshStorage() {
        free = (try? URL(fileURLWithPath: NSHomeDirectory()).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage ?? 0
        #if DEBUG
        if let forced = NewMachineDebug.forcedFree { free = forced }
        #endif
        guard let image = model.selected.image else { storage = nil; return }
        let next = model.storage(needed: installer.spaceNeeded(image), free: free, savedFile: LinuxDownload.haveAll(image, in: LinuxInstaller.folder))
        if next != storage { storage = next }
    }

    var canCreate: Bool { storage.map { model.canCreate(storage: $0) } ?? false }

    func touch(_ field: Field) { touched.insert(field) }

    // MARK: Create

    /// Saves the plan and the password item, then queues the install. Returns the new machine's id.
    func create() async -> UUID? {
        refreshStorage()
        guard !creating, canCreate else { touched.formUnion([.name, .user, .password, .confirm]); return nil }
        guard let image = model.selected.image, model.selected.isAvailable else { problem = .noLongerAvailable; return nil }
        creating = true
        defer { creating = false }
        await installer.waitUntilRestored()
        let id = UUID()
        do {
            try FirstBootSecret.write(model.password, machine: id, protectedByFaceID: model.plan().protectedByFaceID)
        } catch {
            TuxLog.log("firstboot", "the password item could not be saved: \(error)")
            problem = .keychain
            return nil
        }
        let m = model
        let options = LinuxInstaller.Options(name: m.machineName, ramMB: m.memoryMB ?? m.suggestedRAMGB * 1024, diskBytes: m.diskBytes(),
                                             keepDownload: m.keepDownload, id: id) { m.configure(&$0) }
        do {
            try installer.enqueue(image, options: options)
        } catch {
            FirstBootSecret.delete(id)
            problem = .failed(error.localizedDescription)
            return nil
        }
        TuxLog.log("newmachine", "created \(m.machineName): \(m.system.rawValue), plan saved, password item saved")
        model.password = ""
        model.confirm = ""
        return id
    }
}

extension MachinesController {
    /// The assistant made a machine: close it, open its page and the Installing sheet over it.
    func newMachineCreated(_ id: UUID) {
        showInstall = false
        selection = id
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self] in self?.installing = id }
    }

    /// "Add Existing Machine…" from the System page: the assistant closes, then the file picker of the list opens.
    func addExistingFromAssistant() {
        showInstall = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self] in self?.showAddExisting = true }
    }
}

/// The assistant: iPhone full-screen cover or iPad form sheet, with a stack of its own.
struct NewMachineFlow: View {
    @StateObject private var store = NewMachineStore()
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack(path: $store.path) {
            NewMachineSystemPage(store: store)
                .navigationDestination(for: NewMachinePage.self) { page in
                    switch page {
                    case .setUp: NewMachineSetUpPage(store: store)
                    case .customize: NewMachineCustomizePage(store: store)
                    case .folders: NewMachineFoldersPage(store: store)
                    }
                }
        }
        .modifier(SettingsPresenterMark(active: true)) // the walkthrough opens over the assistant
        .interactiveDismissDisabled(store.creating)
        .alert(problemTitle, isPresented: Binding(get: { store.problem != nil }, set: { if !$0 { store.problem = nil } })) {
            switch store.problem {
            case .keychain?:
                Button("Try Again") { Task { if let id = await store.create() { MachinesController.shared.newMachineCreated(id) } } }
                Button("Cancel", role: .cancel) {}
            case .noLongerAvailable?:
                Button("Choose a System") { store.path = [] }
            default:
                Button("OK", role: .cancel) {}
            }
        } message: { Text(problemMessage) }
        .onAppear { NewMachineStore.current = store }
        .onDisappear { if NewMachineStore.current === store { NewMachineStore.current = nil } }
    }

    private var problemTitle: String {
        switch store.problem {
        case .keychain?: return "Could Not Save the Password"
        case .noLongerAvailable?: return "This System Is Not Available"
        case .failed?: return "Could Not Create the Machine"
        case nil: return ""
        }
    }

    private var problemMessage: String {
        switch store.problem {
        case .keychain?: return "Try again, or set a passcode in Settings."
        case .noLongerAvailable?: return "Choose another system."
        case .failed(let text)?: return text
        case nil: return ""
        }
    }
}

/// Presents the assistant: a full-screen cover on iPhone, a form sheet on iPad.
struct NewMachinePresenter: ViewModifier {
    @ObservedObject private var c = MachinesController.shared
    @Environment(\.horizontalSizeClass) private var sizeClass

    func body(content: Content) -> some View {
        if sizeClass == .regular {
            shown(content.sheet(isPresented: $c.showInstall) { NewMachineFlow().formSheetSize() })
        } else {
            shown(content.fullScreenCover(isPresented: $c.showInstall) { NewMachineFlow() })
        }
    }

    @ViewBuilder private func shown<V: View>(_ view: V) -> some View {
        #if DEBUG
        view.modifier(NewMachineDebugSheets())
        #else
        view
        #endif
    }
}

private extension View {
    /// A tall sheet on an iPad, so Set Up shows Storage with no scroll (iOS 18 and later; earlier systems size it themselves).
    @ViewBuilder func formSheetSize() -> some View {
        if #available(iOS 18, *) { presentationSizing(.page) } else { self }
    }
}
