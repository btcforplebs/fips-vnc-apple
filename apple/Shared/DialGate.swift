/// One dial at a time. Cancel retires the dial in flight, so a route that
/// finishes after the user tapped Cancel can never open the connection and
/// send the Mac login (Tron: cancel while dialing).
struct DialGate {
    private var current: UInt64 = 0
    private var live = false

    /// A new dial; its ticket stays good until `cancel()` or the next `begin()`.
    mutating func begin() -> UInt64 {
        current &+= 1
        live = true
        return current
    }

    /// The dial goes on under a new ticket, so timers on the old one lapse.
    mutating func renew() -> UInt64 { begin() }

    /// Retire whatever dial is in flight.
    mutating func cancel() {
        live = false
        current &+= 1
    }

    /// Whether this ticket's dial may still go on.
    func admits(_ ticket: UInt64) -> Bool { live && ticket == current }
}
