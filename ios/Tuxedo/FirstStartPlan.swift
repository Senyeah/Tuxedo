// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// What the person chose in New Machine for the first start, kept on the machine record. It never holds the password
/// (that is the Keychain item, FirstBootSecret). Decoding never throws: a record with a bad plan still loads.
struct FirstStartPlan: Codable, Equatable, Hashable {
    /// The desktop Linux installs at the first start. The Tuxedo desktop image has its own, so it is `none`.
    enum Desktop: String, Codable { case none, plasma, xfce }

    enum Status: String, Codable { case pending, running, done, failed, skipped }

    /// One step of the first-start job (the ids are the agent's, AdditionsJob).
    struct Step: Codable, Equatable, Hashable {
        var id: String
        var status: Status = .pending
        var attempts = 0
        /// The last failure code the guest sent.
        var code: String?
    }

    static let accountStep = "user.setup"
    static let hostNameStep = "hostname.set"
    static let desktopStep = "desktop.install"

    var userName: String
    var hostName: String
    var desktop: Desktop
    /// The screen signs in as this account with no password.
    var signInAutomatically: Bool
    /// The Keychain item asks for Face ID or the passcode.
    var protectedByFaceID: Bool
    var created: Date
    var steps: [Step]

    init(userName: String, hostName: String, desktop: Desktop = .none, signInAutomatically: Bool = true, protectedByFaceID: Bool = true,
         created: Date = Date()) {
        self.userName = userName
        self.hostName = hostName
        self.desktop = desktop
        self.signInAutomatically = signInAutomatically
        self.protectedByFaceID = protectedByFaceID
        self.created = created
        steps = Self.initialSteps(desktop: desktop)
    }

    static func initialSteps(desktop: Desktop) -> [Step] {
        var ids = [accountStep, hostNameStep]
        if desktop != .none { ids.append(desktopStep) }
        return ids.map { Step(id: $0) }
    }

    /// Some step has not finished.
    var isOpen: Bool { steps.contains { $0.status != .done && $0.status != .skipped } }

    enum CodingKeys: String, CodingKey { case userName, hostName, desktop, signInAutomatically, protectedByFaceID, created, steps }

    init(from decoder: Decoder) throws {
        let c = try? decoder.container(keyedBy: CodingKeys.self)
        userName = c.flatMap { Self.value(String.self, $0, .userName) } ?? "tux"
        hostName = c.flatMap { Self.value(String.self, $0, .hostName) } ?? ""
        desktop = c.flatMap { Self.value(String.self, $0, .desktop) }.flatMap(Desktop.init(rawValue:)) ?? .none
        signInAutomatically = c.flatMap { Self.value(Bool.self, $0, .signInAutomatically) } ?? true
        protectedByFaceID = c.flatMap { Self.value(Bool.self, $0, .protectedByFaceID) } ?? true
        created = c.flatMap { Self.value(Date.self, $0, .created) } ?? Date(timeIntervalSince1970: 0)
        steps = c.flatMap { Self.steps($0) } ?? Self.initialSteps(desktop: desktop)
    }

    private static func value<T: Decodable>(_ type: T.Type, _ c: KeyedDecodingContainer<CodingKeys>, _ key: CodingKeys) -> T? {
        (try? c.decodeIfPresent(type, forKey: key)) ?? nil
    }

    private struct Lossy: Decodable {
        let step: Step?
        init(from decoder: Decoder) throws { step = try? Step(from: decoder) }
    }

    /// Each bad step is left out; missing key or a value that is not a list gives nil.
    private static func steps(_ c: KeyedDecodingContainer<CodingKeys>) -> [Step]? {
        guard let items = value([Lossy].self, c, .steps) else { return nil }
        return items.compactMap(\.step)
    }
}
