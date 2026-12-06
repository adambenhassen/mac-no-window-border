import Foundation
import NoBorderEngine

/// The engine that runs on the resident agent: apply/restore are 24–64-byte messages to a
/// CFMachPort source already in the app's run loop — no thread entry, no park, ~ms round
/// trips. Deferrals are the agent's own (P1c: the mode gate answers `deferred`, the wake
/// timer drains), which is the contract ScanLoop already honors: a deferred window is
/// handed back and asked for on a later scan.
///
/// The key reads are messages too (msgh_id 3003): the engine stops an app's main thread only to
/// install or remove its agent.
public final class AgentEngine: ChangeEngine {
    private final class Holder {
        let client: BlobClient
        /// The target process's start time: a holder is bound to the process, not to the
        /// pid it once named (codex review 2026-10-21 — pids are reused).
        let start: UInt64?
        var base: UInt64?
        /// When the last FAILED install was attempted (nanotime). A failed install is a fact
        /// about a moment — a busy app answers `entry-not-parked`/`entry-timed-out` (measured
        /// live 2026-10-21: iTerm and a web-app wrapper, both busy at first scan) — caching it
        /// forever locks the app out for the process's life. Retries are floored so a busy
        /// target costs one dispatched entry per floor, not one per scan.
        var failedInstallAt: TimeInterval?
        /// Install attempts so far: the stop budget ramps (2 s, then 8 s) so a hot-mained
        /// app gets a real chance to drain its queue without the first attempt ever
        /// stalling the scan loop for eight seconds.
        var attempts = 0
        /// The install refusal is the process's nature, not a moment (`isPermanentRefusal`):
        /// never retried for this process.
        var permanentlyRefused = false
        init(_ client: BlobClient, start: UInt64?) { self.client = client; self.start = start }
    }

    /// The floor on install retries against a target that refused (seconds).
    private static let installRetryFloor: TimeInterval = 2.0

    /// Whether an install refusal rules the process out for its whole life. BOOTSTRAP_NOT_PRIVILEGED
    /// (blob err 1100): an App-Sandboxed process may not `bootstrap_register` (measured 2026-10-21 on
    /// new Outlook). Every retry runs the entry again and leaves its pages mapped (a run entry is not
    /// freed — publication is not transactional), so retrying it every floor grew Outlook by ~110 MB
    /// in a day (measured 2026-10-22). `AgentInstaller.executableRefusals`: the installer's answers from
    /// the target's executable — its path or its architecture — which hold for as long as the process runs.
    static func isPermanentRefusal(failure: String?, installErr: UInt64?) -> Bool {
        installErr == 1100 || failure.map {
            AgentInstaller.executableRefusals.contains($0) || PlatformEntry.permanentRefusals.contains($0)
        } == true
    }

    /// Whether to keep a refusal for the process's life: a permanent one, on a holder bound to a known
    /// process start. Without a start, pid reuse goes unseen and the refusal would outlive its process,
    /// so it is retried like a momentary one.
    static func refusesForLife(failure: String?, installErr: UInt64?, start: UInt64?) -> Bool {
        start != nil && isPermanentRefusal(failure: failure, installErr: installErr)
    }

    /// The refusal line: the installer's reason, the blob's err when there is one, and whether the
    /// refusal is kept for the process's life.
    private func sayRefused(_ pid: pid_t, _ client: BlobClient, forLife: Bool) {
        log("engine refused \(pid): agent install refused: \(client.lastInstallFailure ?? "no report")"
            + (client.lastInstallErr.map { " err=\($0)" } ?? "")
            + (forLife ? " (not retried)" : ""))
    }

    private let lock = NSLock()
    private var holders: [pid_t: Holder] = [:]
    /// Op-result diagnostics said once per (pid, kind): the engine's deferral line says a
    /// window came back, not WHY it came back — `nil` (the transport), `deferred` (the agent's
    /// mode gate), `notFound` (the window lookup) are different failures with different fixes.
    private var saidOp: Set<String> = []
    /// Failed install attempts per pid: drives the ramped stop budget (see `holderFor`).
    private var installAttempts: [pid_t: Int] = [:]
    /// Refusals go here once per fact. The scan loop's own dedup (`ScanLoop.say`) collapses the
    /// per-cycle repeats of the same line; this is the engine speaking, as every engine does.
    private let log: (String) -> Void

    public init(log: @escaping (String) -> Void = { _ in }) { self.log = log }

    @discardableResult
    public func apply(pid: pid_t, windows: [UInt32], buttonsHidden: Bool) -> [UInt32] {
        guard let holder = holderFor(pid) else { return windows }
        var again = [UInt32]()
        for wid in windows {
            let began = Self.now()
            let status = asking(pid, holder.client) { holder.client.op(apply: true, wid: wid, buttons: buttonsHidden ? 7 : 0) }
            // The agent's op-table rows say nothing arrived; the client knows what came back.
            // Every kind is named once per (pid, kind): `nil` carries the client's stage, the
            // rest are the agent's own answers.
            let kind = status.map { String(describing: $0) }
                ?? "nil(\(holder.client.lastOpStage ?? "?"))"
            Diagnostics.debug("op apply \(pid) \(wid): \(kind) in \(Self.milliseconds(since: began)) ms")
            if saidOp.insert("\(pid) \(kind)").inserted {
                log("op result \(pid) \(wid) \(kind)")
            }
            // The change line, in the shipped engine's shape: said when the agent reports the window
            // changed, once per (pid, wid).
            if status == .applied, saidOp.insert("a \(pid) \(wid)").inserted { log("applying \(pid) \(wid)") }
            if Self.applyHandsBack(status, stage: holder.client.lastOpStage) { again.append(wid) }
        }
        // The deferral line, in the shape ScanLoop's per-batch dedup knows: the agent answered
        // `deferred` (busy target, wake timer drains) or nothing at all (the transport is not
        // talking) — said once per set, like the remote-exec engine (NativeEngine) says
        // `not-parked`.
        if !again.isEmpty {
            log("skipped (not parked) \(pid) " + again.map(String.init).joined(separator: " "))
        }
        return again
    }

    @discardableResult
    public func outline(pid: pid_t, windows: [UInt32], style: OutlineStyle?) -> [UInt32] {
        guard let holder = holderFor(pid) else { return windows }
        switch Self.outlineGate(live: holder.base != nil, outlines: holder.client.outlines) {
        case .askAgain:
            return windows   // no live agent yet (install or adoption pending): ask on a later scan
        case .unsupported:
            // A live agent adopted from an older NoBorder cannot restyle: leave its windows alone.
            if saidOp.insert("o-old \(pid)").inserted { log("outline unsupported \(pid): agent predates it") }
            return []
        case .send:
            break
        }
        var again = [UInt32]()
        for wid in windows {
            let began = Self.now()
            let status = asking(pid, holder.client) { holder.client.outline(wid: wid, style: style?.rawValue ?? 0) }
            let kind = status.map { String(describing: $0) } ?? "nil(\(holder.client.lastOpStage ?? "?"))"
            Diagnostics.debug("op outline \(style.map { "\($0)" } ?? "off") \(pid) \(wid): \(kind) in \(Self.milliseconds(since: began)) ms")
            if saidOp.insert("o \(pid) \(kind)").inserted { log("outline result \(pid) \(wid) \(kind)") }
            if Self.applyHandsBack(status, stage: holder.client.lastOpStage) { again.append(wid) }
        }
        if !again.isEmpty {
            log("skipped (not parked) \(pid) " + again.map(String.init).joined(separator: " "))
        }
        return again
    }

    enum OutlineGate: Equatable { case askAgain, unsupported, send }

    /// Whether an outline request goes to the agent. `outlines` reads the agent's manifest, which
    /// needs a live agent: before it is live (measured 2026-12-06: Telegram's adoption pending at
    /// launch) the answer is "ask again", not "too old" — that read as old and the windows were
    /// counted done, un-outlined, until the style next changed.
    static func outlineGate(live: Bool, outlines: Bool) -> OutlineGate {
        guard live else { return .askAgain }
        return outlines ? .send : .unsupported
    }

    @discardableResult
    public func restore(pid: pid_t, windows: [UInt32]) -> [UInt32] {
        guard let holder = holderFor(pid) else { return windows }
        var again = [UInt32]()
        for wid in windows {
            let began = Self.now()
            let status = asking(pid, holder.client) { holder.client.op(apply: false, wid: wid) }
            let kind = status.map { String(describing: $0) }
                ?? "nil(\(holder.client.lastOpStage ?? "?"))"
            Diagnostics.debug("op restore \(pid) \(wid): \(kind) in \(Self.milliseconds(since: began)) ms")
            if saidOp.insert("r \(pid) \(kind)").inserted {
                log("restore result \(pid) \(wid) \(kind)")
            }
            switch status {
            case .restored, .noOriginal, .applied, .unsupported, .tableFull:
                break
            case .deferred, .notFound, .superseded, .isKey, .notKey, .none:
                again.append(wid)
            }
        }
        if !again.isEmpty {
            log("skipped (not parked) \(pid) " + again.map(String.init).joined(separator: " "))
        }
        return again
    }

    /// The key state, asked of the resident agent: one message per window, answered on the app's
    /// main thread in its run loop — no thread entry, no stop. An app with no agent yet, or an
    /// agent adopted from a build that predates the read, answers nothing: the scan loop leaves
    /// those windows as they are.
    public func keyWindows(pid: pid_t, windows: [UInt32]) -> [UInt32: Bool] {
        lock.lock()
        let holder = holders[pid]
        lock.unlock()
        guard let holder, holder.base != nil, holder.client.readsKeys else { return [:] }
        var states: [UInt32: Bool] = [:]
        for wid in windows {
            let began = Self.now()
            let status = asking(pid, holder.client) { holder.client.keyRead(wid: wid) }
            let kind = status.map { String(describing: $0) } ?? "nil(\(holder.client.lastOpStage ?? "?"))"
            Diagnostics.debug("op key \(pid) \(wid): \(kind) in \(Self.milliseconds(since: began)) ms")
            // No answer: the first unanswered read waited (up to 5 s) and the client now holds this app's
            // requests (`Silence`), so the rest would answer nil at once — stop here.
            guard status != nil else { break }
            if let state = Self.keyState(status) { states[wid] = state }
        }
        return states
    }

    static func keyState(_ status: BlobClient.Status?) -> Bool? {
        switch status {
        case .isKey: return true
        case .notKey: return false
        default: return nil
        }
    }

    /// Whether an apply's answer hands the window back to the scan loop (asked again later). A final
    /// answer does not; neither does an apply the app received and left unanswered (`no-ack`): it may
    /// yet run it — a silent app keeps its agent at Quit — so the window stays ours and Quit and Off
    /// queue its restore behind it.
    static func applyHandsBack(_ status: BlobClient.Status?, stage: String?) -> Bool {
        switch status {
        case .applied, .unsupported, .tableFull, .noOriginal, .restored: return false
        case .none: return stage != "no-ack"
        case .deferred, .notFound, .superseded, .isKey, .notKey: return true
        }
    }

    /// The hung-app backoff's lines for one call into a client: `was` is the client's `silentSince`
    /// before the call, `now` after it, `at` the time after it (uptime ns). Empty when the call
    /// changed nothing.
    static func silenceLines(pid: pid_t, was: UInt64?, now: UInt64?, stage: String?, at: UInt64) -> [String] {
        func seconds(_ ns: UInt64) -> String { String(format: "%.1f", Double(ns) / 1_000_000_000) }
        let unanswered = "agent \(pid) unanswered: holding requests (\(stage ?? "?"))"
        switch (was, now) {
        case (nil, .some):
            return [unanswered]
        case let (.some(began), nil):
            return ["agent \(pid) answers again after \(seconds(at &- began)) s"]
        case let (.some(began), .some(again)) where again != began:
            // A late answer ended the silence, then the request itself went unanswered (the second
            // silence's start stands in for the late answer's moment).
            return ["agent \(pid) answers again after \(seconds(again &- began)) s", unanswered]
        default:
            return []
        }
    }

    /// One call into a client, with its silence lines said when the call changed the silence.
    private func asking<T>(_ pid: pid_t, _ client: BlobClient, _ call: () -> T) -> T {
        let was = client.silentSince
        let result = call()
        for line in Self.silenceLines(pid: pid, was: was, now: client.silentSince, stage: client.lastOpStage,
                                      at: clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) {
            log(line)
        }
        return result
    }

    /// Release everything: remove every installed agent (P1d removal: the run loop loses
    /// the source, the pages go) — except a silent app's, which is kept so the restores queued in
    /// its port run when it recovers. Windows the tracker said were applied should be restored
    /// by the caller (the quit path restores) before this runs.
    public func shutdown() {
        lock.lock()
        let all = holders
        holders.removeAll()
        lock.unlock()
        for (pid, holder) in all.sorted(by: { $0.key < $1.key }) {
            // A silent app (it left a request unanswered) keeps its agent: removal would stop its
            // main thread, and tearing the agent down would drop the restores Quit and Off just
            // queued in its port. The agent runs them when the app recovers; the next launch
            // adopts it. A silent adoption has no base yet, and its agent stays all the same.
            if holder.client.silentSince != nil {
                log("agent kept \(pid): unanswered; its queued restores run when it answers")
                continue
            }
            if let base = holder.base {
                let began = Self.now()
                holder.client.removeAgent(base: base)
                let took = Self.milliseconds(since: began)
                log(holder.client.lastRemoveFailure.map { "agent not removed \(pid): \($0) (\(took) ms)" }
                    ?? "agent removed \(pid) in \(took) ms")
            }
        }
    }

    /// Agents in the processes they were installed in, still running: installed, waiting on a
    /// queued install, refused.
    public var summary: String {
        lock.lock()
        let all = holders
        lock.unlock()
        var installed = 0, pending = 0, refused = 0
        for (pid, holder) in all where holder.start != nil && BlobClient.procStart(pid) == holder.start {
            if holder.base != nil { installed += 1 } else if holder.client.isPendingInstall { pending += 1 } else { refused += 1 }
        }
        return "agents: \(installed) installed, \(pending) pending, \(refused) refused"
    }

    /// The page base of the agent this engine drives in `pid`, nil when none is installed
    /// (diagnostics: the probe reads the agent's port and rows with it).
    public func agentBase(pid: pid_t) -> UInt64? {
        lock.lock()
        defer { lock.unlock() }
        return holders[pid]?.base
    }

    private static func milliseconds(since began: TimeInterval) -> String {
        String(format: "%.1f", (now() - began) * 1000)
    }

    /// The lifecycle line for an agent this engine now drives.
    private func sayLive(_ pid: pid_t, _ client: BlobClient, base: UInt64, took: String) {
        log("agent \(client.adopted ? "adopted" : "installed") \(pid) at 0x\(String(base, radix: 16)) in \(took) ms")
    }

    /// One client per pid; the agent installs on first use (a target that refuses the
    /// install hands its windows back — deferred, never dropped).
    /// Boot seconds, for the retry floor.
    private static func now() -> TimeInterval {
        Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1_000_000_000
    }

    private func holderFor(_ pid: pid_t) -> Holder? {
        let start = BlobClient.procStart(pid)
        lock.lock()
        if let holder = holders[pid] {
            // Pid reuse (both starts known and different): the old process is gone and its
            // agent went with it. A start we cannot read is not evidence the process died —
            // killing a working holder over a lookup hiccup would reinstall an agent whose
            // name is already registered.
            let reused = start != nil && holder.start != nil && holder.start != start
            if !reused && (holder.base != nil || holder.permanentlyRefused) {
                lock.unlock()
                return holder    // one client and one agent (or one final refusal) per process
            }
            // An install that timed out is ENQUEUED on the target's backlogged main queue and runs
            // when it drains. Keep this client (its pages persist) and poll `ready` each scan — never
            // recreate it (that would strand the enqueued entry and stack a second one). ensureAgent
            // here only reads the flag or retries the adoption (never waiting on a silent app); it does not
            // re-install. On give-up it floors the next fresh attempt. (A busy app that parks also drains, so the poll usually adopts within seconds.)
            if !reused && holder.client.isPendingInstall {
                lock.unlock()
                let began = Self.now()
                holder.base = asking(pid, holder.client) { holder.client.ensureAgent() }
                if let base = holder.base {
                    sayLive(pid, holder.client, base: base, took: Self.milliseconds(since: began))
                } else if !holder.client.isPendingInstall {
                    holder.failedInstallAt = Self.now()
                    holder.permanentlyRefused = Self.refusesForLife(
                        failure: holder.client.lastInstallFailure, installErr: holder.client.lastInstallErr,
                        start: holder.start)
                    sayRefused(pid, holder.client, forLife: holder.permanentlyRefused)
                }
                return holder
            }
            // A refused install is a fact about a moment, not the process: a busy target
            // answers `entry-not-parked`/`entry-timed-out` and parks later (measured live
            // 2026-10-21 on iTerm and a web-app wrapper). Retries — a fresh client, a fresh
            // dispatched entry — are floored; inside the floor the windows go back deferred,
            // as every deferral does.
            if !reused, let at = holder.failedInstallAt, Self.now() - at < Self.installRetryFloor {
                lock.unlock()
                return holder
            }
            holders.removeValue(forKey: pid)
            if reused {
                // A new process: its install attempts start over, and the log says why its agent
                // is installed again.
                installAttempts.removeValue(forKey: pid)
                log("agent dropped \(pid): its process exited and the pid was reused")
            }
        }
        lock.unlock()
        guard let client = BlobClient(pid: pid) else {
            log("engine refused \(pid): no task port")
            return nil
        }
        let holder = Holder(client, start: start)
        // The stop budget ramps with the pid's failed attempts (2 s, then 8 s): Chromium's
        // main queue drains the dispatched entry in bursts, and the first attempt for a
        // fresh process should never hold the serial scan loop for eight seconds.
        let attempt = installAttempts[pid] ?? 0
        let began = Self.now()
        holder.base = asking(pid, client) { client.ensureAgent(stopLimit: attempt == 0 ? 2.0 : 8.0) }
        if holder.base == nil && client.isPendingInstall {
            // Not a refusal: a timed-out install or an adopt of a busy resident agent is still in
            // flight. The pending-poll branch above keeps this client and retries; no refusal, no ramp.
            log("agent install pending \(pid): \(client.lastInstallFailure ?? "pending") after "
                + "\(Self.milliseconds(since: began)) ms")
        } else if holder.base == nil {
            installAttempts[pid] = attempt + 1
            holder.failedInstallAt = Self.now()
            holder.permanentlyRefused = Self.refusesForLife(
                failure: client.lastInstallFailure, installErr: client.lastInstallErr, start: start)
            sayRefused(pid, client, forLife: holder.permanentlyRefused)
        } else if let base = holder.base {
            installAttempts.removeValue(forKey: pid)
            sayLive(pid, client, base: base, took: Self.milliseconds(since: began))
        }
        lock.lock()
        holders[pid] = holder
        lock.unlock()
        return holder
    }
}
