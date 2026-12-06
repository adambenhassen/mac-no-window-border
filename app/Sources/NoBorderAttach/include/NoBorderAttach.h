#ifndef NOBORDER_ATTACH_H
#define NOBORDER_ATTACH_H

#include <mach/mach.h>
#include <stdint.h>
#include <sys/types.h>

/// nb_attach_report.result
enum {
    NB_ATTACH_OK = 0,              // stub arrived and left: patchCall is queued on the main queue
    NB_ATTACH_PORTS = 1,           // could not take the exception ports (err = kr)
    NB_ATTACH_REFUSED = 2,         // PT_ATTACHEXC refused (err = errno)
    NB_ATTACH_NO_STOP = 3,         // the attach stop never arrived
    NB_ATTACH_NOT_MAIN = 4,        // the stop landed on another thread
    NB_ATTACH_NOT_DEBUGGED = 5,    // no CS_DEBUGGED after the attach: answered KERN_FAILURE
    NB_ATTACH_UNEXPECTED_INSN = 6, // the stop PC is not the `ret` after `svc` (err = the word)
    NB_ATTACH_PATCH_FAILED = 7,    // protect/write/flush of the site (err = kr)
    NB_ATTACH_DETACH_FAILED = 8,   // PT_DETACH in the stop (err = errno); rescued
    NB_ATTACH_NOT_ARRIVED = 9,     // the stub did not report arrival in time (site restored)
    NB_ATTACH_NOT_LEFT = 10,       // arrived, but did not report leaving in time
};

typedef struct {
    uint64_t main_thread_id;  // the lowest kernel thread id (MainThread.swift's rule)
    uint64_t stub;            // the blob's patch entry (RX)
    uint64_t arrived;         // patchArrivedSlot's address: the stub writes 1, then 2
    uint64_t go;              // patchGoSlot's address: we write 1 once the `ret` is back
    uint32_t wait_ms;         // bound per phase (stop, arrival, leaving)
} nb_attach_request;

typedef struct {
    int32_t result;
    int32_t err;
    uint32_t suspended;       // other threads held while the site was patched
    uint32_t threads;
    uint64_t attached_us;     // PT_ATTACHEXC → PT_DETACH
    uint64_t patched_us;      // site patched → restored
} nb_attach_report;

/// One entry into an Apple platform app's main thread through a short debugger attach. See
/// attach.c. Not reentrant.
void nb_attach_enter(pid_t pid, mach_port_t task, const nb_attach_request *request, nb_attach_report *report);

#endif
