// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// Chooses one presentation surface for the running guest. An external accessory
/// cannot keep presenting after its owning session's device surface has gone.
/// Order: a wired external screen, then a remote screen (an iPad over the link), then the device.
struct DisplayTargetSelection {
    enum Role { case device, external, remote }

    private struct Target {
        let id: UUID
        let role: Role
    }

    private var targets: [Target] = []

    var selected: UUID? {
        guard let device = targets.last(where: { $0.role == .device }) else { return nil }
        return targets.last(where: { $0.role == .external })?.id
            ?? targets.last(where: { $0.role == .remote })?.id
            ?? device.id
    }

    var selectedRole: Role? {
        guard let selected else { return nil }
        return targets.first(where: { $0.id == selected })?.role
    }

    /// The phone shows no picture and acts as the pad: for a wired screen and for a remote one.
    var isExternal: Bool {
        guard let role = selectedRole else { return false }
        return role != .device
    }

    var isRemote: Bool { selectedRole == .remote }

    /// A display is connected to the phone itself (wired or wireless): sound may go there too.
    var hasPhoneDisplay: Bool { targets.contains { $0.role == .external } }

    mutating func connect(_ id: UUID, role: Role) {
        // A layout refresh must not change which of two overlapping surfaces wins.
        guard !targets.contains(where: { $0.id == id }) else { return }
        targets.append(Target(id: id, role: role))
    }

    mutating func disconnect(_ id: UUID) {
        targets.removeAll { $0.id == id }
    }
}
