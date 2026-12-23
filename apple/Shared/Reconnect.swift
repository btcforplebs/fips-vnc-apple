import Foundation

/// How often a dropped session may be dialed again by itself. Pure, tested.
struct Reconnect {
    /// Seconds before each try; after the last one only the user can go on.
    static let delays: [TimeInterval] = [1, 2, 4, 8, 15]
    /// A session that lived this long earns a fresh set of tries. A link that
    /// comes up and dies at once does not, so it can't dial forever.
    static let steady: TimeInterval = 30

    private(set) var used = 0
    static var limit: Int { delays.count }

    /// The wait before the next try, or nil when they are used up.
    mutating func next() -> TimeInterval? {
        guard used < Self.delays.count else { return nil }
        defer { used += 1 }
        return Self.delays[used]
    }

    /// The session dropped after being up for `lived` seconds.
    mutating func dropped(after lived: TimeInterval) {
        if lived >= Self.steady { used = 0 }
    }
}
