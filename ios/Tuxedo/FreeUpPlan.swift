// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// What the Free Up Space sheet offers, and what a choice means. Pure: nothing is checked at the start,
/// and a machine in the Machines section is never listed.
struct FreeUpPlan: Equatable {
    /// In the order the sheet shows them.
    enum Group: String, CaseIterable { case unfinishedDownloads, savedSystemFiles, keptMachines, exports }

    struct Item: Identifiable, Equatable {
        var id: String
        var group: Group
        var name: String
        var bytes: Int64
        var date: Date?
        /// Files and folders that go.
        var urls: [URL]
        /// The only copy of a disk may be in it: a dialog asks first.
        var needsConfirmation: Bool
        /// Unfinished and saved downloads: the catalogue entry, when known.
        var image: LinuxImage?
        /// A stale `.partial` export.
        var isPartial = false
    }

    var items: [Item]
    /// How short the install queue is of space now; nil when it fits.
    var shortBy: Int64?

    var isEmpty: Bool { items.isEmpty }

    func items(in group: Group) -> [Item] { items.filter { $0.group == group } }

    /// Groups that have items, in sheet order.
    var groups: [(group: Group, items: [Item])] {
        Group.allCases.compactMap { g in
            let list = items(in: g)
            return list.isEmpty ? nil : (g, list)
        }
    }

    /// The sheet opens with nothing checked.
    var initialSelection: Set<String> { [] }

    func chosen(_ selection: Set<String>) -> [Item] { items.filter { selection.contains($0.id) } }

    /// The number on the button: "Free Up 352 MB". Ids that are not in the plan count for nothing.
    func total(_ selection: Set<String>) -> Int64 { chosen(selection).reduce(0) { $0 + $1.bytes } }

    /// The button works when at least one listed row is checked.
    func canFreeUp(_ selection: Set<String>) -> Bool { !chosen(selection).isEmpty }

    /// What the checked rows free, against the queue's shortfall: nil when the queue fits already.
    func coversShortfall(_ selection: Set<String>) -> Bool? { shortBy.map { total(selection) >= $0 } }

    struct Confirmation: Equatable {
        var title: String
        var message: String
    }

    /// A dialog when a kept machine or an export is checked. A stale `.partial` export and a download hold no only copy.
    func confirmation(_ selection: Set<String>) -> Confirmation? {
        let list = chosen(selection).filter(\.needsConfirmation)
        guard !list.isEmpty else { return nil }
        let kept = list.filter { $0.group == .keptMachines }, exports = list.filter { $0.group == .exports }
        let noun: String
        switch (kept.isEmpty, exports.isEmpty) {
        case (false, true): noun = list.count == 1 ? "kept machine" : "kept machines"
        case (true, false): noun = list.count == 1 ? "export" : "exports"
        default: noun = "items"
        }
        let title = "Delete \(list.count) \(noun)?"
        let message: String
        if kept.count == 1 && list.count == 1 {
            message = "“\(kept[0].name)” is the only copy of its disk. This cannot be undone."
        } else if kept.isEmpty {
            message = list.count == 1 ? "This deletes the exported folder “\(list[0].name)”. This cannot be undone."
                                      : "This deletes the exported folders. This cannot be undone."
        } else if exports.isEmpty {
            message = "These are the only copies of their disks. This cannot be undone."
        } else {
            message = "Some items can be the only copy of a disk. This cannot be undone."
        }
        return Confirmation(title: title, message: message)
    }

    /// Whether an item may still be deleted, against the facts at the moment of the delete.
    /// A download file a queued install or an installing machine needs is never deleted; neither is an export that is being written.
    static func stillSafe(_ item: Item, facts: StorageFacts) -> Bool {
        switch item.group {
        case .unfinishedDownloads, .savedSystemFiles:
            return !item.urls.contains { DownloadNames.belongs($0.lastPathComponent, to: facts.held) }
        case .exports:
            return !item.urls.contains {
                let name = $0.lastPathComponent
                let plain = name.hasSuffix(StorageLayout.partialSuffix) ? String(name.dropLast(StorageLayout.partialSuffix.count)) : name
                return facts.exporting.contains(name) || facts.exporting.contains(plain)
            }
        case .keptMachines:
            return true
        }
    }

    /// The plan for a report: saved files that no queued install uses, unfinished downloads that no row owns,
    /// kept machines and exports. Machines and files that are in use are not in it.
    static func make(_ report: StorageReport) -> FreeUpPlan {
        var items: [Item] = []
        for u in report.unfinished {
            items.append(Item(id: "unfinished:" + u.id, group: .unfinishedDownloads, name: u.name, bytes: u.bytes, date: u.date, urls: u.urls,
                              needsConfirmation: false, image: u.image))
        }
        for s in report.saved where !s.inUse {
            items.append(Item(id: "saved:" + s.id, group: .savedSystemFiles, name: s.name, bytes: s.bytes, date: s.date, urls: s.urls,
                              needsConfirmation: false, image: s.image))
        }
        for k in report.kept {
            items.append(Item(id: "kept:" + k.id, group: .keptMachines, name: k.name, bytes: k.bytes, date: k.date, urls: [k.url], needsConfirmation: true))
        }
        for e in report.exports {
            items.append(Item(id: "export:" + e.id, group: .exports, name: e.name, bytes: e.bytes, date: e.date, urls: [e.url],
                              needsConfirmation: !e.isPartial, isPartial: e.isPartial))
        }
        return FreeUpPlan(items: items, shortBy: report.installShortBy)
    }
}
