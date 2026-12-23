// SPDX-License-Identifier: GPL-2.0-or-later

/// A generated password. Letters are always in it, and at least one of each kind that is on.
struct PasswordRecipe: Equatable {
    static let lengths = 8...64
    static let small = "abcdefghijkmnopqrstuvwxyz", big = "ABCDEFGHJKLMNPQRSTUVWXYZ", digit = "23456789" // no l, I, O, 0, 1
    static let symbol = "!#$%&*+-=?@_"

    var length = 20
    var digits = true
    var symbols = true

    private var kinds: [String] { [Self.small, Self.big] + (digits ? [Self.digit] : []) + (symbols ? [Self.symbol] : []) }

    func make() -> String {
        var rng = SystemRandomNumberGenerator()
        return make(using: &rng)
    }

    func make<R: RandomNumberGenerator>(using rng: inout R) -> String {
        let n = min(max(length, Self.lengths.lowerBound), Self.lengths.upperBound)
        let all = Array(kinds.joined())
        // Whole tries, not one of each kind put in place: every allowed password stays equally likely.
        while true {
            let word = String((0..<n).map { _ in all.randomElement(using: &rng)! })
            if kinds.allSatisfy({ kind in word.contains { kind.contains($0) } }) { return word }
        }
    }
}
