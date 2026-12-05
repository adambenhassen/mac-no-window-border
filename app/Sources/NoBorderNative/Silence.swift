import Darwin

/// One client's backoff from an app that stopped answering (hung-app backoff, 2026-12-05). The scan
/// loop is serial: a request to a hung app waits out its full ACK (5 s) or handshake (5 s) wait, and
/// every other app waits behind it (measured 2026-10-24: one hung app stretched scans from 1 s to
/// 3–8 s for minutes). After one unanswered wait the client sends that app nothing that waits until
/// it answers late — the reply port holds the answer to the request it left, or to a probe.
struct Silence: Equatable {
    /// The first recheck, 10 s after the app went quiet; each probe doubles the interval up to
    /// `maxRecheck`. A probe is sent without waiting: its answer is a late answer like any other.
    static let firstRecheck: UInt64 = 10_000_000_000
    static let maxRecheck: UInt64 = 300_000_000_000

    /// When the app left its first wait unanswered (uptime ns); nil while it answers.
    private(set) var since: UInt64?
    /// When the next probe is due.
    private(set) var recheckAt: UInt64 = 0
    private(set) var interval: UInt64 = Silence.firstRecheck
    /// Windows whose restore is already queued in this silence: Quit and Off restore every applied
    /// window, and each is sent once, without waiting.
    private(set) var queuedRestores: Set<UInt32> = []

    enum Step: Equatable {
        /// Not silent, or the app answered late: send and wait as usual.
        case proceed
        /// A restore not yet queued in this silence: send it with a 0 s send timeout, no wait.
        case queueRestore
        /// Answer nil at once; send nothing.
        case hold
        /// The recheck is due: send a probe without waiting (a HELLO, or a planted agent's key
        /// read), answer nil, and move the next recheck out.
        case probe
    }

    /// What a request does now. A restore never takes the recheck: it is queued once instead.
    func step(lateAnswer: Bool, isRestore: Bool, wid: UInt32, now: UInt64) -> Step {
        guard since != nil, !lateAnswer else { return .proceed }
        if isRestore { return queuedRestores.contains(wid) ? .hold : .queueRestore }
        return now >= recheckAt ? .probe : .hold
    }

    /// A wait ended with no answer: silence begins. While already silent nothing waits (only the
    /// adopt path's HELLO can), and a second unanswered wait changes nothing.
    mutating func unanswered(at now: UInt64) {
        guard since == nil else { return }
        since = now
        interval = Self.firstRecheck
        recheckAt = now &+ interval
    }

    /// A probe went out: the next one is twice as far away, capped.
    mutating func probed(at now: UInt64) {
        interval = min(interval * 2, Self.maxRecheck)
        recheckAt = now &+ interval
    }

    /// The app answered: the silence ends and its state clears.
    mutating func answered() { self = Silence() }

    mutating func queued(_ wid: UInt32) { queuedRestores.insert(wid) }

    /// Whether a failed send or receive means the app is not answering: a timed-out send (the
    /// agent's queue is full) or a timed-out receive. An immediate error (a dead port: the app or
    /// its agent is gone) is not silence.
    static func means(_ kr: Int32) -> Bool {
        kr == MACH_SEND_TIMED_OUT || kr == MACH_RCV_TIMED_OUT
    }
}
