import XCTest
@testable import NoBorderNative

/// A dropped client frees what it holds: its sender thread, its reply port, and its references to
/// the bootstrap port. The engine drops one on every refused-install retry, pid reuse and adopt
/// give-up; each used to leak a thread and its ports for the process's life (one refused app: ~5,000
/// clients in 6.5 h, 2026-10-29 log). A client of our own pid needs no task_for_pid. The slack (2)
/// absorbs unrelated threads and ports the test process makes; a leak is one per client (20).
final class BlobClientTeardownTests: XCTestCase {
    func testDroppedClientsFreeTheirThreadsAndPorts() {
        let threads = threadCount(), names = portNameCount(), refs = bootstrapSendRefs()
        XCTAssertGreaterThan(threads, 0); XCTAssertGreaterThan(names, 0); XCTAssertGreaterThan(refs, 0)
        for _ in 0..<20 { XCTAssertNotNil(BlobClient(pid: getpid())) }
        // A sender thread exits after its client's deinit signals it: give the threads a moment.
        let deadline = Date().addingTimeInterval(2)
        while (threadCount() > threads + 2 || portNameCount() > names + 2) && Date() < deadline {
            usleep(10_000)
        }
        // Each helper answers -1 on a failed query, which would pass every upper bound: read once, assert > 0.
        let finalThreads = threadCount(), finalNames = portNameCount(), finalRefs = bootstrapSendRefs()
        XCTAssertGreaterThan(finalThreads, 0); XCTAssertGreaterThan(finalNames, 0); XCTAssertGreaterThan(finalRefs, 0)
        XCTAssertLessThanOrEqual(finalThreads, threads + 2, "each sender thread ends with its client")
        XCTAssertLessThanOrEqual(finalNames, names + 2, "reply ports and thread names are freed")
        XCTAssertLessThanOrEqual(finalRefs, refs + 2, "bootstrap references are released")
        XCTAssertGreaterThanOrEqual(finalRefs, refs - 2, "bootstrap references are not over-released")
    }

    private func threadCount() -> Int {
        var list: thread_act_array_t?
        var count: mach_msg_type_number_t = 0
        guard task_threads(mach_task_self_, &list, &count) == KERN_SUCCESS, let list else { return -1 }
        for i in 0..<Int(count) { mach_port_deallocate(mach_task_self_, list[i]) }
        vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: list)),
                      vm_size_t(Int(count) * MemoryLayout<thread_act_t>.stride))
        return Int(count)
    }

    private func portNameCount() -> Int {
        var names: mach_port_name_array_t?
        var nameCount: mach_msg_type_number_t = 0
        var types: mach_port_type_array_t?
        var typeCount: mach_msg_type_number_t = 0
        guard mach_port_names(mach_task_self_, &names, &nameCount, &types, &typeCount) == KERN_SUCCESS
        else { return -1 }
        if let names {
            vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: names)),
                          vm_size_t(Int(nameCount) * MemoryLayout<mach_port_name_t>.stride))
        }
        if let types {
            vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: types)),
                          vm_size_t(Int(typeCount) * MemoryLayout<mach_port_type_t>.stride))
        }
        return Int(nameCount)
    }

    private func bootstrapSendRefs() -> Int {
        var refs: mach_port_urefs_t = 0
        guard mach_port_get_refs(mach_task_self_, bootstrap_port, mach_port_right_t(MACH_PORT_RIGHT_SEND),
                                 &refs) == KERN_SUCCESS else { return -1 }
        return Int(refs)
    }
}
