// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// The app side of the storage report: gathers what the model knows, walks the disk off the main thread, and removes what a plan chose.
@MainActor
enum StorageScan {
    /// What decides now whether a file is in use: the queue, installing machine records, exports under way.
    static func facts() -> StorageFacts {
        let installer = LinuxInstaller.shared, machines = Machines.shared
        var facts = StorageFacts()
        facts.held = installer.queue.entries.values.filter { ![.done, .cancelled].contains($0.state.phase) }.map { $0.state.image.linux }
        facts.held += machines.installing.compactMap { $0.install?.image.linux }
        if let name = machines.exporting { facts.exporting = [name.replacingOccurrences(of: "/", with: "-")] }
        return facts
    }

    /// The queue is rebuilt after launch, and facts are read after the walk, so a file is not offered for a download that is about to restart.
    static func report() async -> StorageReport {
        let installer = LinuxInstaller.shared, machines = Machines.shared
        await installer.waitUntilRestored()
        var input = StorageInput(machinesURL: MachinePaths.root, machines: nil, documentsURL: Machines.inbox, documents: nil)
        let walked = await StorageWalk.scan(machines: input.machinesURL, documents: input.documentsURL)
        input.machines = walked.machines
        input.documents = walked.documents
        input.unreadable = walked.unreadable
        let facts = facts()
        input.held = facts.held
        input.exporting = facts.exporting
        input.records = machines.all.map { .init(id: $0.id, name: $0.name, installing: false) }
            + machines.installing.map { .init(id: $0.id, name: $0.name, installing: true) }
        var known: [LinuxImage] = []
        if case .loaded(let images) = installer.catalogue { known += images }
        if let saved = CatalogueStore.read(), case .success(let parsed) = LinuxCatalogue.parse(saved.json, base: CatalogueSource.builtIn, appBuild: .max) { known += parsed.images }
        input.known = known
        input.installNeeded = installer.queue.spaceStillNeeded
        input.freeBytes = (try? MachinePaths.root.deletingLastPathComponent().resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage ?? 0
        return StorageReports.make(input)
    }

    /// Deletes plan items. Facts are read and the files go in one step on the main actor, so the queue cannot start a download between the two.
    /// Returns the bytes freed and the ids it left alone because they are in use now.
    @discardableResult
    static func freeUp(_ items: [FreeUpPlan.Item]) -> (freed: Int64, skipped: [String]) {
        let result = StorageWalk.remove(items, facts: facts())
        LinuxInstaller.shared.downloadsRemoved()
        return result
    }

    /// Like `freeUp`, but each file removal runs off the main actor. Per item: the facts are read on the main actor,
    /// and the check and the removal follow in one step (`StorageWalk.remove`), so each item is checked right before its delete.
    static func freeUpOffMain(_ items: [FreeUpPlan.Item], progress: (Int) -> Void = { _ in }) async -> (freed: Int64, skipped: [String]) {
        var freed: Int64 = 0
        var skipped: [String] = []
        for (n, item) in items.enumerated() {
            let facts = facts()
            let r = await Task.detached(priority: .utility) { StorageWalk.remove([item], facts: facts) }.value
            freed += r.freed
            skipped += r.skipped
            progress(n + 1)
        }
        LinuxInstaller.shared.downloadsRemoved()
        return (freed, skipped)
    }
}
