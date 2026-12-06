import Foundation

/// The client side of the resident agent, in-process: HELLO, handshake, op, ACK — the
/// noborder-tool protocol, no separate process. The receive rights are allocated HERE and
/// registered in bootstrap; `bootstrap_register` is a MIG call that transfers the right, so
/// the name the agent's `bootstrap_look_up` answers is a target-space send right pointing at
/// our receive port — the agent's ACKs land on it, and the client never touches the target's
/// port namespace (the P1a rendezvous shape, proven by the tool).
///
/// The sender thread is transplanted from the tool verbatim (the loopback warm-up, the
/// `thread_swap_mach_voucher` round trip, and the literal-size message rebuild in the C
/// closure are measured shape factors for the send's kr on macOS 15.6 — the tool's header
/// comment is the record; do not "clean up" without re-measuring).
public final class BlobClient: @unchecked Sendable {
    public enum Status: UInt64 {
        case applied = 1, restored, notFound, deferred, superseded, unsupported, tableFull, noOriginal
        /// The key read's answers (msgh_id 3003, agent version 2).
        case isKey, notKey
    }

    public let pid: pid_t
    private let task: TargetTask
    private var rzSend: mach_port_name_t = 0
    private let toolRcv: mach_port_name_t
    /// Per client, not per process: a client must never skip its HELLO on another client's
    /// session of the same agent (0 stays the planted path's session).
    private let helloToken = UInt64.random(in: 1...UInt64.max)

    /// This client completed a HELLO and no request has gone unanswered since. With the agent's
    /// tokenSlot still holding `helloToken`, the session is ours and a request skips the HELLO.
    private var helloDone = false

    static func reusesSession(helloDone: Bool, agentToken: UInt64?, ours: UInt64) -> Bool {
        helloDone && agentToken == ours
    }

    /// Whether an adopt attempt's failure stage proves the recorded agent gone: its name unregistered
    /// in both namespaces, or its port dead. Anything else is no evidence — the attempt is busy.
    static func provesGone(stage: String) -> Bool {
        stage == "rz-not-found" || stage == "hello-send=\(MACH_SEND_INVALID_DEST)"
    }

    /// Whether a recorded process start proves the pid reused: recorded (non-zero — an install that
    /// could not read it writes 0) and different from the live one. Unknown otherwise: the
    /// rendezvous decides (a stale name answers rz-not-found).
    static func startProvesReuse(recorded: UInt64, live: UInt64) -> Bool {
        recorded != 0 && recorded != live
    }

    /// The token of the session the agent last registered: read through the task port, no stop.
    private var agentToken: UInt64? {
        agentBase.flatMap { task.readWord(at: $0 &+ UInt64(AgentBlob.pageSize + AgentBlob.tokenSlot)) }
    }

    /// Whether the agent's live session is this client's.
    private var sessionLive: Bool {
        Self.reusesSession(helloDone: helloDone, agentToken: agentToken, ours: helloToken)
    }

    /// The hung-app backoff (2026-12-05, `Silence`): set when a wait for this client's app ended
    /// with no answer.
    private var silence = Silence()

    /// When this client's app stopped answering (uptime ns); nil while it answers. The engine says
    /// the transitions.
    public var silentSince: UInt64? { silence.since }

    /// Receive everything waiting on the reply port, without waiting. An ACK (3010) or a handshake
    /// (2003) means the app has run something sent before it went quiet. Every message is destroyed
    /// (a handshake carries a send right; `mach_msg_destroy` never touches the receive port).
    /// At most 64 messages per pass.
    private func drainLateAnswers() -> Bool {
        var any = false
        for _ in 0..<64 {
            var buf = [UInt8](repeating: 0, count: 128)
            let (kr, id) = buf.withUnsafeMutableBytes { b -> (Int32, Int32) in
                let header = b.bindMemory(to: mach_msg_header_t.self).baseAddress!
                let kr = mach_msg(header, MACH_RCV_MSG | MACH_RCV_TIMEOUT, 0, 128, toolRcv, 0, 0)
                guard kr == KERN_SUCCESS else { return (kr, 0) }
                let id = header.pointee.msgh_id
                mach_msg_destroy(header)
                return (kr, id)
            }
            guard kr == KERN_SUCCESS else { return any }
            if id == 3010 || id == 2003 { any = true }
        }
        return any
    }

    /// A HELLO with no wait when the agent's session is another client's (bootstrap agents only): the
    /// agent registers ours when it runs it, so ops queued behind it pass its session gate. False when
    /// that HELLO was needed and could not be queued: an op sent now would be dropped at the gate.
    private func reclaimSessionWithoutWaiting() -> Bool {
        guard !planted, agentToken != helloToken else { return true }
        return connectAgent() && sendHello(timeout: 0) == KERN_SUCCESS
    }

    // The shape-magic sender: one raw thread created before any target work, sending bytes we
    // build with literal sizes and handing back the kr (the tool's pattern verbatim).
    /// The sender thread's share of the client: the hand-off semaphores and the stop flag. The
    /// thread retains the link, never the client, so a dropped client deinits and its deinit ends
    /// the thread. (The thread used to hold the client and wait on `go` forever: every client the
    /// engine replaced leaked its thread and ports — ~5,000 from one refused app in 6.5 h,
    /// 2026-10-29 log.)
    private final class SenderLink {
        let go = DispatchSemaphore(value: 0)
        let done = DispatchSemaphore(value: 0)
        /// Set by the client's deinit before it signals `go`: the thread exits instead of sending.
        var stop = false
        /// The client, unretained. The thread reads it only between `go` and `done`, while the
        /// client method that signalled `go` holds the client in `done.wait()`.
        var client: UnsafeMutableRawPointer?
    }
    private let link = SenderLink()
    fileprivate var krOut: Int32 = -1
    fileprivate var sendBytes: [UInt8] = []
    fileprivate var isOp = false
    /// The op's msgh_id: 3001 apply, 3002 restore (the blob branches the op's verb on the id).
    fileprivate var opId: UInt32 = 3001
    fileprivate var opMode: UInt32 = 0
    fileprivate var opGen: UInt64 = 0
    fileprivate var opWid: UInt64 = 0
    fileprivate var opButtons: UInt64 = 0
    /// Planted (sandbox) op: carry a reply port and session 0; the bootstrap op carries no reply
    /// port (the agent keeps its HELLO-registered port) and the HELLO token as the session.
    fileprivate var opPlanted = false
    fileprivate var opReply: mach_port_name_t = 0
    fileprivate var opSession: UInt64 = 0
    /// The next send's timeout (ms): 2000, or 0 for a restore or probe sent to a silent app (a full
    /// queue drops it rather than wait). Every send sets it.
    fileprivate var sendTimeout: mach_msg_timeout_t = 2000
    fileprivate var sendRemote: mach_port_name_t = 0   // warm-up: loopback; sends: the agent
    fileprivate var agentRemote: mach_port_name_t = 0
    fileprivate let toolService: String
    private var targetBs: mach_port_name_t = 0

    /// Open the target and the tool side of the rendezvous: task port, tool receive port
    /// registered where the agent looks it up. The agent's service is looked up later
    /// (`connectAgent`) — it exists only once the agent is installed, and the installer
    /// (not this client) installs it: `ensureAgent` follows this init.
    public init?(pid: pid_t) {
        self.pid = pid
        guard let task = try? TargetTask(pid: pid) else { return nil }
        self.task = task
        var bs: mach_port_name_t = 0
        guard task_get_special_port(mach_task_self_, 4, &bs) == KERN_SUCCESS else { return nil }
        // A check only: connectAgent takes its own reference when it needs the name.
        mach_port_deallocate(mach_task_self_, bs)
        guard task_get_special_port(task.port, 4, &targetBs) == KERN_SUCCESS else { return nil }
        var toolRcv: mach_port_name_t = 0
        guard mach_port_allocate(mach_task_self_, mach_port_right_t(MACH_PORT_RIGHT_RECEIVE), &toolRcv) == KERN_SUCCESS else {
            if targetBs != 0 { mach_port_deallocate(mach_task_self_, targetBs) }   // no deinit before every property is set
            return nil
        }
        guard mach_port_insert_right(mach_task_self_, toolRcv, toolRcv, mach_msg_type_name_t(MACH_MSG_TYPE_MAKE_SEND)) == KERN_SUCCESS else {
            mach_port_mod_refs(mach_task_self_, toolRcv, mach_port_right_t(MACH_PORT_RIGHT_RECEIVE), -1)
            if targetBs != 0 { mach_port_deallocate(mach_task_self_, targetBs) }
            return nil
        }
        self.toolRcv = toolRcv
        // HELLO v2: the agent reads the service name from the HELLO, not from a pid convention,
        // so the name is unique per client (the ns suffix) — a client made after a shutdown
        // never meets its own old registration. (bootstrap_delete is not an exported symbol on
        // this OS; dlsym of it answers NULL — measured 2026-10-21 — so there is nothing to
        // unregister and nothing to collide with.)
        self.toolService = "com.noborder.tool.\(getpid()).\(clock_gettime_nsec_np(CLOCK_UPTIME_RAW))"
        // Registration is deferred to connectAgent: the agent looks the name up in ITS OWN
        // namespace, so the service goes in the namespace the agent's rz name lives in —
        // the target's private bootstrap for installed agents (the tool's pattern; the
        // agent answered no handshake when the name sat in ours, measured 2026-10-21).
        // A failed thread start leaves every property set, so Swift runs deinit: it frees toolRcv and
        // targetBs and signals a link no thread waits on.
        guard startSender() else { return nil }
    }

    deinit {
        // End the sender thread: it wakes, sees `stop` and exits. No send is in flight — every
        // send is waited on by the method that asked for it.
        link.stop = true
        link.go.signal()
        // The reply port: its send right, then its receive right — the port itself. An agent that
        // still holds a send right to it sees a dead port, as after NoBorder quits.
        mach_port_deallocate(mach_task_self_, toolRcv)
        mach_port_mod_refs(mach_task_self_, toolRcv, mach_port_right_t(MACH_PORT_RIGHT_RECEIVE), -1)
        if targetBs != 0 { mach_port_deallocate(mach_task_self_, targetBs) }
        if rzSend != 0 { mach_port_deallocate(mach_task_self_, rzSend) }
        if plantedCtrlSend != 0 { mach_port_deallocate(mach_task_self_, plantedCtrlSend) }
        if let p = pending, p.ctrlSend != 0 { mach_port_deallocate(mach_task_self_, p.ctrlSend) }   // a pending planted install's right
    }

    /// Resolve the agent's rendezvous name: installed agents register it in the target's
    /// private bootstrap. The tool's order: own namespace first, then the target's.
    /// The service name from THIS client's install (the installer's per-install nonce prefix).
    /// An agent installed by the tool/probe under the pid convention is not this client's
    /// agent; each install is addressed by the name its own installer generated.
    private var rzService: String?
    /// The bootstrap namespaces this client's reply service is registered in. A name registers once
    /// per namespace — a second bootstrap_register of it answers BOOTSTRAP_NAME_IN_USE (1101,
    /// measured 2026-12-05) — while an adopt retry looks the agent up again, in either namespace.
    private var registeredIn: Set<mach_port_name_t> = []
    private func connectAgent() -> Bool {
        if agentRemote != 0 { return true }
        guard let serviceName = rzService else { lastOpStage = "no-install"; return false }
        var rz: mach_port_name_t = 0
        var bs: mach_port_name_t = 0
        guard task_get_special_port(mach_task_self_, 4, &bs) == KERN_SUCCESS else {
            lastOpStage = "own-bootstrap"; return false
        }
        // The reference this call took: the process keeps its own (`bootstrap_port`), so the name
        // stays valid for the look-up and the registration below.
        defer { mach_port_deallocate(mach_task_self_, bs) }
        var ns = bs
        let ownKr = Self.lookUp(bs, serviceName, &rz)
        if ownKr != 0 {
            ns = targetBs
            let kr = targetBs == 0 ? -1 : Self.lookUp(targetBs, serviceName, &rz)
            guard kr == 0 else {
                // BOOTSTRAP_UNKNOWN_SERVICE (1102, measured 2026-12-05) in both namespaces: the name is
                // not registered — the agent is gone. Any other failure says nothing about the agent.
                lastOpStage = ownKr == 1102 && kr == 1102 ? "rz-not-found" : "rz-lookup-kr=\(ownKr)/\(kr)"
                return false
            }
        }
        if !registeredIn.contains(ns) {
            let regKr = toolService.withCString({ Self.register(ns, $0, toolRcv) })
            guard regKr == 0 else {
                mach_port_deallocate(mach_task_self_, rz)
                lastOpStage = "register-kr=\(regKr)"
                return false
            }
            registeredIn.insert(ns)
        }
        agentRemote = rz
        rzSend = rz
        sendRemote = rz
        return true
    }

    // bootstrap C functions, dlsym'd (the tool's pattern: bare imports).
    private typealias LookFn = @convention(c) (mach_port_name_t, UnsafePointer<Int8>, UnsafeMutablePointer<mach_port_name_t>) -> Int32
    private typealias RegFn = @convention(c) (mach_port_name_t, UnsafePointer<Int8>, mach_port_name_t) -> Int32
    nonisolated(unsafe) private static let lookUp: LookFn =
        unsafeBitCast(dlsym(dlopen(nil, RTLD_LAZY), "bootstrap_look_up")!, to: LookFn.self)
    nonisolated(unsafe) private static let register: RegFn =
        unsafeBitCast(dlsym(dlopen(nil, RTLD_LAZY), "bootstrap_register")!, to: RegFn.self)

    private func startSender() -> Bool {
        let sender: @convention(c) (UnsafeMutableRawPointer) -> UnsafeMutableRawPointer? = { raw in
            typealias SwapFn = @convention(c) (mach_port_name_t, mach_port_name_t, UnsafeMutablePointer<mach_port_name_t>) -> Int32
            // The references the round trip's two mach_thread_self() calls take, released when
            // the thread ends — else its port name outlives it as a dead name (measured 2026-12-05).
            var selfRefs = 0
            if let sw = dlsym(dlopen(nil, RTLD_LAZY), "thread_swap_mach_voucher").map({ unsafeBitCast($0, to: SwapFn.self) }) {
                var v: mach_port_name_t = 0
                _ = sw(mach_thread_self(), mach_port_name_t(MACH_PORT_NULL), &v)
                var back: mach_port_name_t = 0
                _ = sw(mach_thread_self(), v, &back)
                selfRefs = 2
            }
            let link = Unmanaged<SenderLink>.fromOpaque(raw).takeRetainedValue()   // the thread's own
            while true {
                link.go.wait()
                if link.stop { break }   // the client's deinit
                // The client only inside this block — its reference ends before `done` releases
                // the caller, so the client's last release never happens on this thread.
                do {
                    let me = Unmanaged<BlobClient>.fromOpaque(link.client!).takeUnretainedValue()
                    let token = me.helloToken
                    // Read the request INSIDE the loop: `connectAgent` sets the destination after
                    // this thread starts (deferring registration to the agent's namespace), and an
                    // op's fields are written per call — a pre-loop capture sends everything to
                    // port 0 in HELLO shape (measured 2026-10-21: agent toolPort stayed 0).
                    let rz = me.sendRemote
                    let isOp = me.isOp
                    let opId = me.opId
                    let mode = me.opMode
                    let gen = me.opGen
                    let wid = me.opWid
                    let buttons = me.opButtons
                    var m = me.sendBytes
                    func p32(_ at: Int, _ v: UInt32) { for i in 0..<4 { m[at + i] = UInt8((v >> (8 * i)) & 0xff) } }
                    func p64(_ at: Int, _ v: UInt64) { for i in 0..<8 { m[at + i] = UInt8((v >> (8 * i)) & 0xff) } }
                    if isOp {
                        // Planted: bits 0x1413 (remote COPY_SEND, local MAKE_SEND) + the reply port at
                        // 12, so the agent ACKs back to us; bootstrap: bits 19, no reply port.
                        let bits: UInt32 = me.opPlanted ? 0x1413 : 19
                        p32(0, bits); p32(4, 64); p32(8, rz); p32(20, opId)
                        if me.opPlanted { p32(12, me.opReply) }
                        p64(24, gen); p64(32, wid); p64(40, UInt64(mode)); p64(48, buttons); p64(56, me.opSession)
                        me.krOut = m.withUnsafeMutableBytes { b in
                            mach_msg(b.bindMemory(to: mach_msg_header_t.self).baseAddress!,
                                     MACH_SEND_MSG | MACH_SEND_TIMEOUT, 64, 0,
                                     mach_port_name_t(MACH_PORT_NULL), me.sendTimeout, 0)
                        }
                    } else {
                        p32(0, 19); p32(4, 96); p32(8, rz); p32(20, 2004); p64(24, token)
                        // A finite send timeout, not MACH_MSG_TIMEOUT_NONE: this runs on the ScanLoop
                        // queue, and a HELLO to a busy target whose agent is not draining its port would
                        // otherwise block the queue forever — a quit then deadlocks on ScanLoop's
                        // queue.sync and the whole app freezes (measured 2026-10-22: scan stuck, 0% CPU,
                        // SIGTERM ignored). On timeout hello() fails, the window defers and retries.
                        me.krOut = m.withUnsafeMutableBytes { b in
                            mach_msg(b.bindMemory(to: mach_msg_header_t.self).baseAddress!,
                                     MACH_SEND_MSG | MACH_SEND_TIMEOUT, 96, 0,
                                     mach_port_name_t(MACH_PORT_NULL), me.sendTimeout, 0)
                        }
                    }
                }
                link.done.signal()
            }
            // The thread ends — give back the voucher round trip's thread references.
            let thread = pthread_mach_thread_np(pthread_self())
            for _ in 0..<selfRefs { mach_port_deallocate(mach_task_self_, thread) }
            return nil
        }
        link.client = Unmanaged.passUnretained(self).toOpaque()
        var tid: pthread_t? = nil
        let retained = Unmanaged.passRetained(link)   // the thread's own retain
        guard pthread_create(&tid, nil, sender, retained.toOpaque()) == 0, let tid else {
            retained.release()
            return false
        }
        pthread_detach(tid)   // its stack goes when it exits
        // The loopback warm-up in HELLO shape (the tool's measured sequence, kept verbatim):
        // a local self-allocated port, not the agent.
        var ldst: mach_port_name_t = 0
        guard mach_port_allocate(mach_task_self_, mach_port_right_t(MACH_PORT_RIGHT_RECEIVE), &ldst) == KERN_SUCCESS else { return true }
        guard mach_port_insert_right(mach_task_self_, ldst, ldst, mach_msg_type_name_t(MACH_MSG_TYPE_MAKE_SEND)) == KERN_SUCCESS else {
            mach_port_mod_refs(mach_task_self_, ldst, mach_port_right_t(MACH_PORT_RIGHT_RECEIVE), -1)
            return true
        }
        sendBytes = [UInt8](repeating: 0, count: 96)
        isOp = false
        sendRemote = ldst
        link.go.signal(); link.done.wait()
        sendRemote = agentRemote
        mach_port_destroy(mach_task_self_, ldst)
        return true
    }

    /// Install the agent once per process; answers the pages' base for removal (the
    /// installer owns them; `removeAgent` frees them).
    private var agentBase: UInt64?
    /// Sandbox rendezvous: set when the agent was installed with a controller-planted port (a
    /// sandboxed target that could not bootstrap_register). `op()` then drives the planted channel
    /// instead of HELLO + bootstrap lookup.
    private var planted = false
    private var plantedCtrlSend: mach_port_name_t = 0
    /// A timed-out install whose dispatched entry is still ENQUEUED on a backlogged target's main
    /// queue (a busy Electron app). It runs when the queue drains; we keep the pages and poll `ready`
    /// on later scans, then adopt — rather than re-installing, which would stack another enqueued
    /// entry. A give-up leaks the pages (a late entry could still run into them), bounded to one
    /// region per target that never drains.
    private var pending: (base: UInt64, service: String, planted: Bool,
                          ctrlSend: mach_port_name_t, err: UInt64?)?
    private var pendingPolls = 0
    private static let maxPendingPolls = 40   // ~40 scans (≥40 s) for the queue to drain, then give up
    /// Whether an enqueued install is still being polled: the engine keeps this client (and its
    /// pages) across scans instead of recreating it, so the poll can see the entry finally run.
    public var isPendingInstall: Bool { pending != nil || adoptBusy }
    private func ready(at base: UInt64) -> Bool {
        task.readWord(at: base &+ UInt64(AgentBlob.pageSize + AgentBlob.readySlot)) == 1
    }
    /// Whether this client drives an agent a prior (or crashed) controller left resident, adopted
    /// from the registry, rather than one it installed itself. Its base is real (from the record), so
    /// it tears down normally — the adoption just avoids a second install.
    public private(set) var adopted = false
    /// A recorded agent answered its name but not the HELLO handshake — alive but busy. Keep retrying
    /// adoption on later scans; NEVER install a second agent while this is set (a busy helper is not an
    /// absent one — reinstalling would duplicate it). `isPendingInstall` keeps the engine polling.
    private var adoptBusy = false
    private var adoptPolls = 0
    /// The kernel's start time for a live pid in MICROSECONDS (sec*1e6+usec); nil when the pid is gone.
    /// Seconds alone are not unique under pid reuse, so the registry keys on the finer value.
    /// `proc_pidinfo(PROC_PIDTBSDINFO)` is the API that actually fills `proc_bsdinfo` (a `sysctl`
    /// KERN_PROC reads a `kinfo_proc`, a different struct — that is why it must not be used here).
    /// `AgentEngine` binds its holders to the process with it too.
    public static func procStart(_ pid: Int32) -> UInt64? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        let n = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
        guard n == size else { return nil }
        return UInt64(info.pbi_start_tvsec) &* 1_000_000 &+ UInt64(info.pbi_start_tvusec)
    }
    /// Why the last adopt attempt ended as it did (diagnostics).
    public private(set) var lastAdoptReason: String?
    private enum AdoptResult { case adopted(UInt64); case absent; case busy }
    /// Try to adopt the agent recorded for this process. `.adopted` when it answers a HELLO (drive it,
    /// no second install). `.absent` when there is no record, the pid was reused, its name no longer
    /// resolves, or its port is dead (a failed SEND that did not time out) — the agent is gone, so the
    /// record is dropped and the caller installs fresh. `.busy` when the handshake did not complete,
    /// or the SEND timed out on the agent's full queue — the helper is alive but backlogged, so the
    /// caller must retry, never reinstall. While the app is silent (`Silence`) a retry never waits.
    private func attemptAdopt() -> AdoptResult {
        guard let rec = AgentRegistry.record(for: pid) else { lastAdoptReason = "no-record"; return .absent }
        // An unreadable start is no evidence the process changed (AgentEngine.holderFor reads it the
        // same way): busy. Only a different start proves the pid reused.
        guard let live = Self.procStart(pid) else { lastAdoptReason = "busy:start-unreadable"; return .busy }
        guard !Self.startProvesReuse(recorded: rec.start, live: live) else {
            lastAdoptReason = "start-mismatch rec=\(rec.start) live=\(live)"
            AgentRegistry.remove(pid: pid); return .absent
        }
        rzService = rec.service
        agentBase = rec.base
        // Hung-app backoff: once the agent left a HELLO unanswered, ask again only without waiting.
        // A late answer means the app answers again (the HELLO below is then quick); a due recheck
        // sends a HELLO with no wait; otherwise the agent is still busy, at once.
        if silence.since != nil {
            if drainLateAnswers() {
                silence.answered()
            } else {
                let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
                if silence.step(lateAnswer: false, isRestore: false, wid: 0, now: now) == .probe {
                    silence.probed(at: now)
                    let connected = connectAgent()
                    let gone = connected ? Self.provesGone(stage: "hello-send=\(sendHello(timeout: 0))")
                                         : Self.provesGone(stage: lastOpStage ?? "")
                    if gone {
                        // The name no longer resolves or its port is dead: the silent agent is gone,
                        // and its silence with it. Absent: the caller installs fresh.
                        forgetAgent()
                        silence = Silence()
                        lastAdoptReason = "absent:silent-probe"
                        AgentRegistry.remove(pid: pid)
                        return .absent
                    }
                }
                forgetAgent()
                lastAdoptReason = "busy:silent"
                return .busy
            }
        }
        if hello() { adopted = true; lastInstallFailure = nil; lastAdoptReason = "adopted"; return .adopted(rec.base) }
        let stage = lastOpStage ?? ""
        forgetAgent()
        // Gone only on proof (`provesGone`); anything else — no handshake, a full queue, a local
        // registration or look-up error — is alive-but-busy: retried, never reinstalled over.
        guard Self.provesGone(stage: stage) else { lastAdoptReason = "busy:\(stage)"; return .busy }
        lastAdoptReason = "absent:\(stage)"
        AgentRegistry.remove(pid: pid)
        return .absent
    }

    /// Drop an adopt attempt's look-up: the next attempt resolves the name again.
    private func forgetAgent() {
        rzService = nil; agentBase = nil
        if agentRemote != 0 { mach_port_deallocate(mach_task_self_, agentRemote) }
        agentRemote = 0; rzSend = 0; sendRemote = 0
    }
    /// Record a successful bootstrap install so a later controller can adopt this agent instead of
    /// stacking a second one. Best-effort; a registry that cannot be written just loses the barrier.
    private func recordInstall(base: UInt64, service: String) {
        AgentRegistry.put(AgentRecord(pid: pid, start: Self.procStart(pid) ?? 0, service: service, base: base))
    }
    /// The installer's refusal reason from the last `ensureAgent` (nil on success), for the
    /// engine's refusal line: which preflight refused is the news.
    public private(set) var lastInstallFailure: String?
    /// The blob's own `err` from the last install whose entry ran but did not publish ready (nil
    /// otherwise): the engine tells a refusal that is the process's nature from a busy moment.
    public private(set) var lastInstallErr: UInt64?
    /// The install's stop budget: the dispatched entry runs as a block on the target's main
    /// QUEUE, and hot-mained apps (Chromium drains it in bursts, measured live 2026-10-21:
    //  `entry-timed-out` at 2 s three for three while a plain parked entry landed in 0.8 ms)
    /// need a longer one. The engine ramps it per retry so the serial scan loop never opens
    /// at the big budget.
    @discardableResult
    public func ensureAgent(stopLimit: TimeInterval = 2.0) -> UInt64? {
        if let base = agentBase { return base }
        // Poll a timed-out install: its entry was enqueued on a backlogged target and may have run
        // since. Adopt when `ready` is published; never re-install while polling (that stacks
        // entries); give up after a bound, leaking the pages (a late entry could still run).
        if let p = pending {
            if ready(at: p.base) {
                agentBase = p.base
                planted = p.planted
                plantedCtrlSend = p.ctrlSend
                if p.planted { sendRemote = p.ctrlSend } else { rzService = p.service }
                pending = nil
                lastInstallFailure = nil
                if !p.planted { recordInstall(base: p.base, service: p.service) }
                return p.base
            }
            pendingPolls += 1
            if pendingPolls >= Self.maxPendingPolls {
                lastInstallErr = p.err
                lastInstallFailure = "pending-giveup"
                if p.ctrlSend != 0 { mach_port_deallocate(mach_task_self_, p.ctrlSend) }   // the client owns it until adopted
                pending = nil
                return nil
            }
            lastInstallFailure = "pending"
            return nil
        }
        // Barrier against a second install: a record for this pid means a prior controller (or this one
        // before an unclean restart) left a bootstrap agent resident. Adopt it rather than install a
        // second agent that would stack another observer in the target. A busy helper is retried, never
        // reinstalled; only a proven-absent agent (no record / dead port / name gone) falls through.
        if adoptBusy || AgentRegistry.record(for: pid) != nil {
            switch attemptAdopt() {
            case .adopted(let base):
                adoptBusy = false; adoptPolls = 0
                return base
            case .busy:
                // A silent app (it left a HELLO unanswered) costs nothing to keep asking — the attempt
                // never waits — so it does not use up the polls: giving up would hand the app to a
                // fresh client, whose first HELLO waits again.
                adoptBusy = true
                if silence.since == nil { adoptPolls += 1 }
                if adoptPolls >= Self.maxPendingPolls { adoptBusy = false; lastInstallFailure = "adopt-giveup"; return nil }
                lastInstallFailure = "adopt-pending"
                return nil
            case .absent:
                adoptBusy = false; adoptPolls = 0   // fall through to a fresh install
            }
        }
        // Test hook: force the planted (sandbox) rendezvous against a non-sandboxed target, which
        // would otherwise take the bootstrap path on its first install. Offline proof only.
        if ProcessInfo.processInfo.environment["NOBORDER_FORCE_PLANT"] != nil {
            let planted = AgentInstaller(task: task).install(pid: UInt64(pid), stopLimit: stopLimit, plantPort: true)
            lastInstallFailure = planted.failure
            if planted.failure == nil, let pr = planted.report, pr.ready == 1, pr.ctrlSend != 0 {
                agentBase = pr.base
                self.planted = true
                plantedCtrlSend = pr.ctrlSend
                sendRemote = pr.ctrlSend
                return pr.base
            }
            if let c = planted.report?.ctrlSend, c != 0 { mach_port_deallocate(mach_task_self_, c) }   // not adopted: release
            lastInstallErr = planted.report?.err
            lastInstallFailure = planted.failure ?? "planted-entry-not-ready"
            return nil
        }
        let install = AgentInstaller(task: task).install(pid: UInt64(pid), stopLimit: stopLimit)
        lastInstallFailure = install.failure
        lastInstallErr = nil
        if install.failure == nil, let report = install.report, report.ready == 1 {
            agentBase = report.base
            if report.ctrlSend != 0 {   // the platform route: always planted
                planted = true
                plantedCtrlSend = report.ctrlSend
                sendRemote = report.ctrlSend
            } else {
                rzService = report.serviceName
                recordInstall(base: report.base, service: report.serviceName)
            }
            return report.base
        }
        // Busy target: the entry is enqueued but has not run within the budget. Keep the pages and
        // poll `ready` on later scans; do not re-install.
        if let report = install.report, report.result == .timedOut {
            pending = (report.base, report.serviceName, report.ctrlSend != 0, report.ctrlSend, nil)
            pendingPolls = 0
            lastInstallFailure = "pending"
            return nil
        }
        // Sandboxed target (blob err 1100 = BOOTSTRAP_NOT_PRIVILEGED): the bootstrap rendezvous can
        // never complete. Retry with a controller-planted receive port (CFMachPortCreateWithPort, no
        // bootstrap). iTerm and other non-sandboxed apps never reach this — their first install is
        // ready, so their proven path is untouched.
        if install.failure == nil, install.report?.err == 1100 {
            let planted = AgentInstaller(task: task).install(pid: UInt64(pid), stopLimit: stopLimit, plantPort: true)
            if planted.failure == nil, let pr = planted.report, pr.ready == 1, pr.ctrlSend != 0 {
                agentBase = pr.base
                self.planted = true
                plantedCtrlSend = pr.ctrlSend
                sendRemote = pr.ctrlSend
                return pr.base
            }
            // Planted entry enqueued on a backlogged sandboxed target: keep the pages + the planted
            // send and poll, like the bootstrap case.
            if let pr = planted.report, pr.result == .timedOut, pr.ctrlSend != 0 {
                pending = (pr.base, pr.serviceName, true, pr.ctrlSend, 1100)
                pendingPolls = 0
                lastInstallFailure = "pending"
                return nil
            }
            // Couldn't plant either — still a sandboxed give-up: keep err 1100 so the engine marks
            // it permanent (no retry spam / page leak, the reason for the permanent-refusal rule).
            if let c = planted.report?.ctrlSend, c != 0 { mach_port_deallocate(mach_task_self_, c) }   // not adopted: release
            lastInstallErr = 1100
            lastInstallFailure = planted.failure ?? "planted-entry-not-ready"
            return nil
        }
        if let report = install.report { lastInstallErr = report.err }
        // The READY boundary (codex review 2026-10-21): the pages existing is not the
        // agent being live — accept only the entry's published ready=1.
        lastInstallFailure = install.failure ?? "entry-not-ready:\(install.report.map { String(describing: $0.result) + "@0x" + String($0.base, radix: 16) } ?? "no-report")"
        return nil
    }

    /// Register this session with the agent (HELLO + the COMPLEX handshake).
    public func hello() -> Bool {
        helloDone = false
        guard connectAgent() else {
            Diagnostics.debug("agent hello \(pid) failed: \(lastOpStage ?? "?")")
            return false
        }
        let sent = sendHello(timeout: 2000)
        guard sent == KERN_SUCCESS else {
            lastOpStage = "hello-send=\(sent)"
            if Silence.means(sent) { silence.unanswered(at: clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) }
            Diagnostics.debug("agent hello \(pid) failed: \(lastOpStage ?? "?")")
            return false
        }
        // The handshake, within 5 s. A late ACK (3010) — a request the app ran after it went quiet —
        // can arrive first: skip it rather than fail the HELLO on it (`handshake-bad id=3010`).
        var buf = [UInt8](repeating: 0, count: 128)
        var kr: Int32 = MACH_RCV_TIMED_OUT
        let t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        while true {
            let leftMs = (5_000_000_000 - min(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t0, 5_000_000_000)) / 1_000_000
            guard leftMs > 0 else { break }
            let slice = mach_msg_timeout_t(min(500, leftMs))
            buf = [UInt8](repeating: 0, count: 128)
            kr = buf.withUnsafeMutableBytes { b in
                mach_msg(b.bindMemory(to: mach_msg_header_t.self).baseAddress!,
                         MACH_RCV_MSG | MACH_RCV_TIMEOUT, 0, 128, toolRcv, slice, 0)
            }
            let lateAck = kr == KERN_SUCCESS
                && buf.withUnsafeBytes({ $0.loadUnaligned(fromByteOffset: 20, as: Int32.self) }) == 3010
            if kr == KERN_SUCCESS && !lateAck { break }
            if lateAck { buf.withUnsafeMutableBytes { mach_msg_destroy($0.bindMemory(to: mach_msg_header_t.self).baseAddress!) } }
            if kr != KERN_SUCCESS && kr != MACH_RCV_TIMED_OUT { break }
            kr = MACH_RCV_TIMED_OUT
        }
        guard kr == KERN_SUCCESS else {
            lastOpStage = "handshake-rcv=\(kr)"
            if Silence.means(kr) { silence.unanswered(at: clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) }
            Diagnostics.debug("agent hello \(pid) failed: \(lastOpStage ?? "?")")
            return false
        }
        // The COMPLEX handshake (the tool's `ToolHandshake` verbatim): header(24), port
        // descriptor at 24–39 (count, name, pads, disposition, type), token at 40.
        let (id, token) = buf.withUnsafeMutableBytes { b -> (Int32, UInt64) in
            let fields = (b.loadUnaligned(fromByteOffset: 20, as: Int32.self),
                          b.loadUnaligned(fromByteOffset: 40, as: UInt64.self))
            mach_msg_destroy(b.bindMemory(to: mach_msg_header_t.self).baseAddress!)   // its send right
            return fields
        }
        guard id == 2003 && token == helloToken else {
            lastOpStage = "handshake-bad id=\(id) token=0x" + String(token, radix: 16)
            Diagnostics.debug("agent hello \(pid) failed: \(lastOpStage ?? "?")")
            return false
        }
        helloDone = true
        silence.answered()
        Diagnostics.debug("agent hello \(pid): session \(String(helloToken, radix: 16))")
        return true
    }

    /// Send the HELLO: the token at 24 and, HELLO v2, the service name at 32 (the agent looks it up
    /// in its own namespace and answers the COMPLEX handshake there). Answers the send's kr.
    private func sendHello(timeout: mach_msg_timeout_t) -> Int32 {
        sendBytes = [UInt8](repeating: 0, count: 96)
        isOp = false
        withUnsafeBytes(of: helloToken) { sendBytes.replaceSubrange(24..<32, with: $0) }
        let nameBytes = Array(toolService.utf8)
        sendBytes.replaceSubrange(32..<(32 + nameBytes.count), with: nameBytes)
        sendTimeout = timeout
        link.go.signal(); link.done.wait()
        return krOut
    }

    /// Where the last failed op stopped: the engine's diagnostic says which link broke —
    /// the HELLO/handshake, the op send (kr), or the ACK wait. nil = the last op answered.
    public private(set) var lastOpStage: String?

    /// One apply (`apply`) or restore op for the window, answered by its gen-matched ACK. nil = no
    /// answer; `.deferred` is a real answer: usually the row is pending and the agent completes it
    /// through its wake timer; a nested deferral has no row, and the engine asks again on a later
    /// scan.
    public func op(apply: Bool, wid: UInt32, buttons: UInt64 = 0) -> Status? {
        request(id: apply ? 3001 : 3002, mode: apply ? 1 : 2, wid: wid, buttons: buttons)
    }

    /// The window-outline op (3004): style 0 gives the outline back, 1–3 = none / gray / black.
    public func outline(wid: UInt32, style: UInt64) -> Status? {
        request(id: 3004, mode: 4, wid: wid, buttons: style)
    }

    /// Whether the agent restyles outlines: manifest version 3 or later (an agent adopted from 4.3
    /// is version 2 and would drop the request).
    public var outlines: Bool {
        guard let base = agentBase,
              let version = task.readWord(at: base &+ UInt64(AgentBlob.pageSize + AgentBlob.versionSlot))
        else { return false }
        return version >= AgentBlob.outlineVersion
    }

    /// The window's `isKeyWindow`, asked of the agent: `.isKey`, `.notKey`, `.notFound`, or nil
    /// for no answer. The agent answers in its run loop: no thread entry. Only for an agent that
    /// `readsKeys` — an older one drops the request: the ACK wait runs its full 5 s once, then the client holds requests (`Silence`).
    public func keyRead(wid: UInt32) -> Status? {
        request(id: 3003, mode: 3, wid: wid, buttons: 0)
    }

    /// Whether the agent answers the key read: built at manifest version 2 or later. An agent
    /// adopted from an older NoBorder build is version 1.
    public var readsKeys: Bool {
        guard let base = agentBase,
              let version = task.readWord(at: base &+ UInt64(AgentBlob.pageSize + AgentBlob.versionSlot))
        else { return false }
        return version >= AgentBlob.keyReadVersion
    }

    /// One request, answered by its gen-matched ACK. nil = no answer; `.deferred` is a real
    /// answer: usually the row is pending and the agent completes it through the wake timer (P1c);
    /// a nested deferral has no row, and the engine asks again on a later scan.
    private func request(id: UInt32, mode: UInt32, wid: UInt32, buttons: UInt64) -> Status? {
        // Hung-app backoff (`Silence`): once the app leaves a wait unanswered, a late answer on the
        // reply port resumes it; until then nothing waits — applies and key reads answer nil at once,
        // a due recheck sends a probe, and a restore is queued once.
        let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        let late = silence.since != nil && drainLateAnswers()
        let step = silence.step(lateAnswer: late, isRestore: id == 3002, wid: wid, now: now)
        if late { silence.answered() }
        switch step {
        case .hold:
            lastOpStage = "silent"
            return nil
        case .queueRestore:
            // Quit and Off restore every applied window: the app runs this one when it recovers. The
            // agent drops an op whose session is not its last HELLO's: when another client took the
            // session, a HELLO goes first, unanswered. Marked queued only once it is in the queue.
            if reclaimSessionWithoutWaiting() {
                pointAtAgent()
                if sendOp(id: id, mode: mode, wid: wid, buttons: buttons, timeout: 0).kr == KERN_SUCCESS {
                    silence.queued(wid)
                }
            }
            lastOpStage = "silent"
            return nil
        case .probe:
            // Ask without waiting; the answer, when the app runs it, is a late answer the drain sees.
            // A key read (one getter on the app's main thread) when the session is ours — a planted
            // agent's op always carries our reply port; otherwise a HELLO, whose handshake comes to
            // our port whoever held the session (it runs a bootstrap look-up on the app's main thread).
            silence.probed(at: now)
            if planted || (agentToken == helloToken && readsKeys) {
                pointAtAgent()
                _ = sendOp(id: 3003, mode: 3, wid: wid, buttons: 0, timeout: 0)
            } else if connectAgent() {
                _ = sendHello(timeout: 0)
            }
            lastOpStage = "silent"
            return nil
        case .proceed:
            break
        }
        // Bootstrap agents register the session with HELLO first (hello() names its own failure
        // stage). The session persists in the agent (tokenSlot, toolPortSlot): say HELLO only when
        // it is not ours — its HELLO runs bootstrap_look_up on the app's main thread.
        if !planted {
            guard sessionLive || hello() else {
                // A restore whose HELLO just went unanswered is queued like any restore to a silent
                // app (the HELLO is ahead of it in the queue): Quit and Off must not leave it changed.
                if id == 3002, silence.since != nil, !silence.queuedRestores.contains(wid),
                   reclaimSessionWithoutWaiting() {
                    pointAtAgent()
                    if sendOp(id: id, mode: mode, wid: wid, buttons: buttons, timeout: 0).kr == KERN_SUCCESS {
                        silence.queued(wid)
                    }
                    lastOpStage = "silent"
                }
                return nil
            }
        }
        pointAtAgent()
        let (gen, kr) = sendOp(id: id, mode: mode, wid: wid, buttons: buttons, timeout: 2000)
        guard kr == KERN_SUCCESS else {
            helloDone = false
            lastOpStage = "op-send=\(kr)"
            if Silence.means(kr) { silence.unanswered(at: clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) }
            return nil
        }
        let t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        while clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t0 < 5_000_000_000 {
            var ack = [UInt8](repeating: 0, count: 128)
            let rkr = ack.withUnsafeMutableBytes { b in
                mach_msg(b.bindMemory(to: mach_msg_header_t.self).baseAddress!,
                         MACH_RCV_MSG | MACH_RCV_TIMEOUT, 0, 128, toolRcv, 500, 0)
            }
            guard rkr == KERN_SUCCESS else { continue }
            // Read, then destroy: a stray late handshake carries a send right.
            let (id, ackGen, status) = ack.withUnsafeMutableBytes { b -> (Int32, UInt64, UInt64) in
                let fields = (b.loadUnaligned(fromByteOffset: 20, as: Int32.self),
                              b.loadUnaligned(fromByteOffset: 24, as: UInt64.self),
                              b.loadUnaligned(fromByteOffset: 40, as: UInt64.self))
                mach_msg_destroy(b.bindMemory(to: mach_msg_header_t.self).baseAddress!)
                return fields
            }
            guard id == 3010, ackGen == gen else { continue }
            lastOpStage = nil
            silence.answered()
            guard let answer = Status(rawValue: status) else { helloDone = false; return nil }
            return answer
        }
        helloDone = false
        lastOpStage = "no-ack"
        silence.unanswered(at: clock_gettime_nsec_np(CLOCK_UPTIME_RAW))
        return nil
    }

    /// Address the op. Planted (sandbox) agents have no HELLO session: the planted channel, our
    /// receive port as the reply (the blob ACKs there), session 0. Bootstrap agents take the HELLO
    /// token as the session and ACK to their HELLO-registered port.
    private func pointAtAgent() {
        if planted {
            sendRemote = plantedCtrlSend
            opPlanted = true
            opReply = toolRcv
            opSession = 0
        } else {
            opPlanted = false
            opSession = helloToken
        }
    }

    /// Hand one op to the sender thread: answers the op's generation and the send's kr.
    private func sendOp(id: UInt32, mode: UInt32, wid: UInt32, buttons: UInt64,
                        timeout: mach_msg_timeout_t) -> (gen: UInt64, kr: Int32) {
        let gen = UInt64(clock_gettime_nsec_np(CLOCK_UPTIME_RAW))
        sendBytes = [UInt8](repeating: 0, count: 64)
        isOp = true
        opId = id
        opMode = mode
        opGen = gen
        opWid = UInt64(wid)
        opButtons = buttons
        sendTimeout = timeout
        link.go.signal(); link.done.wait()
        return (gen, krOut)
    }

    /// The last `removeAgent`'s outcome (nil = clean deallocate). A non-nil value is either a real
    /// teardown failure or the deliberate kept-pages case (`kept-pages-stacked-swizzle`) — in the
    /// class's `lastInstallFailure`/`lastOpStage` diagnostic shape so a caller can see what happened.
    public private(set) var lastRemoveFailure: String?

    /// Remove the agent (P1d): invalidate, release, deallocate.
    public func removeAgent(base: UInt64) {
        let removal = AgentInstaller(task: task).remove(pid: UInt64(pid), base: base)
        lastRemoveFailure = removal.failure
        // A clean teardown frees the pages, so the agent is gone — drop its registry record. A failed
        // or kept-pages teardown leaves the agent resident, so the record stays (and is still adoptable).
        if removal.failure == nil { AgentRegistry.remove(pid: pid) }
    }
}
