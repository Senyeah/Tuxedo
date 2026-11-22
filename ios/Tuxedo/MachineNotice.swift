// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// Why a save did not happen or did not whole. The screen writes the words.
enum SaveProblem: Equatable {
    case listNotRead, wouldLoseRecords(Int), writeFailed, backupFailed
}

/// A row at the top of Machines for one job or one problem that needs a person (2-control-centre 3.3).
struct MachineNotice: Identifiable, Equatable {
    enum Kind: Equatable {
        case adding, addFailed
        case duplicating, duplicateFailed
        case exporting, exportFinished, exportFailed, exportStopped
        case listUnreadable, listRestored, recordUnreadable
        case machinesFound
        case saveFailed, folderKept
    }

    var id = UUID()
    var kind: Kind
    var machine: String?
    /// 0 to 1 for a job that runs.
    var progress: Double?
    var count: Int?
    /// Free storage in bytes, for a failure for lack of space.
    var bytes: Int64?
    /// For saveFailed.
    var problem: SaveProblem?
    /// The full message for Details.
    var detail: String?

    /// A job that runs has no button until it can be cancelled.
    var running: Bool { [.adding, .duplicating, .exporting].contains(kind) }
    var dismissable: Bool { !running }
}

/// The notices in the order they arrived. A job's notice is replaced by its result, not added to.
struct NoticeList: Equatable {
    private(set) var items: [MachineNotice] = []

    @discardableResult
    mutating func post(_ notice: MachineNotice, replacing id: UUID? = nil) -> UUID {
        if let id, let i = items.firstIndex(where: { $0.id == id }) {
            var next = notice
            next.id = id
            items[i] = next
            return id
        }
        items.append(notice)
        return notice.id
    }

    /// One notice of a kind: a second post replaces the first.
    @discardableResult
    mutating func postOnce(_ notice: MachineNotice) -> UUID {
        post(notice, replacing: items.first { $0.kind == notice.kind }?.id)
    }

    mutating func progress(_ id: UUID, _ fraction: Double) {
        guard let i = items.firstIndex(where: { $0.id == id }), items[i].running else { return }
        items[i].progress = min(max(fraction, 0), 1)
    }

    /// A job ended and leaves no notice: the owner of the job removes its own, running or not.
    mutating func remove(_ id: UUID) {
        items.removeAll { $0.id == id }
    }

    /// A running notice cannot be dismissed.
    mutating func dismiss(_ id: UUID) {
        items.removeAll { $0.id == id && $0.dismissable }
    }

    func first(_ kind: MachineNotice.Kind) -> MachineNotice? { items.first { $0.kind == kind } }
}
