// The platform entry (Apple apps): one entry into a platform app's main thread, measured on Chess
// and Safari (macOS 15, M1). XNU kills a process that sets an Apple app's thread state unless the
// app is being debugged (`thread_set_state_allowed`), and an arm64e exception reply cannot move PC
// (a kernel-signed PC is replaced with the current one, an unsigned one is poisoned). So:
//
//  1. Take the task's exception ports (state-identity, ARM_THREAD_STATE64), saving the app's.
//  2. PT_ATTACHEXC: sets CS_DEBUGGED (it outlives the detach). Its SIGSTOP arrives as
//     EXC_SOFTWARE/EXC_SOFT_SIGNAL on the first thread not masking it — the main thread — in SSTOP.
//  3. In that handler: check thread, CS_DEBUGGED and the instruction at PC (the `ret` after `svc`
//     in mach_msg2_trap); suspend every other thread; patch the `ret` to `br x16` (private copy of
//     the page, cache flush); PT_DETACH (legal only in SSTOP; data 0 also cancels the SIGSTOP);
//     reply with x16 = stub, PC/LR as the kernel signed them.
//  4. Give the ports back; wait for the stub's arrival; put the `ret` back (+flush); resume the
//     threads; set go; wait for the stub to leave.
// The reply sets thread state, allowed on a platform target only while it is debugged; without
// CS_DEBUGGED we answer KERN_FAILURE, which sets none. If this process dies while attached, the
// kernel SIGKILLs the target: the traced window is the handler's straight line.
#include "NoBorderAttach.h"
#include "mach_excServer.h"

#include <errno.h>
#include <signal.h>
#include <string.h>
#include <unistd.h>
#include <mach/mach_time.h>
#include <mach/mach_vm.h>
#include <sys/ptrace.h>

int csops(pid_t pid, unsigned int ops, void *useraddr, size_t usersize);

#define CS_OPS_STATUS 0
#define CSF_DEBUGGED 0x10000000u
#define INSN_RET 0xd65f03c0u
#define INSN_BR_X16 0xd61f0200u
#define USER_VA_MASK 0x00007fffffffffffull  // strips PAC bits from a user code pointer
#define EXC_MASKS (EXC_MASK_SOFTWARE | EXC_MASK_BREAKPOINT | EXC_MASK_BAD_ACCESS | EXC_MASK_BAD_INSTRUCTION)
#define MAX_SUSPENDED 1024

static struct {
    pid_t pid;
    mach_port_t task;
    const nb_attach_request *request;
    nb_attach_report *report;
    int attached, done, rescue;
    mach_vm_address_t patch_at;
    uint64_t t_attach, t_detach, t_patch, t_unpatch;
    exception_mask_t masks[EXC_TYPES_COUNT];
    mach_port_t ports[EXC_TYPES_COUNT];
    exception_behavior_t behaviors[EXC_TYPES_COUNT];
    thread_state_flavor_t flavors[EXC_TYPES_COUNT];
    mach_msg_type_number_t count;
    int ports_taken;
    thread_act_t suspended[MAX_SUSPENDED];
    mach_msg_type_number_t suspended_count;
} g;

static union {
    mach_msg_header_t header;
    char bytes[16384];
} g_request, g_reply;

static uint64_t now(void) { return mach_absolute_time(); }

static uint64_t micros(uint64_t from, uint64_t to) {
    mach_timebase_info_data_t tb;
    mach_timebase_info(&tb);
    return to > from ? (to - from) * tb.numer / tb.denom / 1000 : 0;
}

static uint64_t thread_id(thread_act_t thread) {
    thread_identifier_info_data_t info;
    mach_msg_type_number_t n = THREAD_IDENTIFIER_INFO_COUNT;
    if (thread_info(thread, THREAD_IDENTIFIER_INFO, (thread_info_t)&info, &n) != KERN_SUCCESS) return 0;
    return info.thread_id;
}

static int is_debugged(void) {
    uint32_t flags = 0;
    return csops(g.pid, CS_OPS_STATUS, &flags, sizeof flags) == 0 && (flags & CSF_DEBUGGED);
}

static void restore_ports(void) {
    if (!g.ports_taken) return;
    for (mach_msg_type_number_t i = 0; i < g.count; i++) {
        task_set_exception_ports(g.task, g.masks[i], g.ports[i], g.behaviors[i], g.flavors[i]);
        if (MACH_PORT_VALID(g.ports[i])) mach_port_deallocate(mach_task_self(), g.ports[i]);
    }
    g.ports_taken = 0;
}

static int detach_now(void) {
    if (!g.attached) return 0;
    if (ptrace(PT_DETACH, g.pid, (caddr_t)1, 0) != 0) return -1;
    g.attached = 0;
    g.t_detach = now();
    return 0;
}

static uint32_t read_insn(mach_vm_address_t at) {
    uint32_t word = 0;
    mach_vm_size_t got = 0;
    if (mach_vm_read_overwrite(g.task, at, sizeof word, (mach_vm_address_t)&word, &got) != KERN_SUCCESS) return 0;
    return word;
}

static int read_word_is(uint64_t at, uint64_t want) {
    uint64_t value = 0;
    mach_vm_size_t got = 0;
    return mach_vm_read_overwrite(g.task, at, sizeof value, (mach_vm_address_t)&value, &got) == KERN_SUCCESS
        && value == want;
}

static int wait_word(uint64_t at, uint64_t want, uint32_t ms) {
    for (uint32_t i = 0; i < ms * 10; i++) {
        if (read_word_is(at, want)) return 1;
        usleep(100);
    }
    return read_word_is(at, want);
}

// One instruction word into the target's code. `copy` takes a private copy of the shared-cache page
// first; mach_vm_write does no icache maintenance, so flush as debugserver does.
static kern_return_t write_insn(mach_vm_address_t at, uint32_t word, int copy) {
    mach_vm_address_t page = at & ~(mach_vm_address_t)(vm_page_size - 1);
    kern_return_t kr = mach_vm_protect(g.task, page, vm_page_size, FALSE,
                                       VM_PROT_READ | VM_PROT_WRITE | (copy ? VM_PROT_COPY : 0));
    if (kr == KERN_SUCCESS) kr = mach_vm_write(g.task, at, (vm_offset_t)&word, sizeof word);
    kern_return_t kx = mach_vm_protect(g.task, page, vm_page_size, FALSE, VM_PROT_READ | VM_PROT_EXECUTE);
    vm_machine_attribute_val_t flush = MATTR_VAL_CACHE_FLUSH;
    kern_return_t kf = mach_vm_machine_attribute(g.task, at, sizeof word, MATTR_CACHE, &flush);
    return kr != KERN_SUCCESS ? kr : kx != KERN_SUCCESS ? kx : kf;
}

static void unpatch(void) {
    if (!g.patch_at) return;
    if (write_insn(g.patch_at, INSN_RET, 0) != KERN_SUCCESS || read_insn(g.patch_at) != INSN_RET)
        write_insn(g.patch_at, INSN_RET, 1);
    g.patch_at = 0;
    g.t_unpatch = now();
}

static void suspend_others(void) {
    thread_act_array_t list;
    mach_msg_type_number_t n;
    if (task_threads(g.task, &list, &n) != KERN_SUCCESS) return;
    g.report->threads = n;
    for (mach_msg_type_number_t i = 0; i < n; i++) {
        if (thread_id(list[i]) != g.request->main_thread_id && g.suspended_count < MAX_SUSPENDED &&
            thread_suspend(list[i]) == KERN_SUCCESS)
            g.suspended[g.suspended_count++] = list[i];
        else
            mach_port_deallocate(mach_task_self(), list[i]);
    }
    vm_deallocate(mach_task_self(), (vm_address_t)list, n * sizeof *list);
    g.report->suspended = g.suspended_count;
}

static void resume_others(void) {
    for (mach_msg_type_number_t i = 0; i < g.suspended_count; i++) {
        thread_resume(g.suspended[i]);
        mach_port_deallocate(mach_task_self(), g.suspended[i]);
    }
    g.suspended_count = 0;
}

// The attach stop, on `thread`, with the process in SSTOP. Returns the reply code.
static kern_return_t on_attach_stop(thread_act_t thread, int flavor, mach_msg_type_number_t count,
                                    thread_state_t new_state) {
    nb_attach_report *r = g.report;
    if (!is_debugged()) {
        r->result = NB_ATTACH_NOT_DEBUGGED;
        restore_ports();
        detach_now();
        return KERN_FAILURE;  // sets no state: nothing can trip the thread_set_state guard
    }
    arm_thread_state64_t state;
    memcpy(&state, new_state, sizeof state);
    mach_vm_address_t at = state.__pc & USER_VA_MASK;
    uint32_t insn = read_insn(at);
    if (thread_id(thread) != g.request->main_thread_id) {
        r->result = NB_ATTACH_NOT_MAIN;
    } else if (flavor != ARM_THREAD_STATE64 || count != ARM_THREAD_STATE64_COUNT || insn != INSN_RET) {
        r->result = NB_ATTACH_UNEXPECTED_INSN;
        r->err = (int32_t)insn;
    } else {
        suspend_others();
        g.t_patch = now();
        kern_return_t kr = write_insn(at, INSN_BR_X16, 1);
        if (read_insn(at) == INSN_BR_X16) g.patch_at = at;
        if (kr != KERN_SUCCESS) {
            unpatch();
            resume_others();
            r->result = NB_ATTACH_PATCH_FAILED;
            r->err = kr;
        } else if (detach_now() != 0) {
            int err = errno;
            unpatch();
            resume_others();
            ptrace(PT_THUPDATE, g.pid, (caddr_t)(uintptr_t)thread, 0);  // drop the SIGSTOP
            r->result = NB_ATTACH_DETACH_FAILED;
            r->err = err;
            return KERN_SUCCESS;  // unchanged state; the rescue detaches
        } else {
            state.__x[16] = g.request->stub;
            memcpy(new_state, &state, sizeof state);
            r->result = NB_ATTACH_OK;  // provisional: the handshake decides
            return KERN_SUCCESS;
        }
    }
    restore_ports();
    detach_now();
    return KERN_SUCCESS;  // unchanged state (debugged: allowed)
}

kern_return_t catch_mach_exception_raise(mach_port_t exception_port, mach_port_t thread, mach_port_t task,
                                         exception_type_t exception, mach_exception_data_t code,
                                         mach_msg_type_number_t codeCnt) {
    (void)exception_port; (void)thread; (void)task; (void)exception; (void)code; (void)codeCnt;
    return KERN_FAILURE;
}

kern_return_t catch_mach_exception_raise_state(mach_port_t exception_port, exception_type_t exception,
                                               const mach_exception_data_t code, mach_msg_type_number_t codeCnt,
                                               int *flavor, const thread_state_t old_state,
                                               mach_msg_type_number_t old_stateCnt, thread_state_t new_state,
                                               mach_msg_type_number_t *new_stateCnt) {
    (void)exception_port; (void)exception; (void)code; (void)codeCnt; (void)flavor; (void)old_state;
    (void)old_stateCnt; (void)new_state; (void)new_stateCnt;
    return KERN_FAILURE;
}

kern_return_t catch_mach_exception_raise_state_identity(
    mach_port_t exception_port, mach_port_t thread, mach_port_t task, exception_type_t exception,
    mach_exception_data_t code, mach_msg_type_number_t codeCnt, int *flavor, thread_state_t old_state,
    mach_msg_type_number_t old_stateCnt, thread_state_t new_state, mach_msg_type_number_t *new_stateCnt) {
    (void)exception_port;
    memcpy(new_state, old_state, old_stateCnt * sizeof(natural_t));
    *new_stateCnt = old_stateCnt;
    kern_return_t answer = KERN_FAILURE;  // not ours: the next handler decides, as without us
    if (exception == EXC_SOFTWARE && codeCnt > 1 && code[0] == EXC_SOFT_SIGNAL) {
        if (g.rescue) {
            answer = is_debugged() ? KERN_SUCCESS : KERN_FAILURE;
            detach_now();
        } else {
            answer = on_attach_stop(thread, *flavor, old_stateCnt, new_state);
        }
        g.done = 1;
    }
    mach_port_deallocate(mach_task_self(), thread);
    mach_port_deallocate(mach_task_self(), task);
    return answer;
}

// Serve exceptions until one is handled, or `tries` receives of `wait_ms` time out in a row.
static void serve(mach_port_t port, uint32_t wait_ms, int tries) {
    int waits = 0;
    while (!g.done) {
        mach_msg_return_t mr = mach_msg(&g_request.header, MACH_RCV_MSG | MACH_RCV_TIMEOUT, 0, sizeof g_request,
                                        port, wait_ms, MACH_PORT_NULL);
        if (mr == MACH_RCV_TIMED_OUT) {
            if (++waits >= tries) return;
            continue;
        }
        if (mr != MACH_MSG_SUCCESS) return;
        waits = 0;
        mach_exc_server(&g_request.header, &g_reply.header);
        mach_msg(&g_reply.header, MACH_SEND_MSG, g_reply.header.msgh_size, 0, MACH_PORT_NULL,
                 MACH_MSG_TIMEOUT_NONE, MACH_PORT_NULL);
    }
}

// After the reply: the main thread runs `br x16` into the stub and spins there.
static void handshake(void) {
    nb_attach_report *r = g.report;
    int arrived = wait_word(g.request->arrived, 1, g.request->wait_ms);
    unpatch();          // before anything else runs: the site is every thread's way back
    resume_others();
    uint64_t one = 1;
    mach_vm_write(g.task, g.request->go, (vm_offset_t)&one, sizeof one);
    if (!arrived) {
        r->result = NB_ATTACH_NOT_ARRIVED;
    } else if (!wait_word(g.request->arrived, 2, g.request->wait_ms)) {
        r->result = NB_ATTACH_NOT_LEFT;
    }
}

void nb_attach_enter(pid_t pid, mach_port_t task, const nb_attach_request *request, nb_attach_report *report) {
    memset(report, 0, sizeof *report);
    memset(&g, 0, sizeof g);
    g.pid = pid;
    g.task = task;
    g.request = request;
    g.report = report;
    report->result = NB_ATTACH_NO_STOP;

    mach_port_t port = MACH_PORT_NULL;
    kern_return_t kr = mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &port);
    if (kr == KERN_SUCCESS) kr = mach_port_insert_right(mach_task_self(), port, port, MACH_MSG_TYPE_MAKE_SEND);
    if (kr == KERN_SUCCESS) {
        g.count = EXC_TYPES_COUNT;
        kr = task_swap_exception_ports(task, EXC_MASKS, port,
                                       (exception_behavior_t)(EXCEPTION_STATE_IDENTITY | MACH_EXCEPTION_CODES),
                                       ARM_THREAD_STATE64, g.masks, &g.count, g.ports, g.behaviors, g.flavors);
    }
    if (kr != KERN_SUCCESS) {
        report->result = NB_ATTACH_PORTS;
        report->err = kr;
    } else {
        g.ports_taken = 1;
        g.t_attach = now();
        if (ptrace(PT_ATTACHEXC, pid, 0, 0) != 0) {
            report->result = NB_ATTACH_REFUSED;
            report->err = errno;
        } else {
            g.attached = 1;
            serve(port, request->wait_ms, 3);
            if (g.attached) {  // no stop handled yet, or the detach failed: detach in a stop
                g.rescue = 1;
                g.done = 0;
                serve(port, request->wait_ms, 3);  // a late attach stop
                if (g.attached) {
                    g.done = 0;
                    kill(pid, SIGSTOP);
                    serve(port, request->wait_ms, 3);
                    kill(pid, SIGCONT);  // in case a second SIGSTOP landed after the detach
                }
            }
        }
        restore_ports();
        if (report->result == NB_ATTACH_OK) handshake();
    }
    if (port != MACH_PORT_NULL) mach_port_destruct(mach_task_self(), port, -1, 0);
    report->attached_us = micros(g.t_attach, g.t_detach);
    report->patched_us = micros(g.t_patch, g.t_unpatch);
}
