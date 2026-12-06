import Darwin

/// One engine that changes windows.
///
/// `apply` and `restore` take the windows of one process in one call, because that is one stop in
/// that app's main thread: a batch is applied as one call script, so a window is never half-changed
/// by a batch that stops halfway. Nothing here returns a result — the caller is a timer, and what it
/// can do about a target it cannot reach is try again on the next scan.
/// The windowed-window outline styles (the menu's None / Dark gray / Black; System is nil). The raw
/// value is the agent op's style word: 0 takes the outline back. The menu's "None" is `hidden`: a case
/// named `none` would read as `Optional.none` (System) wherever the style is optional.
public enum OutlineStyle: UInt64, CaseIterable {
    case hidden = 1
    case gray = 2
    case black = 3
}

public protocol ChangeEngine: AnyObject {
    /// Make these windows of one process show the change, in one stop.
    ///
    /// Returns the windows the engine did **not** change and the caller should ask for again. A
    /// process whose main thread is not parked is the only normal case: the app is busy, and a
    /// window of its is deferred, never dropped — it stays as it is and is asked for on a later
    /// scan. Anything else the engine cannot use (a fault, a target with no task port, no AppKit)
    /// is reported and left alone, because asking again would ask for the same failure.
    ///
    /// The caller needs the answer, not the log line: it has already written these windows off as
    /// changed, and a window the engine never touched has to be handed back or it is never changed.
    ///
    /// `buttonsHidden` is the app's current option: applied windows show the buttons or not as it
    /// says, and a window that is already applied and needs only the option changed is applied again
    /// with the new value.
    @discardableResult
    func apply(pid: pid_t, windows: [UInt32], buttonsHidden: Bool) -> [UInt32]

    /// Put these windows of one process back, in one stop. Same contract as `apply`.
    @discardableResult
    func restore(pid: pid_t, windows: [UInt32]) -> [UInt32]

    /// Restyle (or, with nil, give back) the outline of windowed windows. Returns the windows to ask
    /// about again, as `apply` does.
    @discardableResult
    func outline(pid: pid_t, windows: [UInt32], style: OutlineStyle?) -> [UInt32]

    /// What these windows of one process answer to the app's own `isKeyWindow`, per window. The key
    /// state is not the border: it is the event that puts the border back. Apps repaint their
    /// decorations around focus transitions — AppKit's key rim comes back on focus-in, iTerm draws
    /// its outline on focus-out (measured 2026-10-20) — and the properties that store our change
    /// do not say so. A window whose key state changed since the last read is one whose decoration
    /// was just repainted.
    ///
    /// The answer is only ever about what a read saw: a busy app, an unreachable target, a process
    /// with no AppKit — all report the empty dictionary, because the caller's answer to "the read
    /// did not run" is to leave the window as it is and ask again on a later scan. The answer may be
    /// partial: a window missing from it was not read (the agent did not answer, or the window was
    /// not found), and the caller leaves it as it is.
    func keyWindows(pid: pid_t, windows: [UInt32]) -> [UInt32: Bool]

    /// Release everything held on other processes: their task ports, their scratch memory.
    func shutdown()

    /// One line about what the engine holds on other processes (agents installed, pending), for
    /// the loop's heartbeat. Empty when there is nothing to say.
    var summary: String { get }
}

extension ChangeEngine {
    public var summary: String { "" }

    /// An engine without the resident agent cannot restyle outlines: nothing to do, nothing handed back.
    @discardableResult
    public func outline(pid: pid_t, windows: [UInt32], style: OutlineStyle?) -> [UInt32] { [] }
}
