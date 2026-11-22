// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// The app side of the storage report: gathers what the model knows, walks the disk off the main thread, and removes what a plan chose.
@MainActor
enum StorageScan {
    static func report() async -> StorageReport {
        let machines = Machines.shared, installer = LinuxInstaller.shared
        var input = StorageInput(machinesURL: MachinePaths.root, machines: nil, documentsURL: Machines.inbox, documents: nil)
        input.records = machines.all.map { .init(id: $0.id, name: $0.name, installing: false) }
            + machines.installing.map { .init(id: $0.id, name: $0.name, installing: true) }
        input.held = installer.queue.entries.values.filter { ![.done, .cancelled].contains($0.state.phase) }.map { $0.state.image.linux }
        if case .loaded(let images) = installer.catalogue { input.known = images }
        input.installNeeded = installer.queue.spaceStillNeeded
        if let name = machines.exporting { input.exporting = [name.replacingOccurrences(of: "/", with: "-")] }
        input.freeBytes = (try? MachinePaths.root.deletingLastPathComponent().resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage ?? 0
        let walked = await StorageWalk.scan(machines: input.machinesURL, documents: input.documentsURL)
        input.machines = walked.machines
        input.documents = walked.documents
        input.unreadable = walked.unreadable
        return StorageReports.make(input)
    }
}
