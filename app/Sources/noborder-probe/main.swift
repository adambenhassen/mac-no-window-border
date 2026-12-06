import Foundation
import NoBorderNative

let usage = "usage: noborder-probe taskport|mainthread|park|threadinfo|runstate <pid> | run <pid> <wid> applied|restored|buttons-hidden|key|noop [fault] | run-repeat <pid> <wid> <mode> <count> | apply|restore <pid> <wid>… | agent-ping <pid> <port-name> | agent-install <pid> | agent-silence <pid> <wid> | agent-install-fault <pid> | agent-dump <pid> <hex-base> | agent-portinfo <pid> <hex-name> | agent-code <pid> <hex-base> <words> | agent-barrier <pid> <wid> (rendezvous: noborder-tool <pid> [count])"
let args = CommandLine.arguments
guard args.count >= 3, let pid = Int32(args[2]) else {
    print(usage)
    exit(2)
}

func fail(_ message: String) -> Never {
    print(message)
    exit(1)
}

func describe(address: UInt64) -> String {
    guard let pointer = UnsafeRawPointer(bitPattern: Int(truncatingIfNeeded: address)) else { return String(address, radix: 16) }
    var info = Dl_info()
    guard dladdr(pointer, &info) != 0, let name = info.dli_sname else { return String(address, radix: 16) }
    return "\(String(cString: name))+\(address - UInt64(bitPattern: Int64(Int(bitPattern: info.dli_saddr))))"
}

func describe(_ result: RunResult) -> String {
    switch result {
    case .ok: return "ok"
    case .notParked: return "not-parked"
    case .timedOut: return "timed-out"
    case .faulted: return "faulted"
    case .failed: return "failed"
    }
}

func probeScript(mode: String, wid: UInt32, fault: Bool) -> RemoteScript? {
    var script: RemoteScript
    switch mode {
    case "applied": script = RemoteScript.applied(windowNumbers: [wid])
    case "restored": script = RemoteScript.restored(windowNumbers: [wid])
    case "buttons-hidden": script = RemoteScript.applied(windowNumbers: [wid], buttonsHidden: true)
    case "key": script = RemoteScript.keyStateRead(windowNumbers: [wid])
    case "noop": script = RemoteScript.appKitProbe()
    default: return nil
    }
    script.forceFaultForTesting = fault
    return script
}


let task: TargetTask
do {
    task = try TargetTask(pid: pid)
} catch TargetTaskError.denied(let p) {
    fail("\(args[1]) \(p) denied")
} catch TargetTaskError.notFound(let p) {
    fail("\(args[1]) \(p) not-found")
} catch {
    fail("\(args[1]) \(pid) error: \(error)")
}

/// The kernel's MACH_PORT_RECEIVE_STATUS for a receive right in the target's space (a target-space
/// name): [1] seqno, [2] mscount, [3] qlimit, [4] msgcount (queue depth), [5] sorights, [6] srights,
/// [7] pdrequest, [8] nsrequest, [9] flags. No stop: the kernel answers, the target's threads do not.
func receiveStatus(_ name: mach_port_name_t) -> (kr: Int32, status: [UInt32]) {
    typealias GAFn = @convention(c) (mach_port_name_t, mach_port_name_t, mach_port_flavor_t, UnsafeMutableRawPointer, UnsafeMutablePointer<mach_msg_type_number_t>) -> Int32
    guard let gaSym = dlsym(dlopen(nil, RTLD_LAZY), "mach_port_get_attributes") else { return (-1, []) }
    let ga = unsafeBitCast(gaSym, to: GAFn.self)
    var status = [UInt32](repeating: 0, count: 10)
    var count = mach_msg_type_number_t(10)
    let kr = status.withUnsafeMutableBytes { b in
        ga(task.port, name, mach_port_flavor_t(MACH_PORT_RECEIVE_STATUS), b.baseAddress!, &count)
    }
    return (kr, kr == KERN_SUCCESS && count == 10 ? status : [])
}

// The rendezvous client is noborder-tool, not this binary. Byte-identical 0x13 sends
// (MACH_MSGH_BITS(COPY_SEND, PORT_NONE)) answer kr 0 from the tool and
// MACH_SEND_INVALID_DEST 0x10000010 from the probe, deterministically, with identical
// messages and port state — an OBSERVED binary-shape-dependent discrepancy, kernel
// mechanism uncharacterized (full measured family matrix in
// .superpowers/sdd/2026-10-20-noborder-dispatch-entry/progress.md; thread/
// task_swap_mach_voucher are KERN_NOT_SUPPORTED stubs on macOS 15, so no voucher
// manipulation explains it). The install verbs here install, inspect, and report; the
// rendezvous runs in tests via build/noborder-tool.
// Tests only: tests/platform.sh enters Apple apps through the platform route.
if ProcessInfo.processInfo.environment["NOBORDER_INCLUDE_APPLE_APPS"] == "1" { PlatformEntry.isOn = true }
switch args[1] {
case "taskport":
    print("taskport \(pid) ok")
case "mainthread":
    guard let main = task.mainThread() else { fail("mainthread \(pid) none") }
    print("mainthread \(pid) \(main.id)")
case "park":
    guard let main = task.mainThread() else { fail("park \(pid) no-main-thread") }
    switch task.parkState(of: main) {
    case .parked: print("park \(pid) parked")
    case .running: print("park \(pid) running")
    case .unknown: print("park \(pid) unknown")
    }
case "threadinfo":
    // What the kernel says about the app's main thread. A parked run loop reports run_state=3
    // (TH_WAIT) with its pc inside mach_msg2_trap — which is why the executor has to end that
    // system call to get the thread to run anything at all.
    guard let main = task.mainThread() else { fail("threadinfo \(pid) no-main-thread") }
    var info = thread_basic_info()
    var count = mach_msg_type_number_t(MemoryLayout<thread_basic_info>.size / MemoryLayout<integer_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) { pointer in
        pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            thread_info(main.port, thread_flavor_t(THREAD_BASIC_INFO), $0, &count)
        }
    }
    guard kr == KERN_SUCCESS, let state = main.state() else { fail("threadinfo \(pid) kr=\(kr)") }
    print("threadinfo \(pid) run_state=\(info.run_state) flags=\(info.flags) pc=\(describe(address: state.__pc))")
case "runstate":
    // The entry gate's input: the kernel's own answer about the thread. 3 (TH_WAIT) is the parked
    // run loop; a thread that has woken and is running app code is not 3, and the state read a
    // moment earlier is no longer the state that thread has.
    guard let main = task.mainThread() else { fail("runstate \(pid) no-main-thread") }
    guard let state = main.runState() else { fail("runstate \(pid) unreadable") }
    print("runstate \(pid) \(state)")
case "run":
    guard args.count >= 5, args.count <= 6, let wid = UInt32(args[3]) else { print(usage); exit(2) }
    if args.count == 6, args[5] != "fault" { print(usage); exit(2) }
    guard let script = probeScript(mode: args[4], wid: wid, fault: args.count == 6) else { print(usage); exit(2) }
    guard let addresses = AddressTable.current() else { fail("run \(pid) no-addresses") }
    guard let main = task.mainThread() else { fail("run \(pid) no-main-thread") }
    let executor = RemoteExecutor(task: task)
    let (result, stopNanoseconds) = executor.run(script, on: main, addresses: addresses)
    var line = "result=\(describe(result)) stop_us=\(stopNanoseconds / 1000)"
    if case .failed(let reason) = result { line += " reason=\(reason)" }
    // The answer word is only trustworthy once the run completed: before the flag it says nothing.
    if script.keyStateRead, result == .ok, let word = executor.lastResultWord { line += " word=\(word)" }
    if let absorbKr = executor.lastAbsorbKr { line += " absorb_kr=0x\(String(absorbKr, radix: 16))" }
    print(line)
    exit(result == .ok ? 0 : 1)
case "run-repeat":
    // Tests only: repeated entries on ONE executor, in one process — the quarantine's domain,
    // which a per-process executor (each probe run) can never show. With NOBORDER_NOQUEUE=1 the
    // first entry runs out its stop limit and quarantines the target for this executor's life:
    // every later entry must answer not-parked immediately, with the target untouched.
    guard args.count >= 6, let wid = UInt32(args[3]), let count = Int(args[5]), count > 0, count <= 2000 else { print(usage); exit(2) }
    guard let script = probeScript(mode: args[4], wid: wid, fault: false) else { print(usage); exit(2) }
    guard let addresses = AddressTable.current() else { fail("run-repeat \(pid) no-addresses") }
    guard let main = task.mainThread() else { fail("run-repeat \(pid) no-main-thread") }
    let executor = RemoteExecutor(task: task)
    var first: RunResult = .notParked
    for n in 1...count {
        let (result, stopNanoseconds) = executor.run(script, on: main, addresses: addresses)
        print("run-repeat \(pid) n=\(n) result=\(describe(result)) stop_us=\(stopNanoseconds / 1000)")
        if n == 1 { first = result }
    }
    exit(first == .timedOut ? 0 : 1)
case "apply", "restore":
    // The engine, one batch of windows in one process. What it decided is on stdout as log lines;
    // the exit code says whether the batch was applied, which is all a caller outside the test needs.
    let numbers = args.dropFirst(3).compactMap { UInt32($0) }
    guard numbers.count == args.count - 3 else { print(usage); exit(2) }
    let verb = args[1] == "apply" ? "applying" : "restoring"
    var lines: [String] = []
    let engine = NativeEngine(log: { print($0); lines.append($0) })
    if args[1] == "apply" { engine.apply(pid: pid, windows: numbers, buttonsHidden: false) } else { engine.restore(pid: pid, windows: numbers) }
    engine.shutdown()
    exit(lines.contains { $0.hasPrefix(verb) } ? 0 : 1)
case "agent-engine":
    // The app's engine class (AgentEngine) driven directly: apply/restore for the given
    // windows; prints the per-window answer. The integration gate for the blob transport.
    guard args.count > 3 else { fail("agent-engine <pid> <wid>… apply|restore [buttons]") }
    let verb = args.last == "buttons" ? args[args.count - 2] : args.last!
    guard ["apply", "restore"].contains(verb) else { fail("agent-engine <pid> <wid>… apply|restore [buttons]") }
    let numbers = args.dropFirst(2).dropLast(verb == "buttons" ? 2 : 1).compactMap { UInt32($0) }
    let buttons = args.last == "buttons"
    let engine = AgentEngine()
    if verb == "apply" {
        for wid in numbers {
            let again = engine.apply(pid: pid, windows: [wid], buttonsHidden: buttons)
            print("agent-engine \(pid) wid=\(wid) apply " + (again.isEmpty ? "changed" : "again"))
        }
    } else {
        for wid in numbers {
            let again = engine.restore(pid: pid, windows: [wid])
            print("agent-engine \(pid) wid=\(wid) restore " + (again.isEmpty ? "changed" : "again"))
        }
    }
    engine.shutdown()
case "agent-silence":
    // Hung-app backoff (2026-12-05), live: the app's engine (AgentEngine) against a host this verb
    // stops and continues itself (SIGSTOP/SIGCONT). Only the tests/hostapp of the checkout this probe
    // was built in (<checkout>/build/noborder-probe → <checkout>/tests/hostapp): its resolved path
    // and its start time are checked before every signal. Run it from tests/silence.sh, which bounds
    // this process's time and continues the host if it dies or hangs while the host is stopped.
    // Phase A: a hung app is waited on once, then held; the recheck probe goes out without waiting;
    // the late answer resumes it. Phase B: Quit while hung queues the restore and keeps the agent;
    // the app runs the restore when it continues. Phase C: NoBorder starts again while the app is
    // hung: adopting the kept agent waits once, then never, and adopts it — no second install — once
    // the app continues (the reply service registers once per namespace: a second bootstrap_register
    // answers 1101). Each step prints its answer, its time, and the agent port's queue depth (the
    // kernel's count: what was really sent). The first message after a stop may be handed to the main
    // thread waiting in mach_msg and count 0; each later one counts. Engine lines: "engine: " (phases A–B), "engine2: " (C).
    guard args.count == 4, let wid = UInt32(args[3]) else { fail("agent-silence <pid> <wid>") }
    guard let me = Bundle.main.executableURL?.resolvingSymlinksInPath() else { fail("agent-silence: no executable path") }
    let hostPath = me.deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("tests/hostapp").resolvingSymlinksInPath().path
    func pathOf(_ p: pid_t) -> String? {
        var buf = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(p, &buf, UInt32(buf.count)) > 0 else { return nil }
        return URL(fileURLWithPath: String(cString: buf)).resolvingSymlinksInPath().path
    }
    guard pathOf(pid) == hostPath, let hostStart = BlobClient.procStart(pid) else {
        fail("agent-silence \(pid): not \(hostPath) (this verb stops its target)")
    }
    func signalHost(_ sig: Int32) {
        guard pathOf(pid) == hostPath, BlobClient.procStart(pid) == hostStart else { fail("agent-silence \(pid): the host changed") }
        guard kill(pid, sig) == 0 else { fail("agent-silence \(pid): kill(\(sig)) failed errno=\(errno)") }
    }
    func depth(_ base: UInt64) -> Int {
        guard let name = AgentInstaller(task: task).readSlot(base: base, AgentBlob.agentPortSlot) else { return -1 }
        let (kr, status) = receiveStatus(mach_port_name_t(truncatingIfNeeded: name))
        return kr == KERN_SUCCESS && status.count == 10 ? Int(status[4]) : -1
    }
    func step(_ label: String, _ base: UInt64, _ answered: () -> Bool) {
        let began = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        let ok = answered()
        let ms = (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - began) / 1_000_000
        print("agent-silence \(pid) \(label) \(ok ? "answered" : "again") ms=\(ms) depth=\(depth(base))")
    }
    /// Ask until answered — the continued host's run loop runs again — up to 5 s, 100 ms apart. One
    /// record, with the attempts it took. (An empty queue proves nothing: the first message after a
    /// stop can be handed to the main thread waiting in mach_msg, counted nowhere.)
    func untilAnswered(_ label: String, _ base: UInt64, _ answered: () -> Bool) {
        let began = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        var ok = false
        var tries = 0
        while !ok && tries < 50 {
            tries += 1
            ok = answered()
            if !ok { usleep(100_000) }
        }
        let ms = (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - began) / 1_000_000
        print("agent-silence \(pid) \(label) \(ok ? "answered" : "again") ms=\(ms) depth=\(depth(base)) tries=\(tries)")
    }
    let engine = AgentEngine(log: { print("engine: \($0)") })
    // The install needs the host parked: a busy host refuses (entry-not-parked, retried after a 2 s
    // floor) and the window comes back; ask again until the agent applies it.
    var applied = false
    for _ in 1...8 {
        applied = engine.apply(pid: pid, windows: [wid], buttonsHidden: false).isEmpty
        if applied { break }
        usleep(1_000_000)
    }
    guard applied, let base = engine.agentBase(pid: pid) else {
        print("agent-silence \(pid) baseline again")
        engine.shutdown()
        exit(1)
    }
    print("agent-silence \(pid) baseline answered depth=\(depth(base))")
    // Phase A.
    signalHost(SIGSTOP)
    usleep(100_000)
    step("first", base) { engine.apply(pid: pid, windows: [wid], buttonsHidden: false).isEmpty }
    step("held", base) { engine.apply(pid: pid, windows: [wid], buttonsHidden: false).isEmpty }
    usleep(10_500_000)   // past the first recheck (10 s after the unanswered wait), still stopped
    step("probe", base) { engine.apply(pid: pid, windows: [wid], buttonsHidden: false).isEmpty }
    signalHost(SIGCONT)
    untilAnswered("late", base) { !engine.keyWindows(pid: pid, windows: [wid]).isEmpty }
    // Phase B.
    signalHost(SIGSTOP)
    usleep(100_000)
    step("first2", base) { engine.apply(pid: pid, windows: [wid], buttonsHidden: false).isEmpty }
    step("restore", base) { engine.restore(pid: pid, windows: [wid]).isEmpty }
    step("shutdown", base) { engine.shutdown(); return false }
    signalHost(SIGCONT)
    var row = ""
    for _ in 0..<100 {   // up to 5 s for the queued apply and restore to run
        row = AgentInstaller(task: task).dumpRows(base: base).first { $0.contains(" wid=\(wid) ") } ?? ""
        if row.contains("lastStatus=2") { break }
        usleep(50_000)
    }
    print("agent-silence \(pid) row: \(row)")
    // Phase C.
    // What engine2's shutdown said about the agent: removed, or not removed only because the host
    // was busy at that instant (`remove-not-parked`) — the one outcome the retry below may absorb.
    var removed = false, busyAtRemoval = false
    let relaunched = AgentEngine(log: { line in
        print("engine2: \(line)")
        if line.hasPrefix("agent removed \(pid) ") { removed = true }
        if line.hasPrefix("agent not removed \(pid): remove-not-parked") { busyAtRemoval = true }
    })
    signalHost(SIGSTOP)
    usleep(100_000)
    step("adopt1", base) { relaunched.apply(pid: pid, windows: [wid], buttonsHidden: false).isEmpty }
    step("adopt2", base) { relaunched.apply(pid: pid, windows: [wid], buttonsHidden: false).isEmpty }
    signalHost(SIGCONT)
    untilAnswered("adopted", base) { relaunched.apply(pid: pid, windows: [wid], buttonsHidden: false).isEmpty }
    // Removal needs the host parked (idle in its run loop), and its entry checks that once: a host
    // busy at that instant keeps its agent (`remove-not-parked`). Settle first — three parked
    // samples in a row, up to 5 s.
    func settle() {
        guard let main = task.mainThread() else { return }
        var inARow = 0, samples = 0
        while inARow < 3, samples < 100 {
            inARow = task.parkState(of: main) == .parked ? inARow + 1 : 0
            samples += 1
            if inARow < 3 { usleep(50_000) }
        }
    }
    settle()
    relaunched.shutdown()
    // A loaded machine can still catch the host busy (flaked at load 10–15, 2026-12-05): retry the
    // removal itself — only then. Any other reason the agent stayed (kept as unanswered, a failed
    // teardown, no removal line at all) is what this check exists to catch, so it gets no retry.
    var retry = 0
    while busyAtRemoval, !removed, retry < 3 {
        retry += 1
        settle()
        guard let client = BlobClient(pid: pid) else {
            print("agent-silence \(pid) removal retry \(retry): no task port")
            break
        }
        client.removeAgent(base: base)
        removed = client.lastRemoveFailure == nil
        print("agent-silence \(pid) removal retry \(retry): \(client.lastRemoveFailure ?? "removed")")
        // Only another busy instant is retried: any other failure is the finding (and a teardown
        // whose invalidation already ran must not run again).
        guard removed || client.lastRemoveFailure == "remove-not-parked" else { break }
    }
case "agent-install":
    // P1a blob install: the installer writes the two pages (code RX, state RW) and runs the
    // entry as a dispatched block under the fault guard; the pages stay mapped, owned by no
    // one, for the host's lifetime. entryDone is the block's flag (the entry returned);
    // ready is the blob's publication slot — the two are deliberately separate facts.
    // The gate here is the install; the rendezvous is noborder-tool's job.
    let install = AgentInstaller(task: task).install(pid: UInt64(pid), forceFault: false)
    if let reason = install.failure { fail("agent-install \(pid) refused: \(reason)") }
    if let report = install.report {
        print("agent-install \(pid) result=\(describe(report.result)) entryDone=\(report.entryDone) "
              + "ready=\(report.ready.map(String.init) ?? "nil") err=\(report.err.map(String.init) ?? "nil") "
              + "base=0x" + String(report.base, radix: 16) + " serviceName=\(report.serviceName) "
              + "stop_us=\(report.stopNanoseconds / 1000)")
        exit(report.ready == 1 ? 0 : 1)
    }
case "agent-install-fault":
    // The fault-absorb gate: the entry's first act is a jump to address 1. The fault guard
    // must catch it, `ready` must stay 0, and the host must keep running (the test proves
    // that by pinging its windows afterwards).
    let installFault = AgentInstaller(task: task).install(pid: UInt64(pid), forceFault: true)
    if let reason = installFault.failure { fail("agent-install-fault \(pid) refused: \(reason)") }
    if let report = installFault.report {
        print("agent-install-fault \(pid) result=\(describe(report.result)) entryDone=\(report.entryDone) "
              + "ready=\(report.ready.map(String.init) ?? "nil") err=\(report.err.map(String.init) ?? "nil") "
              + "base=\(describe(address: report.base))")
        guard report.result == .faulted, report.ready == 0 else { exit(1) }
        exit(0)
    }
case "agent-uninstall":
    // P1d removal: the dispatched block invalidates the agent's port and releases the
    // source, then the pages are deallocated (nothing can execute on them after that).
    guard args.count > 3, let base = UInt64(args[3], radix: 16) else { fail("agent-uninstall \(pid) wants a hex base") }
    let removal = AgentInstaller(task: task).remove(pid: UInt64(pid), base: base)
    print("agent-uninstall \(pid) result=\(describe(removal.result)) stop_us=\(removal.stopNanoseconds / 1000)"
          + (removal.failure.map { " failure=\($0)" } ?? ""))
    exit(removal.failure == nil ? 0 : 1)
case "agent-dump":
    // Debug: read the installed blob's state slots back (needs the base from agent-install).
    guard args.count > 3, let base = UInt64(args[3], radix: 16) else { fail("agent-dump \(pid) wants a hex base") }
    let dump = AgentInstaller(task: task).dumpState(base: base)
    print("agent-dump \(pid) base=0x" + String(base, radix: 16) + " "
          + dump.map { "\($0.0)=" + ($0.1.map { "0x" + String($0, radix: 16) } ?? "nil") }
                .joined(separator: " "))
case "agent-rows":
    // Debug: the op table's rows (generations, flags, captured originals).
    guard args.count > 3, let base = UInt64(args[3], radix: 16) else { fail("agent-rows \(pid) wants a hex base") }
    for line in AgentInstaller(task: task).dumpRows(base: base) { print(line) }
case "agent-portinfo":
    // Debug: the kernel's view of an installed blob's CFMachPort name (a target-space name, from
    // agent-dump's agentPort): msgcount = queue depth, srights/sorights/mscount, pdrequest.
    guard args.count > 3, let name = UInt32(args[3], radix: 16) else { fail("agent-portinfo \(pid) wants a hex name") }
    let (pkr, pbuf) = receiveStatus(name)
    guard pbuf.count == 10 else { fail("agent-portinfo \(pid) no mach_port_get_attributes") }
    print("agent-portinfo \(pid) name=0x" + String(name, radix: 16) + " kr=\(pkr) "
          + "seqno=\(pbuf[1]) mscount=\(pbuf[2]) qlimit=\(pbuf[3]) msgcount=\(pbuf[4]) "
          + "sorights=\(pbuf[5]) srights=\(pbuf[6]) pdrequest=\(pbuf[7]) nsrequest=\(pbuf[8]) "
          + "flags=0x" + String(pbuf[9], radix: 16))
case "agent-code":
    // Debug: read the installed blob's code words back (hex, word indexes from the code page).
    guard args.count > 4, let base = UInt64(args[3], radix: 16), let count = Int(args[4]) else {
        fail("agent-code \(pid) wants a hex base and a word count")
    }
    let code = AgentInstaller(task: task).dumpCode(base: base, words: count)
    print("agent-code \(pid) " + code.enumerated().map { i, w in
        "\(i):" + (w.map { String(format: "%08x", $0) } ?? "nil")
    }.joined(separator: " "))
case "agent-addrs":
    // Debug: the two tables the installer feeds the blob — the executor's stub addresses and
    // the blob's own dlsym'd set, as THIS process resolves them.
    guard let exec = AddressTable.current(), let agent = AgentAddresses.current() else { fail("agent-addrs \(pid) no-addresses") }
    print("exec: " + Mirror(reflecting: exec).children.map { "\($0.label ?? "?")=" + String(format: "%016x", $0.value as! UInt64) }.joined(separator: " "))
    print("agent: " + agent.table.map { String(format: "%016x", $0) }.joined(separator: " "))
case "agent-install-planted":
    // Sandbox rendezvous proof: install with a controller-planted receive port (no bootstrap), then
    // ping the blob over the extracted send right and confirm the blob's callback counter advances —
    // proving the planted channel delivers. This verifies the load-bearing primitive (allocate a
    // receive right in the target, extract MAKE_SEND → kr 0) end to end.
    let installP = AgentInstaller(task: task).install(pid: UInt64(pid), plantPort: true)
    if let reason = installP.failure { fail("agent-install-planted \(pid) refused: \(reason)") }
    guard let report = installP.report else { fail("agent-install-planted \(pid): no report") }
    let base = report.base
    let inst = AgentInstaller(task: task)
    func stateWord(_ slot: Int) -> UInt64 { inst.readSlot(base: base, slot) ?? .max }
    let planted = stateWord(AgentBlob.plantedPortSlot)
    print("agent-install-planted \(pid) ready=\(report.ready.map(String.init) ?? "nil") "
          + "err=\(report.err.map(String.init) ?? "nil") base=0x" + String(base, radix: 16)
          + " ctrlSend=\(report.ctrlSend) plantedPort=\(planted)")
    guard report.ready == 1, report.ctrlSend != 0 else {
        _ = AgentInstaller(task: task).remove(pid: UInt64(pid), base: base)
        fail("agent-install-planted \(pid): not live via the planted path")
    }
    // Ping the blob over the extracted send right (40 B: header 24 + seq 8 + counter 8, id 2001).
    let before = stateWord(AgentBlob.counterSlot)
    var pings = 3
    for seq in 1...pings {
        var msg = [UInt8](repeating: 0, count: 40)
        func f32(_ at: Int, _ v: UInt32) { for i in 0..<4 { msg[at + i] = UInt8((v >> (8 * i)) & 0xff) } }
        func f64(_ at: Int, _ v: UInt64) { for i in 0..<8 { msg[at + i] = UInt8((v >> (8 * i)) & 0xff) } }
        f32(0, 0x13)                 // msgh_bits: COPY_SEND in the remote field
        f32(4, 40)                   // msgh_size
        f32(8, report.ctrlSend)      // msgh_remote_port = the planted channel
        f32(20, 2001)                // msgh_id = ping
        f64(24, UInt64(seq))
        let kr = msg.withUnsafeMutableBytes { b in
            mach_msg(b.bindMemory(to: mach_msg_header_t.self).baseAddress!, MACH_SEND_MSG | MACH_SEND_TIMEOUT,
                     40, 0, mach_port_name_t(MACH_PORT_NULL), 100, 0)
        }
        if kr != KERN_SUCCESS { print("  ping \(seq) send kr=\(kr)"); pings -= 1 }
        usleep(50_000)
    }
    usleep(200_000)
    let after = stateWord(AgentBlob.counterSlot)
    print("agent-install-planted \(pid) counter \(before) -> \(after) (pings=\(pings))")
    _ = AgentInstaller(task: task).remove(pid: UInt64(pid), base: base)
    exit(after > before ? 0 : 1)
case "agent-planted-apply":
    // Full planted round-trip: install planted, send an apply op (3001) to the extracted send with
    // a reply port, read the ACK off the reply port, expect status=applied. Proves the op path and
    // the callback's ACK-to-reply-port over the bootstrap-free channel. args: <pid> <wid>.
    guard args.count > 3, let wid = UInt64(args[3]) else { fail("agent-planted-apply wants <pid> <wid>") }
    let instA = AgentInstaller(task: task)
    let ip = instA.install(pid: UInt64(pid), plantPort: true)
    if let reason = ip.failure { fail("agent-planted-apply \(pid) refused: \(reason)") }
    guard let rep = ip.report, rep.ready == 1, rep.ctrlSend != 0 else {
        fail("agent-planted-apply \(pid): not live via the planted path")
    }
    // A reply receive port in our space; MAKE_SEND in the message hands the blob a send to it.
    var reply: mach_port_name_t = 0
    guard mach_port_allocate(mach_task_self_, MACH_PORT_RIGHT_RECEIVE, &reply) == KERN_SUCCESS else {
        _ = instA.remove(pid: UInt64(pid), base: rep.base); fail("agent-planted-apply: no reply port")
    }
    var msg = [UInt8](repeating: 0, count: 64)
    func m32(_ at: Int, _ v: UInt32) { for i in 0..<4 { msg[at + i] = UInt8((v >> (8 * i)) & 0xff) } }
    func m64(_ at: Int, _ v: UInt64) { for i in 0..<8 { msg[at + i] = UInt8((v >> (8 * i)) & 0xff) } }
    m32(0, 0x1413)                 // bits: remote COPY_SEND (0x13), local MAKE_SEND (0x14)
    m32(4, 64)                     // size
    m32(8, rep.ctrlSend)           // remote = the planted channel
    m32(12, reply)                 // local = reply receive (the blob gets a send, ACKs here)
    m32(20, 3001)                  // apply
    m64(24, UInt64(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)))  // gen
    m64(32, wid)
    m64(40, 1)                     // op = apply
    m64(48, 0)                     // buttons
    m64(56, 0)                     // session 0 (no HELLO on the planted path)
    let skr = msg.withUnsafeMutableBytes { b in
        mach_msg(b.bindMemory(to: mach_msg_header_t.self).baseAddress!, MACH_SEND_MSG | MACH_SEND_TIMEOUT,
                 64, 0, mach_port_name_t(MACH_PORT_NULL), 500, 0)
    }
    var status: UInt64 = .max
    if skr == KERN_SUCCESS {
        var ack = [UInt8](repeating: 0, count: 128)
        let rkr = ack.withUnsafeMutableBytes { b in
            mach_msg(b.bindMemory(to: mach_msg_header_t.self).baseAddress!, MACH_RCV_MSG | MACH_RCV_TIMEOUT,
                     0, 128, reply, 2000, 0)
        }
        if rkr == KERN_SUCCESS {
            let id = ack.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 20, as: UInt32.self) }
            status = ack.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 40, as: UInt64.self) }
            print("agent-planted-apply \(pid) wid=\(wid) ack_id=\(id) status=\(status)")
        } else { print("agent-planted-apply \(pid) recv kr=\(rkr)") }
    } else { print("agent-planted-apply \(pid) send kr=\(skr)") }
    _ = instA.remove(pid: UInt64(pid), base: rep.base)
    mach_port_mod_refs(mach_task_self_, reply, MACH_PORT_RIGHT_RECEIVE, -1)
    exit(status == 1 ? 0 : 1)
case "agent-outline":
    // The window-outline op (3004) on one window over the planted channel: style (1 none, 2 gray,
    // 3 black), hold so a test can capture the window, then style 0 (give it back), then remove the
    // agent. args: <pid> <wid> <style> <hold seconds>. Exit 0 when the ACKs are applied then restored.
    guard args.count > 5, let wid = UInt64(args[3]), let style = UInt64(args[4]), let hold = UInt32(args[5]) else {
        fail("agent-outline wants <pid> <wid> <style 1-3> <hold seconds>")
    }
    let instO = AgentInstaller(task: task)
    let io = instO.install(pid: UInt64(pid), plantPort: true)
    if let reason = io.failure { fail("agent-outline \(pid) refused: \(reason)") }
    guard let repO = io.report, repO.ready == 1, repO.ctrlSend != 0 else { fail("agent-outline \(pid): not live") }
    var replyO: mach_port_name_t = 0
    guard mach_port_allocate(mach_task_self_, MACH_PORT_RIGHT_RECEIVE, &replyO) == KERN_SUCCESS else {
        _ = instO.remove(pid: UInt64(pid), base: repO.base); fail("agent-outline: no reply port")
    }
    func sendOutline(_ value: UInt64) -> UInt64 {
        var msg = [UInt8](repeating: 0, count: 64)
        func m32(_ at: Int, _ v: UInt32) { for i in 0..<4 { msg[at + i] = UInt8((v >> (8 * i)) & 0xff) } }
        func m64(_ at: Int, _ v: UInt64) { for i in 0..<8 { msg[at + i] = UInt8((v >> (8 * i)) & 0xff) } }
        m32(0, 0x1413); m32(4, 64); m32(8, repO.ctrlSend); m32(12, replyO); m32(20, 3004)
        m64(24, UInt64(clock_gettime_nsec_np(CLOCK_UPTIME_RAW))); m64(32, wid); m64(40, 4); m64(48, value); m64(56, 0)
        let skr = msg.withUnsafeMutableBytes { b in
            mach_msg(b.bindMemory(to: mach_msg_header_t.self).baseAddress!, MACH_SEND_MSG | MACH_SEND_TIMEOUT,
                     64, 0, mach_port_name_t(MACH_PORT_NULL), 500, 0)
        }
        guard skr == KERN_SUCCESS else { print("agent-outline send kr=\(skr)"); return .max }
        var ack = [UInt8](repeating: 0, count: 128)
        let rkr = ack.withUnsafeMutableBytes { b in
            mach_msg(b.bindMemory(to: mach_msg_header_t.self).baseAddress!, MACH_RCV_MSG | MACH_RCV_TIMEOUT,
                     0, 128, replyO, 2000, 0)
        }
        guard rkr == KERN_SUCCESS else { print("agent-outline recv kr=\(rkr)"); return .max }
        return ack.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 40, as: UInt64.self) }
    }
    let first = sendOutline(style)
    print("agent-outline \(pid) wid=\(wid) style=\(style) status=\(first)"); fflush(stdout)
    sleep(hold)
    let second = sendOutline(0)
    print("agent-outline \(pid) wid=\(wid) style=0 status=\(second)"); fflush(stdout)
    _ = instO.remove(pid: UInt64(pid), base: repO.base)
    mach_port_mod_refs(mach_task_self_, replyO, MACH_PORT_RIGHT_RECEIVE, -1)
    exit(first == 1 && second == 2 ? 0 : 1)
case "agent-buttons":
    // Hide-window-buttons round trip on one window over the planted channel, sent the way
    // AgentEngine sends it: apply (3001) with buttons 7, hold, restore (3002) with buttons 0, hold,
    // then remove the agent. A test captures during each hold. args: <pid> <wid> <hold seconds>.
    // Prints both ACK statuses; exit 0 when they are applied (1) then restored (2).
    guard args.count > 4, let wid = UInt64(args[3]), let hold = UInt32(args[4]) else {
        fail("agent-buttons wants <pid> <wid> <hold seconds>")
    }
    let instB = AgentInstaller(task: task)
    let ib = instB.install(pid: UInt64(pid), plantPort: true)
    if let reason = ib.failure { fail("agent-buttons \(pid) refused: \(reason)") }
    guard let repB = ib.report, repB.ready == 1, repB.ctrlSend != 0 else { fail("agent-buttons \(pid): not live") }
    var replyB: mach_port_name_t = 0
    guard mach_port_allocate(mach_task_self_, MACH_PORT_RIGHT_RECEIVE, &replyB) == KERN_SUCCESS else {
        _ = instB.remove(pid: UInt64(pid), base: repB.base); fail("agent-buttons: no reply port")
    }
    func sendOp(_ id: UInt32, mode: UInt64, buttons: UInt64) -> UInt64 {
        var msg = [UInt8](repeating: 0, count: 64)
        func m32(_ at: Int, _ v: UInt32) { for i in 0..<4 { msg[at + i] = UInt8((v >> (8 * i)) & 0xff) } }
        func m64(_ at: Int, _ v: UInt64) { for i in 0..<8 { msg[at + i] = UInt8((v >> (8 * i)) & 0xff) } }
        m32(0, 0x1413); m32(4, 64); m32(8, repB.ctrlSend); m32(12, replyB); m32(20, id)
        m64(24, UInt64(clock_gettime_nsec_np(CLOCK_UPTIME_RAW))); m64(32, wid); m64(40, mode); m64(48, buttons); m64(56, 0)
        let skr = msg.withUnsafeMutableBytes { b in
            mach_msg(b.bindMemory(to: mach_msg_header_t.self).baseAddress!, MACH_SEND_MSG | MACH_SEND_TIMEOUT,
                     64, 0, mach_port_name_t(MACH_PORT_NULL), 500, 0)
        }
        guard skr == KERN_SUCCESS else { print("agent-buttons send kr=\(skr)"); return .max }
        var ack = [UInt8](repeating: 0, count: 128)
        let rkr = ack.withUnsafeMutableBytes { b in
            mach_msg(b.bindMemory(to: mach_msg_header_t.self).baseAddress!, MACH_RCV_MSG | MACH_RCV_TIMEOUT,
                     0, 128, replyB, 2000, 0)
        }
        guard rkr == KERN_SUCCESS else { print("agent-buttons recv kr=\(rkr)"); return .max }
        return ack.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 40, as: UInt64.self) }
    }
    let applied = sendOp(3001, mode: 1, buttons: 7)
    print("agent-buttons \(pid) wid=\(wid) apply status=\(applied)"); fflush(stdout)
    sleep(hold)
    // NOBORDER_BUTTONS_OFF=1: the option turned off while the window stays maximized — an apply
    // with buttons 0 (what the tracker re-sends) instead of a restore.
    let optionOff = ProcessInfo.processInfo.environment["NOBORDER_BUTTONS_OFF"] == "1"
    let restored = optionOff ? sendOp(3001, mode: 1, buttons: 0) : sendOp(3002, mode: 2, buttons: 0)
    print("agent-buttons \(pid) wid=\(wid) \(optionOff ? "apply-0" : "restore") status=\(restored)"); fflush(stdout)
    sleep(hold)
    _ = instB.remove(pid: UInt64(pid), base: repB.base)
    mach_port_mod_refs(mach_task_self_, replyB, MACH_PORT_RIGHT_RECEIVE, -1)
    exit(applied == 1 && restored == (optionOff ? 1 : 2) ? 0 : 1)
case "agent-async":
    // Prove the async-adopt lifecycle for a backlogged target: a tiny stop budget forces the first
    // install to time out (the entry is enqueued but not yet run), BlobClient keeps the pages and
    // reports pending, and a later poll adopts once the deferred entry has run. Then an op confirms
    // the adopted agent is live. args: <pid> <wid>.
    guard args.count > 3, let awid = UInt32(args[3]) else { fail("agent-async wants <pid> <wid>") }
    guard let client = BlobClient(pid: pid) else { fail("agent-async \(pid): no task port") }
    let first = client.ensureAgent(stopLimit: 0.0)   // deadline already passed: deterministic timeout
    let sawPending = first == nil && client.isPendingInstall
    var base = first
    var polls = 0
    while base == nil && client.isPendingInstall && polls < 100 {
        usleep(50_000)
        base = client.ensureAgent()
        polls += 1
    }
    print("agent-async \(pid) first=\(first.map { "0x" + String($0, radix: 16) } ?? "nil") "
          + "sawPending=\(sawPending) polls=\(polls) "
          + "adopted=\(base.map { "0x" + String($0, radix: 16) } ?? "nil") "
          + "failure=\(client.lastInstallFailure ?? "nil")")
    guard let adopted = base else { fail("agent-async \(pid): never adopted") }
    let st = client.op(apply: true, wid: awid)
    print("agent-async \(pid) op status=\(st.map { String(describing: $0) } ?? "nil(\(client.lastOpStage ?? "?"))")")
    client.removeAgent(base: adopted)
    exit(st == .applied ? 0 : 1)
case "agent-barrier":
    // Prove the double-install barrier: client A installs (and records itself in the registry);
    // a FRESH client B on the SAME pid must ADOPT A's agent via the record — same base, adopted=true,
    // no second install — and drive it. This is the relaunch-after-unclean-exit path. The caller sets
    // NOBORDER_REGISTRY_PATH to a temp file so the real controller's registry is never touched.
    guard args.count > 3, let bwid = UInt32(args[3]) else { fail("agent-barrier wants <pid> <wid>") }
    guard let a = BlobClient(pid: pid) else { fail("agent-barrier \(pid): no task port") }
    guard let aBase = a.ensureAgent() else { fail("agent-barrier \(pid): client A install failed: \(a.lastInstallFailure ?? "?")") }
    guard let b = BlobClient(pid: pid) else { fail("agent-barrier \(pid): client B no task port") }
    let bBase = b.ensureAgent()
    let st = b.op(apply: true, wid: bwid)
    print("agent-barrier \(pid) aBase=0x\(String(aBase, radix: 16)) "
          + "bAdopted=\(b.adopted) bBase=\(bBase.map { "0x" + String($0, radix: 16) } ?? "nil") "
          + "sameBase=\(bBase == aBase) adoptReason=[\(b.lastAdoptReason ?? "nil")] op=\(st.map { String(describing: $0) } ?? "nil(\(b.lastOpStage ?? "?"))")")
    a.removeAgent(base: aBase)   // clean teardown drops the record
    exit(b.adopted && bBase == aBase && st == .applied ? 0 : 1)
case "agent-ping":
    // P1a-0 (kept for the record): the extract-right handoff is DEAD on macOS 15 —
    // mach_port_extract_right on a target-allocated name returns KERN_INVALID_CAPITAL (18),
    // measured 2026-10-20, so this path cannot get a send right and never pings.
    // tests/agent.sh drives the live shape: noborder-tool.
    fail("agent-ping \(pid) extract-right is dead on this OS (kr 18); use noborder-tool")
default:
    print(usage)
    exit(2)
}

