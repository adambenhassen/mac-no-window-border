import Foundation

/// Where the native engine's own lines go: lines from code that has no caller's log to hand them
/// to. Warnings (`say`: a target given up on after stalled entries, a fault reply the kernel
/// refused) always reach the system log; the app also routes them into its log file, so a bug
/// report carries them. Debug lines (`debug`: every entry into an app, every agent op) go to the
/// routed sink only, and only while debug logging is on: they are one per app every few seconds.
public enum Diagnostics {
    private static let lock = NSLock()
    private static var sink: ((String) -> Void)?
    private static var debugOn = false

    /// Every later line also goes to `sink`.
    public static func route(to sink: @escaping (String) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        self.sink = sink
    }

    /// The app's "Debug logging" setting.
    public static var isDebugOn: Bool {
        get { lock.lock(); defer { lock.unlock() }; return debugOn }
        set { lock.lock(); debugOn = newValue; lock.unlock() }
    }

    static func say(_ line: String) {
        NSLog("%@", line)
        lock.lock()
        let current = sink
        lock.unlock()
        current?(line)
    }

    /// A debug line: built and written only while debug logging is on.
    public static func debug(_ line: @autoclosure () -> String) {
        lock.lock()
        let current = debugOn ? sink : nil
        lock.unlock()
        current?(line())
    }
}
