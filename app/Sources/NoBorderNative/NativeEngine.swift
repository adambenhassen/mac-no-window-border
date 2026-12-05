import NoBorderEngine
import Darwin

/// What one call in one target produced: the outcome of the run, and the word the script handed back
/// (nil for a script that writes none, and for a run that did not finish).
public struct CallOutcome: Equatable {
    public var result: RunResult
    public var word: UInt64?

    public init(result: RunResult, word: UInt64?) {
        self.result = result
        self.word = word
    }
}

/// The changes, made inside the app's own main thread in one stop: no outline/shadow, square
/// corners, no titlebar rim, and — when the app's option asks — the window buttons hidden.
///
/// The engine decides *what* a batch of windows becomes — one call script per batch, so a window is
/// never half-changed — and what is said about each outcome. Running that script in a live process
/// is the runner's job, which keeps the decisions testable without a task port: the debugger
/// entitlement does not reach the test bundle.
public final class NativeEngine: ChangeEngine {
    public typealias Log = (String) -> Void

    /// One call script, in one process.
    public protocol Runner {
        func run(_ script: RemoteScript, in pid: pid_t) -> CallOutcome
        /// Drop everything held on other processes.
        func shutdown()
    }

    private let runner: Runner
    private let log: Log
    /// Whether each process we have asked has an application object. A process without one is refused
    /// for good: it has no AppKit windows, and the generated code would answer it with nothing at
    /// all — a window that looks half-changed and a log line that says it was applied.
    private var appKit: [pid_t: Bool] = [:]

    public init(runner: Runner, log: @escaping Log) {
        self.runner = runner
        self.log = log
    }

    /// The engine that talks to real processes.
    public convenience init(log: @escaping Log) {
        self.init(runner: ProcessRunner(), log: log)
    }

    @discardableResult
    public func apply(pid: pid_t, windows: [UInt32], buttonsHidden: Bool) -> [UInt32] {
        change(.applied(windowNumbers: windows, buttonsHidden: buttonsHidden), pid: pid, windows: windows,
               verb: "applying")
    }

    @discardableResult
    public func restore(pid: pid_t, windows: [UInt32]) -> [UInt32] {
        change(.restored(windowNumbers: windows), pid: pid, windows: windows, verb: "restoring")
    }

    public func keyWindows(pid: pid_t, windows: [UInt32]) -> [UInt32: Bool] {
        let batch = windows.map(String.init).joined(separator: " ")
        guard !windows.isEmpty else { return [:] }
        guard let known = appKit[pid] else {
            let probe = runner.run(.appKitProbe(), in: pid)
            // A read that did not run answers nothing — unlike a change that did not run, which
            // hands its windows back: a read asks, a change acts.
            guard probe.result == .ok else { _ = report(probe, pid: pid, windows: windows, verb: "reading"); return [:] }
            let isAppKit = (probe.word ?? 0) != 0
            appKit[pid] = isAppKit
            guard isAppKit else {
                log("skipped (not AppKit) \(pid) \(batch)")
                return [:]
            }
            return keyWindows(pid: pid, windows: windows)   // now known: ask the windows
        }
        guard known else {
            log("skipped (not AppKit) \(pid) \(batch)")
            return [:]
        }
        let outcome = runner.run(.keyStateRead(windowNumbers: windows), in: pid)
        guard outcome.result == .ok else { _ = report(outcome, pid: pid, windows: windows, verb: "reading"); return [:] }
        guard let word = outcome.word else {
            log("engine failed \(pid) \(batch): no result word")
            return [:]
        }
        // One answer bit per window, packed by the generator walking the list: window i of the
        // batch sits at bit `count-1-i`. An entry that ran answered every window it was given.
        let count = windows.count
        var states: [UInt32: Bool] = [:]
        for (i, wid) in windows.enumerated() {
            states[wid] = word & (1 << UInt64(count - 1 - i)) != 0
        }
        return states
    }

    public func shutdown() {
        appKit.removeAll()
        runner.shutdown()
    }

    deinit { shutdown() }

    @discardableResult
    private func change(_ script: RemoteScript, pid: pid_t, windows: [UInt32], verb: String) -> [UInt32] {
        let batch = windows.map(String.init).joined(separator: " ")
        guard !windows.isEmpty else { return [] }   // an empty batch is not a stop in someone's thread
        guard let known = appKit[pid] else {
            let probe = runner.run(.appKitProbe(), in: pid)
            guard probe.result == .ok else { return report(probe, pid: pid, windows: windows, verb: verb) }
            let isAppKit = (probe.word ?? 0) != 0
            appKit[pid] = isAppKit
            guard isAppKit else {
                log("skipped (not AppKit) \(pid) \(batch)")
                return []
            }
            return change(script, pid: pid, windows: windows, verb: verb)   // now known: make the change
        }
        guard known else {
            log("skipped (not AppKit) \(pid) \(batch)")
            return []
        }
        return report(runner.run(script, in: pid), pid: pid, windows: windows, verb: verb)
    }

    /// The one place that decides what a run means. A change that happened is named by what it is
    /// (`applying`/`restoring`); a target we could not use is named by why, and is left for the
    /// next scan; anything else is the engine's own failure.
    ///
    /// A run that did not happen because the app was busy hands its whole batch back: the app will
    /// park, and the window is ours to change when it does. Every other refusal is left as it is —
    /// a faulting call, a target we cannot reach, a process with no application object will answer
    /// the same way next time, and the log says so once.
    @discardableResult
    private func report(_ outcome: CallOutcome, pid: pid_t, windows: [UInt32], verb: String) -> [UInt32] {
        let batch = windows.map(String.init).joined(separator: " ")
        switch outcome.result {
        case .ok:
            log("\(verb) \(batch)")
            return []
        case .notParked:
            log("skipped (not parked) \(pid) \(batch)")
            return windows
        case .faulted:
            log("engine failed \(pid) \(batch)")
            return []
        case .timedOut:
            log("engine failed \(pid) \(batch): no completion flag")
            return []
        case .failed(let reason):
            log("engine failed \(pid) \(batch): \(reason)")
            return []
        }
    }
}

/// Runs call scripts in real processes: one task port and one executor per pid, kept between batches,
/// and the target's main thread read fresh for every run — the park check is about right now.
final class ProcessRunner: NativeEngine.Runner {
    private struct Target {
        let task: TargetTask
        let executor: RemoteExecutor
    }

    private var targets: [pid_t: Target] = [:]
    /// Addresses in the shared cache are the same for every process in one boot, so this is resolved
    /// once.
    private var addresses = AddressTable.current()

    func run(_ script: RemoteScript, in pid: pid_t) -> CallOutcome {
        guard let addresses = addresses else { return CallOutcome(result: .failed("no addresses"), word: nil) }
        guard let target = target(for: pid) else {
            return CallOutcome(result: .failed("task port denied for \(pid)"), word: nil)
        }
        guard let main = target.task.mainThread() else {
            return CallOutcome(result: .failed("no main thread"), word: nil)
        }
        let (result, _) = target.executor.run(script, on: main, addresses: addresses)
        let writesWord = script.appKitProbe || script.keyStateRead
        return CallOutcome(result: result, word: writesWord ? target.executor.lastResultWord : nil)
    }

    func shutdown() {
        for target in targets.values {
            target.executor.releaseScratch()
            target.task.close()
        }
        targets.removeAll()
    }

    private func target(for pid: pid_t) -> Target? {
        if let known = targets[pid] { return known }
        guard let task = try? TargetTask(pid: pid) else { return nil }
        let target = Target(task: task, executor: RemoteExecutor(task: task))
        targets[pid] = target
        return target
    }
}
