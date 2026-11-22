// SPDX-License-Identifier: GPL-2.0-or-later
#if DEBUG
import SwiftUI

/// Debug builds only: launch environment and drive commands that put the New Machine assistant in a state.
///   TUX_UI_NM="system=plasma;fill=1;page=setup|customize|folders;touched=1"   the model, filled with made-up values
///   TUX_UI_NM_LIST=loading|offline|empty|bad|newer|custom                    the System page's list state
///   TUX_UI_NM_SCROLL=storage                                                 Set Up scrolls to its Storage section
///   TUX_UI_NM_FREE=BYTES                                                     a made-up free space
///   TUX_UI_ROUTE=installing:down|check|hold|wifi|internet|storage|other|disk|openapp|prep|finish|ready|stopping|
///                fail-server|fail-notfound|fail-damaged|fail-storage|fail-newer|fail-prepare
///   TUX_UI_NM_ALERT=cancel|cancel-unpack|cancel-shared                        the cancel alert over that page
/// Drive commands (TUX_UI_DRIVE): assistant, nm-system ID, nm-name TEXT, nm-user TEXT, nm-password (a made-up one, never logged),
/// nm-page setup|customize|back, nm-create, nm-close, installing NAME, keychain NAME, plan NAME, mobiledata NAME on|off, mobilelog.
/// TUX_UI_METERED=1 makes every network path metered (a Mac has none), so Wi-Fi only holds a download.
@MainActor
final class NewMachineDebug: ObservableObject {
    static let shared = NewMachineDebug()
    private static var env: [String: String] { ProcessInfo.processInfo.environment }

    /// The installing fixture to show, by key.
    @Published var installing: String?
    /// Machines the drive script made, by name, so a check can name one that was cancelled.
    static var created: [String: UUID] = [:]

    static var scrollsToStorage: Bool { env["TUX_UI_NM_SCROLL"] == "storage" }

    static var forcedFree: Int64? { env["TUX_UI_NM_FREE"].flatMap { Int64($0) } }

    static var forcedList: NewMachineList? {
        switch env["TUX_UI_NM_LIST"] {
        case "loading": return .loading
        case "offline": return .failed(title: CatalogueFailure.Kind.offline.title, hint: CatalogueFailure.Kind.offline.hint)
        case "empty": return .failed(title: CatalogueFailure.Kind.empty.title, hint: CatalogueFailure.Kind.empty.hint)
        case "bad": return .failed(title: CatalogueFailure.Kind.badData.title, hint: CatalogueFailure.Kind.badData.hint)
        case "newer": return .failed(title: CatalogueFailure.Kind.needsNewerApp.title, hint: CatalogueFailure.Kind.needsNewerApp.hint)
        case "custom": return .failed(title: CatalogueFailure(.customAddress, address: "http://192.168.1.20:8000/linux-images.json").message, hint: "")
        default: return nil
        }
    }

    /// A made-up catalogue for screenshots when the real one is not reachable.
    static func prepare(_ store: NewMachineStore) {
        guard let spec = env["TUX_UI_NM"] else { return }
        var values: [String: String] = [:]
        for part in spec.split(separator: ";") {
            let kv = part.split(separator: "=", maxSplits: 1).map(String.init)
            values[kv[0]] = kv.count > 1 ? kv[1] : ""
        }
        if values["fixture"] != nil || store.model.images.isEmpty { store.model.images = fixtureImages() }
        if let id = values["system"], let system = NewMachineSystem(rawValue: id) { store.model.choose(system) }
        if values["fill"] != nil { fill(store) }
        if values["touched"] != nil { store.touched = [.name, .user, .password, .confirm] }
        if let user = values["user"] { store.model.userName = user }
        if let name = values["name"] { store.model.rename(name) }
        if values["folder"] != nil { store.model.folders = [SharedFolder(name: "Projects", bookmark: Data([1]), displayPath: "iCloud Drive › Projects")] }
        if values["memory"] != nil { store.model.memoryText = values["memory"] ?? "4" }
        if let page = values["page"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                TuxLog.log("ui-drive", "assistant page \(page)")
                switch page {
                case "setup": store.path = [.setUp]
                case "customize": store.path = [.setUp, .customize]
                case "folders": store.path = [.setUp, .customize, .folders]
                default: break
                }
            }
        }
    }

    static func fill(_ store: NewMachineStore) {
        store.model.password = "fixture1"
        store.model.confirm = "fixture1"
    }

    static func fixtureImages() -> [LinuxImage] {
        func image(_ kind: String, _ disk: Int64, _ unpacked: Int64) -> LinuxImage {
            LinuxImage(id: "debian-\(kind)", name: "Debian 13 (\(kind))", version: "20261115", kind: kind, diskURL: URL(string: "https://example.test/\(kind)")!,
                       diskBytes: disk, diskSHA256: "", unpackedBytes: unpacked, logicalBytes: 3 << 30, firmwareURL: URL(string: "https://example.test/u-boot")!,
                       firmwareBytes: 1_506_312, firmwareSHA256: "", guestUser: "tux")
        }
        return [image("desktop", 352_426_547, 893_421_344), image("console", 239_156_970, 558_924_960)]
    }

    // MARK: The Installing fixtures

    static func lines(_ key: String) -> InstallingLines? {
        var f = InstallingModel.Facts()
        f.name = "Debian Desktop"
        f.total = 353_932_859
        f.received = 212_000_000
        f.fraction = 0.36
        f.otherName = { _ in "Debian Plasma" }
        func failure(_ kind: InstallFailure.Kind, _ bytes: Int64? = nil) -> InstallRow { .failed(InstallFailure(kind, bytes: bytes)) }
        switch key {
        case "down": f.row = .downloading(percent: 60)
        case "check": f.row = .downloading(percent: 10); f.checking = true; f.fraction = 0.64
        case "hold": f.row = .onHold(done: 212_000_000, total: 353_932_859)
        case "wifi": f.row = .waitingWiFi; f.fraction = 0
        case "internet": f.row = .waitingInternet; f.fraction = 0
        case "storage": f.row = .waitingStorage(shortBy: 1 << 30); f.fraction = 0
        case "other": f.row = .waitingOther(UUID()); f.fraction = 0
        case "disk": f.row = .waitingDisk; f.fraction = 0.65
        case "openapp": f.row = .openApp; f.fraction = 0.7
        case "prep": f.row = .preparing(percent: 45); f.fraction = 0.8
        case "finish": f.row = .finishing; f.fraction = 0.97
        case "ready": f.row = .ready
        case "stopping": f.row = .cancelling
        case "fail-server": f.row = failure(.serverStopped, 212_000_000)
        case "fail-notfound": f.row = failure(.notFound)
        case "fail-damaged": f.row = failure(.damaged)
        case "fail-storage": f.row = failure(.lowStorage, 1_400_000_000)
        case "fail-newer": f.row = failure(.needsNewerApp)
        case "fail-prepare": f.row = failure(.prepareFailed)
        default: return nil
        }
        return InstallingModel.lines(f)
    }

    static var alertKind: String? { env["TUX_UI_NM_ALERT"] }

    static func cancelInfo(_ kind: String) -> InstallCancelInfo {
        InstallCancelInfo(offered: true, halfMadeDisk: kind == "cancel-unpack", canDeleteFile: kind != "cancel-shared")
    }

    // MARK: Drive

    static func drive(_ command: String, _ arg: String, _ c: MachinesController, named: (String) -> VirtualMachine?) async -> Bool {
        let store = NewMachineStore.current
        switch command {
        case "assistant": c.showInstall = true
        case "nm-system": if let s = NewMachineSystem(rawValue: arg) { store?.model.choose(s) }
        case "nm-name": store?.model.rename(arg)
        case "nm-user": store?.model.userName = arg
        case "nm-password": if let store { fill(store) }
        case "nm-page":
            switch arg {
            case "setup": store?.path = [.setUp]
            case "customize": store?.path = [.setUp, .customize]
            default: store?.path = []
            }
        case "nm-create":
            guard let store else { TuxLog.log("ui-drive", "nm-create: no assistant is open"); break }
            if let id = await store.create() { created[store.model.machineName] = id; c.newMachineCreated(id) } else { TuxLog.log("ui-drive", "nm-create: refused") }
        case "nm-close": c.showInstall = false
        case "mobiledata": // "mobiledata NAME on|off": the Installing switch
            let w = arg.split(separator: " ").map(String.init)
            if w.count == 2, let m = named(w[0]) { LinuxInstaller.shared.setMobileData(m.id, w[1] == "on") }
        case "mobilelog": // how many installs may use mobile data now, in memory and saved
            let saved = UserDefaults.standard.stringArray(forKey: LinuxInstaller.mobileDataKey)?.count ?? 0
            TuxLog.log("ui-drive", "mobile data: \(LinuxInstaller.shared.queue.mobileOK.count) installs in the queue, \(saved) saved")
        case "installing": if let m = named(arg) { c.installing = m.id }
        case "keychain":
            if let id = named(arg)?.id ?? created[arg] {
                FirstBootSecret.logPresence(id, label: "\(arg) (machine \(named(arg) == nil ? "gone" : "listed"))")
            } else { TuxLog.log("firstboot", "item for \(arg): never made") }
        case "plan":
            if let m = named(arg) {
                let text = m.firstStart.flatMap { try? JSONEncoder().encode($0) }.flatMap { String(data: $0, encoding: .utf8) } ?? "none"
                TuxLog.log("ui-drive", "plan of \(arg): \(text)")
            }
        default: return false
        }
        return true
    }
}

/// The Installing page from fixture lines, with an optional cancel alert.
struct NewMachineInstallingFixture: View {
    let key: String
    @State private var mobile = false
    @State private var alert = NewMachineDebug.alertKind != nil
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            NewMachineInstallingBody(name: "Debian Desktop", lines: NewMachineDebug.lines(key) ?? InstallingModel.lines(InstallingModel.Facts()), desktop: true,
                                     savedPassword: true, mobileData: $mobile)
                .navigationTitle("Debian Desktop")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Hide") { dismiss() } } }
                .modifier(CancelInstallAlert(name: "Debian Desktop", info: NewMachineDebug.cancelInfo(NewMachineDebug.alertKind ?? ""), isPresented: $alert) { _ in })
        }
        .presentationDetents([.large])
    }
}

struct NewMachineDebugSheets: ViewModifier {
    @ObservedObject private var debug = NewMachineDebug.shared

    func body(content: Content) -> some View {
        content.sheet(item: Binding(get: { debug.installing.map(Key.init) }, set: { if $0 == nil { debug.installing = nil } })) { key in
            NewMachineInstallingFixture(key: key.id)
        }
    }

    struct Key: Identifiable { let id: String }
}

#Preview("System, list") {
    NavigationStack { NewMachineSystemList(model: NewMachineModel(images: NewMachineDebug.fixtureImages(), extraMB: ["plasma": 455, "xfce": 95]), list: .list) }
}

#Preview("System, loading") {
    NavigationStack { NewMachineSystemList(model: NewMachineModel(), list: .loading) }
}

#Preview("System, offline") {
    NavigationStack { NewMachineSystemList(model: NewMachineModel(), list: .failed(title: "Tuxedo cannot load the list of systems.", hint: "Check your internet connection.")) }
}

#Preview("Installing, downloading") {
    NewMachineInstallingFixture(key: "down")
}

#Preview("Installing, failed") {
    NewMachineInstallingFixture(key: "fail-storage")
}

#Preview("Installing, ready") {
    NewMachineInstallingFixture(key: "ready")
}
#endif
