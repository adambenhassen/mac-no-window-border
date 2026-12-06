import Darwin
import Foundation
import NoBorderAttach

/// Apple platform apps (Safari, Finder, …), behind the menu's "Include Apple apps". A short
/// PT_ATTACHEXC marks the app CS_DEBUGGED — until it quits: that is the toggle's security cost —
/// and its stop is used to send the main thread's way back from mach_msg2_trap into the blob's patch
/// entry (`NoBorderAttach`). Never thread_set_state on these apps: XNU kills the caller.
public enum PlatformEntry {
    private static let lock = NSLock()
    private static var on = false

    /// The menu's "Include Apple apps" (off by default). EngineManager sets it; the scan loop reads it.
    public static var isOn: Bool {
        get { lock.lock(); defer { lock.unlock() }; return on }
        set { lock.lock(); on = newValue; lock.unlock() }
    }

    /// CPU families the route was proven on. A Mac whose code-signing monitor answers "not
    /// debugged" despite CS_DEBUGGED would kill NoBorder on the exception reply, and nothing user
    /// space can read tells that in advance, so untested hardware is refused.
    /// 0x1b588bb3 = CPUFAMILY_ARM_FIRESTORM_ICESTORM (M1 family): Phase 0 + Chess soak, 2026-12-06.
    public static let testedCPUFamilies: Set<UInt32> = [0x1B58_8BB3]

    public static func cpuFamily() -> UInt32? {
        var value: UInt32 = 0
        var size = MemoryLayout<UInt32>.size
        guard sysctlbyname("hw.cpufamily", &value, &size, nil, 0) == 0 else { return nil }
        return value
    }

    public static var hardwareTested: Bool { cpuFamily().map(testedCPUFamilies.contains) ?? false }

    /// Whether a platform target may be entered at all.
    public static var allowed: Bool { isOn && hardwareTested }

    /// Refusals that hold for the process's life (`AgentEngine.isPermanentRefusal`).
    public static let attachRefused = "platform-attach-refused"
    public static let notDebugged = "platform-not-debugged"
    public static let patchFailed = "platform-patch-failed"
    public static let permanentRefusals: Set<String> = [attachRefused, notDebugged, patchFailed]

    /// dispatch_async_f, from this process: Apple silicon has one (arm64e) shared cache, mapped at
    /// the same address in arm64 and arm64e processes alike (measured 2026-12-06).
    static let dispatchAsyncF: UInt64? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "dispatch_async_f") else { return nil }  // RTLD_DEFAULT
        return UInt64(UInt(bitPattern: symbol))
    }()

    public enum Outcome: Equatable {
        /// The stub ran its handshake: patchCall is queued on the main queue.
        case entered
        /// The site is restored but the stub's handshake did not finish in time; patchCall may
        /// still run. Keep the pages.
        case late
        /// Nothing of ours runs in the target: release what was prepared.
        case refused(String)
    }

    /// One entry. `arrived`/`go` are the absolute addresses of patchArrivedSlot/patchGoSlot, both 0.
    static func enter(pid: pid_t, task: mach_port_t, mainID: UInt64, stub: UInt64,
                      arrived: UInt64, go: UInt64) -> (outcome: Outcome, detail: String) {
        var request = nb_attach_request(main_thread_id: mainID, stub: stub, arrived: arrived, go: go, wait_ms: 2000)
        var report = nb_attach_report()
        nb_attach_enter(pid, task, &request, &report)
        let detail = "result=\(report.result) err=\(report.err) suspended=\(report.suspended)/\(report.threads)"
            + " attached_us=\(report.attached_us) patched_us=\(report.patched_us)"
        return (outcome(of: report.result), detail)
    }

    static func outcome(of result: Int32) -> Outcome {
        switch Int(result) {
        case NB_ATTACH_OK: return .entered
        case NB_ATTACH_NOT_ARRIVED, NB_ATTACH_NOT_LEFT: return .late
        case NB_ATTACH_REFUSED: return .refused(attachRefused)
        case NB_ATTACH_NOT_DEBUGGED: return .refused(notDebugged)
        case NB_ATTACH_PATCH_FAILED: return .refused(patchFailed)
        case NB_ATTACH_NOT_MAIN: return .refused("platform-stop-not-main")
        case NB_ATTACH_UNEXPECTED_INSN: return .refused("platform-stop-not-ret")
        case NB_ATTACH_NO_STOP: return .refused("platform-no-stop")
        case NB_ATTACH_PORTS: return .refused("platform-exception-ports")
        case NB_ATTACH_DETACH_FAILED: return .refused("platform-detach-failed")
        default: return .refused("platform-result-\(result)")
        }
    }
}
