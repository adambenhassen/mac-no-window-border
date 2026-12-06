import Foundation
import XCTest
@testable import NoBorderNative

/// Audits the agent blob: every new encoding cross-checked against the system assembler (the
/// AssemblerCheck convention), and every word of the built code decoded to prove the properties
/// the hand-encoders cannot show by themselves — verdict 6's audit list: no callee-saved
/// register is written, x18 is untouched, SP is 16-aligned at every call and balanced at the
/// return, and every store lands on the state page, the stack, or a digits cursor — never the
/// code page.
final class AgentBlobTests: XCTestCase {
    func testEncodingsAgainstSystemAssembler() throws {
        let asm = AssemblerCheck()
        guard asm.available else { throw XCTSkip("no clang/otool") }
        // (hand-written assembly, our words). Branches are label-relative; each pair is a
        // self-contained fragment.
        let cases: [([String], [UInt32])] = [
            (["movk x3, #0x1234", "movk x3, #0x1234, lsl #16", "movk x3, #0x1234, lsl #32",
              "movk x3, #0x1234, lsl #48"],
             [Arc64.movk(dst: 3, value: 0x1234, shift: 0), Arc64.movk(dst: 3, value: 0x1234, shift: 16),
              Arc64.movk(dst: 3, value: 0x1234, shift: 32), Arc64.movk(dst: 3, value: 0x1234, shift: 48)]),
            (["movz x7, #0x1234"], [Arc64.movz64(dst: 7, value: 0x1234)]),
            // The chain, spelled: movImm64 is these four words in this order.
            (["movz x7, #0xcdef", "movk x7, #0x90ab, lsl #16", "movk x7, #0x5678, lsl #32",
              "movk x7, #0x1234, lsl #48"],
             Arc64.movImm64(dst: 7, value: 0x1234_5678_90ab_cdef)),
            (["ldr w4, [x1, #20]", "ldr w5, [x6, #0]"],
             [Arc64.ldr32(dst: 4, base: 1, offset: 20), Arc64.ldr32(dst: 5, base: 6, offset: 0)]),
            (["ldr d0, [x17, #8]", "ldr d1, [x17, #0]"],
             [Arc64.ldrd(dst: 0, base: 17, offset: 8), Arc64.ldrd(dst: 1, base: 17, offset: 0)]),
            (["fadd d0, d0, d1", "fadd d2, d4, d3"],
             [Arc64.faddD(dst: 0, lhs: 0, rhs: 1), Arc64.faddD(dst: 2, lhs: 4, rhs: 3)]),
            (["str w4, [sp, #4]", "str w5, [x8, #0]"],
             [Arc64.str32(src: 4, base: 31, offset: 4), Arc64.str32(src: 5, base: 8, offset: 0)]),
            (["ldrb w7, [x5, #1]", "ldrb w9, [x16, #0]"],
             [Arc64.ldrb(dst: 7, base: 5, offset: 1), Arc64.ldrb(dst: 9, base: 16, offset: 0)]),
            (["strb w7, [x4, #8]", "strb wzr, [x8, #0]"],
             [Arc64.strb(src: 7, base: 4, offset: 8), Arc64.strb(src: 31, base: 8, offset: 0)]),
            (["cmp x16, #2004", "cmp xzr, xzr"],
             [Arc64.cmpImm(src: 16, imm: 2004), Arc64.cmpReg(lhs: 31, rhs: 31)]),
            (["cmp x5, x9"], [Arc64.cmpReg(lhs: 5, rhs: 9)]),
            (["add x7, x7, #1", "sub x5, x4, #1"],
             [Arc64.addImmBytes(dst: 7, src: 7, imm: 1), Arc64.subImmBytes(dst: 5, src: 4, imm: 1)]),
            (["add x1, x2, x3", "sub x7, x3, x6"],
             [Arc64.addReg(dst: 1, lhs: 2, rhs: 3), Arc64.subReg(dst: 7, lhs: 3, rhs: 6)]),
            (["udiv x5, x3, x16"], [Arc64.udiv(dst: 5, lhs: 3, rhs: 16)]),
            (["madd x6, x5, x16, xzr"], [Arc64.madd(dst: 6, lhs: 5, rhs: 16, addend: 31)]),
            (["L: b L", "L2: cbz x16, L2", "L3: cbnz x3, L3", "L4: b.hs L4", "L5: b.ne L5"],
             [Arc64.b(immediate: 0), Arc64.cbz(src: 16, immediate: 0), Arc64.cbz(src: 3, immediate: 0, nonzero: true),
              Arc64.bCond(2, immediate: 0), Arc64.bCond(1, immediate: 0)]),
            // The observer/teardown slots live past 2728; the remove block and the blob read/write
            // them with scaled-immediate ldr/str. These pin the encoding at the exact offsets (the
            // historical "2040 ceiling" was a slot collision, not a field limit) against clang.
            (["ldr x16, [x0, #2768]", "ldr x0, [x17, #2760]", "str x0, [x17, #2760]",
              "ldr x16, [x17, #2728]", "ldr x16, [x17, #2744]"],
             [Arc64.ldr(dst: 16, base: 0, offset: AgentBlob.teardownAddrSlot),
              Arc64.ldr(dst: 0, base: 17, offset: AgentBlob.observerRefSlot),
              Arc64.str(src: 0, base: 17, offset: AgentBlob.observerRefSlot),
              Arc64.ldr(dst: 16, base: 17, offset: AgentBlob.observerCreateSlot),
              Arc64.ldr(dst: 16, base: 17, offset: AgentBlob.observerInvalidateSlot)]),
        ]
        for (lines, words) in cases {
            let hand = try asm.bytes(forHand: lines)
            let ours = try asm.bytes(forWords: words)
            XCTAssertEqual(hand, ours, "encoding mismatch for \(lines)")
        }
    }

    /// A backward `b`: the 26-bit field is the whole mask — a wider mask traps the Int→UInt32
    /// conversion on the negative shift (measured 2026-10-21, the first backward branch in the
    /// blob). The word is the system assembler's: clang of `mov w16, #0; L1: b L1-8` disassembles
    /// to 52800010 17fffffe.
    func testBackwardBranchEncoding() {
        XCTAssertEqual(Arc64.b(immediate: -8), 0x17FF_FFFE)
        XCTAssertEqual(Arc64.b(immediate: 0), 0x1400_0000)
    }

    func testBuildManifest() {
        let built = AgentBlob.build(pid: 4242)
        func word(_ at: Int) -> UInt64 {
            built.state.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: at, as: UInt64.self) }
        }
        XCTAssertEqual(word(AgentBlob.magicSlot), AgentBlob.magic)
        XCTAssertEqual(word(AgentBlob.versionSlot), AgentBlob.version)
        XCTAssertEqual(word(AgentBlob.pidSlot), 4242)
        XCTAssertEqual(word(AgentBlob.entryOffSlot), 0)
        XCTAssertEqual(word(AgentBlob.cbOffSlot), UInt64(built.cbOff))
        XCTAssertEqual(word(AgentBlob.codeLenSlot), UInt64(built.code.count * 4))
        XCTAssertLessThanOrEqual(built.code.count * 4, AgentBlob.pageSize, "the code fits its page")
    }

    /// The observer slots (P1e) are genuinely free: distinct, 8-aligned, past the highest slot the
    /// blob ever writes (`selLoopCountSlot`+8 = 2728 — the misdiagnosed "2040 ldr limit" on
    /// `machPortRefSlot` was a slot collision, not an encoding ceiling), and inside the state page.
    func testObserverSlotsAreFreeAndDistinct() {
        let slots = [AgentBlob.observerCreateSlot, AgentBlob.observerAddSlot,
                     AgentBlob.observerInvalidateSlot, AgentBlob.observerCbAddrSlot,
                     AgentBlob.observerRefSlot, AgentBlob.teardownAddrSlot]
        XCTAssertEqual(Set(slots).count, slots.count, "observer slots overlap")
        for slot in slots {
            XCTAssertGreaterThanOrEqual(slot, AgentBlob.selLoopCountSlot + 8, "slot \(slot) collides with a written slot")
            XCTAssertEqual(slot % 8, 0, "slot \(slot) is not 8-aligned")
            XCTAssertLessThan(slot + 8, AgentBlob.pageSize, "slot \(slot) overruns the state page")
        }
    }

    /// The observer callback and the teardown subroutine are assembled, 16-aligned, and the whole
    /// code still fits the code page. The installer patches their absolute addresses into
    /// `observerCbAddrSlot` / `teardownAddrSlot`.
    func testObserverAndTeardownAreBuilt() {
        let built = AgentBlob.build(pid: 7)
        XCTAssertEqual(built.observerOff % 16, 0, "the observer entry is 16-aligned")
        XCTAssertEqual(built.teardownOff % 16, 0, "the teardown entry is 16-aligned")
        XCTAssertGreaterThan(built.observerWordCount, 0)
        XCTAssertGreaterThan(built.teardownWordCount, 0)
        XCTAssertLessThanOrEqual(built.code.count * 4, AgentBlob.pageSize, "the code still fits its page")
    }

    /// `AgentAddresses.current()` resolves the three new CFRunLoopObserver symbols on this OS, and
    /// they stay out of `.table` (so the 22-entry table — and `cbAddrSlot=240` below it — is
    /// unmoved). The installer prefills them into the fresh observer slots instead.
    func testObserverAddressesResolveAndStayOutOfTable() throws {
        guard let a = AgentAddresses.current() else { throw XCTSkip("no agent addresses") }
        XCTAssertNotEqual(a.cfRunLoopObserverCreate, 0)
        XCTAssertNotEqual(a.cfRunLoopAddObserver, 0)
        XCTAssertNotEqual(a.cfRunLoopObserverInvalidate, 0)
        XCTAssertEqual(a.table.count, 22, "the function table must not grow")
        XCTAssertFalse(a.table.contains(a.cfRunLoopObserverCreate))
        XCTAssertFalse(a.table.contains(a.cfRunLoopAddObserver))
        XCTAssertFalse(a.table.contains(a.cfRunLoopObserverInvalidate))
    }

    // MARK: the word audit

    private struct Decoded {
        var word: UInt32
        var name: String
        var writes: [Int]        // destination/rt registers
        var base: Int?           // memory base register, when the instruction reads/writes memory
        var isStore: Bool
        var isCall: Bool
        var spDelta: Int
        var terminates: Bool     // ret
    }

    /// The blob's exact instruction set, decoded by opcode pattern. Anything outside it is a
    /// failure: an instruction the audit has not considered is exactly what this test is for.
    private func decode(_ word: UInt32) -> Decoded? {
        func rd(_ w: UInt32) -> Int { Int(w & 0x1F) }
        func rn(_ w: UInt32) -> Int { Int((w >> 5) & 0x1F) }
        func imm12(_ w: UInt32) -> Int { Int((w >> 10) & 0xFFF) }
        func add(_ name: String, writes: [Int] = [], base: Int? = nil, isStore: Bool = false,
                 isCall: Bool = false, spDelta: Int = 0, terminates: Bool = false) -> Decoded {
            Decoded(word: word, name: name, writes: writes, base: base, isStore: isStore,
                    isCall: isCall, spDelta: spDelta, terminates: terminates)
        }
        if word == 0xD65F_03C0 { return add("ret", terminates: true) }
        // paciza / xpaci x<d>: pointer-auth sign / strip, register-only (writes Rd, no memory).
        if word & 0xFFFF_FFE0 == 0xDAC1_23E0 { return add("paciza", writes: [rd(word)]) }
        if word & 0xFFFF_FFE0 == 0xDAC1_43E0 { return add("xpaci", writes: [rd(word)]) }
        if word & 0xD63F_0000 == 0xD63F_0000 { return add("blr", isCall: true) }
        if word & 0xD61F_0000 == 0xD61F_0000 { return add("br", isCall: true) }
        if (word & 0x7F00_0000) == 0x3400_0000 { return add("cbz") }
        if (word & 0x7F00_0000) == 0x3500_0000 { return add("cbnz") }
        if word & 0xFC00_0000 == 0x1400_0000 { return add("b") }
        if word & 0xFF00_0010 == 0x5400_0000 { return add("b.cond") }
        if word & 0x9F00_0000 == 0x1000_0000 { return add("adr", writes: [rd(word)]) }
        if word & 0xFF80_0000 == 0x5280_0000 { return add("movz", writes: [rd(word)]) }
        if word & 0xFF80_0000 == 0xD280_0000 { return add("movz64", writes: [rd(word)]) }
        if word & 0xFF80_0000 == 0xF280_0000 { return add("movk", writes: [rd(word)]) }
        if word & 0xFFE0_FFE0 == 0xAA00_03E0 { return add("mov", writes: [rd(word)]) }
        if word & 0xFFE0_FC00 == 0xCB00_0000 { return add("sub", writes: [rd(word)]) }
        if word & 0xFFE0_FC00 == 0x8B00_0000 { return add("add", writes: [rd(word)]) }
        if word & 0x7FE0_FC00 == 0x1AC0_0800 { return add("udiv", writes: [rd(word)]) }
        if word & 0x7FE0_8000 == 0x1B00_0000 { return add("madd", writes: [rd(word)]) }
        if word & 0xFF20_0000 == 0x2A00_0000 { return add("orr w", writes: [rd(word)]) }   // lsl32
        if word & 0xFFC0_0000 == 0xF100_0000 { return add("cmp imm") }   // subs XZR: Rd/imm/Rn excluded
        if word & 0xFFE0_0000 == 0xEB00_0000 { return add("cmp reg") }
        if word & 0xFFC0_0000 == 0xD100_0000, rd(word) == 31, rn(word) == 31 {
            return add("sub sp", writes: [31], spDelta: -imm12(word))
        }
        if word & 0xFFC0_0000 == 0x9100_0000, rd(word) == 31, rn(word) == 31 {
            return add("add sp", writes: [31], spDelta: imm12(word))
        }
        if word & 0xFFC0_0000 == 0xD100_0000 { return add("sub", writes: [rd(word)]) }
        if word & 0xFFC0_0000 == 0x9100_0000 { return add("add", writes: [rd(word)]) }
        if word & 0xFFC0_0000 == 0xF940_0000 { return add("ldr", writes: [rd(word)], base: rn(word)) }
        if word & 0xFFC0_0000 == 0xF900_0000 { return add("str", writes: [], base: rn(word), isStore: true) }
        // ldr d, [x, #imm]: an FP destination. The audit tracks GPRs only — d0-d7 are
        // caller-saved across every call (AAPCS), and the store/state-page rules are about
        // memory bases, which this check still enforces.
        if word & 0xFFC0_0000 == 0xFD40_0000 { return add("ldr d", writes: [], base: rn(word)) }
        if word & 0xFFC0_0000 == 0xFD00_0000 { return add("str d", writes: [], base: rn(word), isStore: true) }
        // fadd d,d,d: FP-only, caller-saved, no memory base (the wake timer's fire date).
        if word & 0x7FC0_FC00 == 0x1E40_2800 { return add("fadd d", writes: []) }
        if word & 0xFFC0_0000 == 0xB940_0000 { return add("ldr w", writes: [rd(word)], base: rn(word)) }
        if word & 0xFFC0_0000 == 0xB900_0000 { return add("str w", writes: [], base: rn(word), isStore: true) }
        if word & 0xFFC0_0000 == 0x3940_0000 { return add("ldrb", writes: [rd(word)], base: rn(word)) }
        if word & 0xFFC0_0000 == 0x3900_0000 { return add("strb", writes: [], base: rn(word), isStore: true) }
        // stp/ldp signed offset, 64-bit: bits 31-30 = 10, 29-27 = 010/011, 26 = 1.
        if word & 0x3FC0_0000 == 0x2900_0000 { return add("stp", base: rn(word), isStore: true) }
        if word & 0x3FC0_0000 == 0x2940_0000 {
            return add("ldp", writes: [Int(word & 0x1F), Int((word >> 10) & 0x1F)], base: rn(word))
        }
        return nil
    }

    private func audit(_ words: ArraySlice<UInt32>, label: String, storeBases: Set<Int>, loadBases: Set<Int>) {
        var sp = 0
        var pairSaved = false
        for (index, word) in words.enumerated() {
            // The frame pair, once saved, may be rewritten: the frame-pointer setup and the
            // ldp that restores it are the function's own business (the callee-saved promise is
            // to the caller, and the save came first).
            if (word & 0x3FC0_0000) == 0x2900_0000, word & 0x1F == 29, (word >> 10) & 0x1F == 30 {
                pairSaved = true
            }
            guard let decoded = decode(word) else {
                let at = (index + words.startIndex) * 4
                return XCTFail("at \(label)+\(at): word 0x" + String(word, radix: 16) +
                    " is not an instruction the audit knows")
            }
            for register in decoded.writes {
                // The block prologue gave libdispatch back x19-x28; the entry and callback
                // promise the same. x29/x30 come back only through the ldp that pairs with the
                // stp that saved them. x18 belongs to the platform (Apple reserves it).
                if register == 18 {
                    XCTFail("at \(label)+\(index * 4): \(decoded.name) writes x18")
                }
                if (19...28).contains(register) {
                    XCTFail("at \(label)+\(index * 4): \(decoded.name) writes callee-saved x\(register)")
                }
                if (29...30).contains(register), !pairSaved {
                    XCTFail("at \(label)+\(index * 4): \(decoded.name) writes x\(register) before the save pair")
                }
            }
            if let base = decoded.base {
                if decoded.isStore, !storeBases.contains(base) {
                    XCTFail("at \(label)+\(index * 4): store through x\(base)")
                }
                if !decoded.isStore, !loadBases.contains(base) {
                    XCTFail("at \(label)+\(index * 4): load through x\(base)")
                }
            }
            sp += decoded.spDelta
            if decoded.isCall {
                XCTAssertEqual(sp % 16, 0, "\(label)+\(index * 4): call with SP misaligned (\(sp))")
            }
            if decoded.terminates {
                XCTAssertEqual(sp, 0, "\(label)+\(index * 4): \(label) does not balance its stack (\(sp))")
            }
        }
    }

    /// The key read's selector slot lies past `cfMachPortCreateWithPortSlot` (the highest other
    /// slot), is 8-aligned, and fits inside the state page.
    func testKeyReadSlotIsFreeAndPastEveryOtherSlot() {
        XCTAssertGreaterThanOrEqual(AgentBlob.selIsKeyWindowSlot, AgentBlob.cfMachPortCreateWithPortSlot + 8)
        XCTAssertEqual(AgentBlob.selIsKeyWindowSlot % 8, 0)
        XCTAssertLessThan(AgentBlob.selIsKeyWindowSlot + 8, AgentBlob.pageSize)
    }

    /// The word index a `b`, `b.cond` or `cbz` at `index` jumps to.
    private func target(of words: [UInt32], at index: Int) -> Int {
        let word = words[index]
        if word & 0xFC00_0000 == 0x1400_0000 {                                   // b: imm26
            return index + Int(Int32(bitPattern: (word & 0x03FF_FFFF) << 6) >> 6)
        }
        return index + Int(Int32(bitPattern: ((word >> 5) & 0x7FFFF) << 13) >> 13)   // imm19
    }

    /// The entry resolves the selector 32 bytes past `windowNumber` — the next name in the block,
    /// which is `isKeyWindow` — and stores it in its slot.
    func testTheEntryResolvesIsKeyWindowIntoItsSlot() throws {
        let built = AgentBlob.build(pid: 4242)
        let entry = Array(built.code[0..<built.entryWordCount])
        let store = try XCTUnwrap(entry.firstIndex(of: Arc64.str(src: 0, base: 17, offset: AgentBlob.selIsKeyWindowSlot)))
        XCTAssertEqual(entry[store - 1], Arc64.ldr(dst: 17, base: 31, offset: 56))
        XCTAssertEqual(entry[store - 3], Arc64.blr(16), "the sel_registerName call")
        XCTAssertEqual(entry[store - 6], Arc64.str(src: 1, base: 17, offset: AgentBlob.selNameCursorSlot))
        XCTAssertEqual(entry[store - 7], Arc64.addImmBytes(dst: 1, src: 1, imm: 32), "one name on")
        let number = try XCTUnwrap(entry.firstIndex(of: Arc64.str(src: 0, base: 17, offset: AgentBlob.selWindowNumberSlot)))
        XCTAssertEqual(entry[number - 7], Arc64.addImmBytes(dst: 1, src: 1, imm: 32), "windowNumber steps on too")
        XCTAssertLessThan(number, store, "windowNumber first, then isKeyWindow")
        let text = String(decoding: built.code.withUnsafeBytes { Array($0) }, as: UTF8.self)
        let numberName = try XCTUnwrap(text.range(of: "windowNumber\0"))
        let keyName = try XCTUnwrap(text.range(of: "isKeyWindow\0"))
        XCTAssertEqual(text.utf8.distance(from: numberName.lowerBound, to: keyName.lowerBound), 32,
                       "isKeyWindow is the name after windowNumber")
    }

    /// 3003 reaches opGo as mode 3; after the session gate mode 3 takes the read path; a nil
    /// window answers notFound; the getter's BOOL picks notKey or isKey; both reach the one ACK,
    /// which copies the status slot into the message.
    func testTheKeyReadIsDispatchedReadAndAnswered() throws {
        let built = AgentBlob.build(pid: 4242)
        let cbStart = built.cbOff / 4
        let cb = Array(built.code[cbStart..<(cbStart + built.cbWordCount)])
        func isCbz(_ word: UInt32, register: UInt32) -> Bool { word & 0x7F00_001F == 0x3400_0000 | register }
        let cmpKey = try XCTUnwrap(cb.firstIndex(of: Arc64.cmpImm(src: 16, imm: 3003)))
        let cmpApply = try XCTUnwrap(cb.firstIndex(of: Arc64.cmpImm(src: 16, imm: 3001)))
        let opK = target(of: cb, at: cmpKey + 1)
        let opA = target(of: cb, at: cmpApply + 1)
        XCTAssertEqual(cb[opK], Arc64.movz(dst: 9, value: 3))
        XCTAssertEqual(cb[opA], Arc64.movz(dst: 9, value: 1))
        let opGo = target(of: cb, at: opA + 1)
        XCTAssertEqual(target(of: cb, at: opK + 1), opGo, "both reach opGo")
        XCTAssertEqual(cb[opGo], Arc64.strZero(base: 31, offset: 56), "opGo clears the drain flag")
        let gate = try XCTUnwrap((0..<(cb.count - 1)).first {
            cb[$0] == Arc64.ldr(dst: 16, base: 31, offset: 96) && cb[$0 + 1] == Arc64.cmpImm(src: 16, imm: 3)
        })
        let read = target(of: cb, at: gate + 2)
        // tMsgSend is private to AgentBlob: both calls must load the same table slot.
        let msgSend = cb[read + 3]
        XCTAssertEqual(cb[read + 8], msgSend, "both reads go through the one objc_msgSend slot")
        XCTAssertEqual(Array(cb[read..<(read + 10)]),
                       [Arc64.ldr(dst: 17, base: 31, offset: 64),
                        Arc64.ldr(dst: 0, base: 17, offset: AgentBlob.nsAppClassSlot),
                        Arc64.ldr(dst: 1, base: 17, offset: AgentBlob.selSharedAppSlot),
                        msgSend,
                        Arc64.blr(16),
                        Arc64.ldr(dst: 17, base: 31, offset: 64),
                        Arc64.ldr(dst: 1, base: 17, offset: AgentBlob.selWindowSlot),
                        Arc64.ldr(dst: 2, base: 31, offset: 88),
                        msgSend,
                        Arc64.blr(16)])
        XCTAssertTrue(isCbz(cb[read + 10], register: 0), "a nil window branches away")
        let notFound = target(of: cb, at: read + 10)
        XCTAssertEqual(Array(cb[notFound..<(notFound + 2)]),
                       [Arc64.movz(dst: 16, value: UInt16(AgentBlob.statusNotFound)),
                        Arc64.str(src: 16, base: 31, offset: 144)])
        let shift = read + 15
        XCTAssertEqual(cb[shift], Arc64.lsl32(dst: 16, src: 0, amount: 24))
        XCTAssertEqual(Array(cb[(read + 11)..<(read + 15)]),
                       [Arc64.ldr(dst: 17, base: 31, offset: 64),
                        Arc64.ldr(dst: 1, base: 17, offset: AgentBlob.selIsKeyWindowSlot),
                        msgSend,
                        Arc64.blr(16)])
        XCTAssertEqual(cb[shift + 1], Arc64.movz(dst: 15, value: UInt16(AgentBlob.statusNotKey)))
        XCTAssertTrue(isCbz(cb[shift + 2], register: 16), "cbz, not cbnz: a clear BOOL keeps notKey")
        XCTAssertEqual(target(of: cb, at: shift + 2), shift + 4)
        XCTAssertEqual(cb[shift + 3], Arc64.movz(dst: 15, value: UInt16(AgentBlob.statusIsKey)))
        XCTAssertEqual(cb[shift + 4], Arc64.str(src: 15, base: 31, offset: 144))
        let ack = target(of: cb, at: shift + 5)
        XCTAssertEqual(target(of: cb, at: notFound + 2), ack, "notFound reaches the same ACK")
        XCTAssertEqual(cb[ack], Arc64.ldr(dst: 16, base: 31, offset: 56), "the ACK path's drain check")
        XCTAssertTrue((ack..<(cb.count - 1)).contains {
            cb[$0] == Arc64.ldr(dst: 16, base: 31, offset: 144) && cb[$0 + 1] == Arc64.str(src: 16, base: 31, offset: 40)
        }, "the ACK copies the status slot into the message")
    }

    func testTheManifestSaysTheAgentAnswersKeyReads() {
        XCTAssertEqual(AgentBlob.version, 3)
    }

    /// The whole code page, both functions: stores land on the stack (sp), the state page (x17),
    /// or the itoa digits cursors (x4/x8 — cursors over the state page, checked to exist by the
    /// next test); loads read the state (x17), the self-pointer (x0 through the table), the RX
    /// strings (x1), the borrowed message (x1), and the scan cursors (x5/x9). No store reads
    /// through the code page, and the decode knows every instruction the builders emit.
    func testCodeAudit() {
        let built = AgentBlob.build(pid: 1)
        audit(built.code[0..<built.entryWordCount], label: "entry",
              storeBases: [31, 17, 2, 4, 8], loadBases: [0, 1, 5, 9, 16, 17, 31])
        // The op path adds x2/x3: the row cursor and the captured-originals base (frame and
        // state keep their usual roles; x16 stays for the kCFRunLoopDefaultMode dereference).
        audit(built.code[built.cbOff / 4..<built.cbOff / 4 + built.cbWordCount], label: "callback",
              storeBases: [31, 17, 2, 3], loadBases: [0, 1, 2, 3, 9, 16, 17, 31])
        // The wake timer entry (P1c): stores land on the frame and the state page only;
        // loads come from the frame, state, and the mode-pointer dereference (x16).
        audit(built.code[built.timerOff / 4..<built.timerOff / 4 + built.timerWordCount],
              label: "timer", storeBases: [31, 17], loadBases: [31, 17, 16])
        // The teardown subroutine (P1d/P1e/P1f): stores land on the frame (31 — state base, the
        // P1f restore-loop index, the Method), the state page (x17 — the kept-pages flag and the
        // zeroed released slots), and the op-table row cursor (x2 — the row-retire loop); loads come
        // from the frame, the state page (x17), and the override-class/op-table cursor (x2).
        audit(built.code[built.teardownOff / 4..<built.teardownOff / 4 + built.teardownWordCount],
              label: "teardown", storeBases: [31, 17, 2], loadBases: [31, 17, 2])
        // The border observer (P1e/P1f): stores land on the frame (31), the state page (x17 — depth
        // counter and the override-class table count), the row cursor (x2 — the ensured flag bit),
        // and the class-table cursor (x3); loads come from the frame, the state page, the row cursor,
        // and the class-table cursor.
        audit(built.code[built.observerOff / 4..<built.observerOff / 4 + built.observerWordCount],
        // x1 is also a load base: the install guard reads [curImp-8] (the magic before a leftover
        // override's IMP) through x1 to recognize and reclaim a NoBorder override from any instance.
              label: "observer", storeBases: [31, 17, 2, 3], loadBases: [31, 17, 2, 3, 1])
        // The setHasShadow: override IMP (P1f): a framed function that tail-calls (no ret). Stores
        // land on its frame (31 — self/_cmd/flag/state/rowWid/row) and the op-table row (x10 — the
        // app's recorded request); loads come from the frame, the row cursor (x10), and the state
        // page (x17).
        audit(built.code[built.shadowImpOff / 4..<built.shadowImpOff / 4 + built.shadowImpWordCount],
              label: "shadowImp", storeBases: [31, 10], loadBases: [10, 17, 31])
        // The platform route: patchCall (main queue) stores on its frame and the state page and
        // loads its function from the state page through x0; the patch entry touches only its
        // frame and the state page (x17, from the adr).
        // The shadowParameters override (window outline): frame stores; loads from the frame, the
        // state page (x17), the row cursor (x10) and the style's density slot (x11).
        audit(built.code[built.outlineImpOff / 4..<built.outlineImpOff / 4 + built.outlineImpWordCount],
              label: "outlineImp", storeBases: [31], loadBases: [31, 17, 10, 11])
        audit(built.code[built.patchCallOff / 4..<built.patchCallOff / 4 + built.patchCallWordCount],
              label: "patchCall", storeBases: [31, 17], loadBases: [0, 31])
        audit(built.code[built.patchEntryOff / 4..<built.patchEntryOff / 4 + built.patchEntryWordCount],
              label: "patchEntry", storeBases: [31, 17], loadBases: [31, 17])
    }

    /// The observer is the real regression re-removal, not a stub: it reads the `hasShadow` gate
    /// (iTerm re-enables the shadow when it redraws the border — the self-clearing regression
    /// signal) and re-applies via the decoration and shadow setters. A stub would load no selector
    /// and call nothing.
    func testObserverGatesOnShadowAndReapplies() {
        let built = AgentBlob.build(pid: 11)
        let words = built.code[built.observerOff / 4..<built.observerOff / 4 + built.observerWordCount]
        var gatesOnShadow = false, setsDecoration = false, setsShadow = false
        var calls = 0
        for word in words {
            if word == Arc64.ldr(dst: 1, base: 17, offset: AgentBlob.selHasShadowSlot) { gatesOnShadow = true }
            if word == Arc64.ldr(dst: 1, base: 17, offset: AgentBlob.selDecoSlot) { setsDecoration = true }
            if word == Arc64.ldr(dst: 1, base: 17, offset: AgentBlob.selShadowSlot) { setsShadow = true }
            if decode(word)?.isCall == true { calls += 1 }
        }
        XCTAssertTrue(gatesOnShadow, "the observer gates on the hasShadow regression signal")
        XCTAssertTrue(setsDecoration, "the observer re-applies setDrawsDecorationView:")
        XCTAssertTrue(setsShadow, "the observer re-applies setHasShadow:")
        XCTAssertGreaterThanOrEqual(calls, 4, "the observer resolves app/window/titlebar + gate + setters via msgSend")
    }

    /// Whether `words` holds an `ldr`/`str` at `offset` through a base in `bases` (any data register).
    private func touches(_ words: ArraySlice<UInt32>, offset: Int, store: Bool, bases: Set<Int>) -> Bool {
        words.contains { word in
            guard let d = decode(word), d.name == (store ? "str" : "ldr"), let base = d.base,
                  bases.contains(base) else { return false }
            return Int((word >> 10) & 0xFFF) * 8 == offset
        }
    }

    /// Review #5: the teardown does not restore blind. It compares the IMP method_setImplementation
    /// replaced with our override; anything else is a swizzle stacked on ours (whose saved original is
    /// our IMP), so it is put back and `keepPagesSlot` is set for the installer to skip the free.
    func testTeardownKeepsPagesUnderAStackedSwizzle() {
        let built = AgentBlob.build(pid: 13)
        let words = built.code[built.teardownOff / 4..<built.teardownOff / 4 + built.teardownWordCount]
        XCTAssertTrue(touches(words, offset: AgentBlob.shadowImpAddrSlot, store: false, bases: [17]),
                      "the teardown compares the replaced IMP with our override")
        XCTAssertTrue(touches(words, offset: AgentBlob.keepPagesSlot, store: true, bases: [17]),
                      "the teardown flags kept pages")
        XCTAssertGreaterThanOrEqual(AgentBlob.keepPagesSlot, AgentBlob.selWindowNumberSlot + 8)
        XCTAssertLessThan(AgentBlob.keepPagesSlot + 8, AgentBlob.pageSize)
    }

    /// Review #6: the override records the app's own setHasShadow: request (only at depth 0 — our
    /// own apply/backstop calls run at depth > 0) in the row, and the op path's restore reads it.
    func testOverrideRecordsAppIntentAndRestoreUsesIt() {
        let built = AgentBlob.build(pid: 17)
        let imp = built.code[built.shadowImpOff / 4..<built.shadowImpOff / 4 + built.shadowImpWordCount]
        XCTAssertTrue(touches(imp, offset: AgentBlob.depthSlot, store: false, bases: [17]),
                      "the override records only outside our own mutations")
        XCTAssertTrue(touches(imp, offset: AgentBlob.rowAppShadow, store: true, bases: Set(0...16)),
                      "the override records the request in the row")
        let cb = built.code[built.cbOff / 4..<built.cbOff / 4 + built.cbWordCount]
        XCTAssertTrue(touches(cb, offset: AgentBlob.rowAppShadow, store: false, bases: [3]),
                      "the restore reads the recorded request")
        let rowFields = [AgentBlob.rowWid, AgentBlob.rowOp, AgentBlob.rowButtons, AgentBlob.rowDesiredGen,
                         AgentBlob.rowDoneGen, AgentBlob.rowLastStatus, AgentBlob.rowFlags, AgentBlob.rowObject,
                         AgentBlob.rowOrigShadow, AgentBlob.rowOrigRadius, AgentBlob.rowOrigButton0,
                         AgentBlob.rowOrigButton1, AgentBlob.rowOrigButton2, AgentBlob.rowOrigDecoration]
        XCTAssertFalse(rowFields.contains(AgentBlob.rowAppShadow), "rowAppShadow overlaps a row field")
        XCTAssertLessThanOrEqual(AgentBlob.rowAppShadow + 8, AgentBlob.opEntryBytes)
    }

    /// Review #1: on a windowNumber mismatch (a closed window's address reused by a new managed
    /// window) the override IMP must keep scanning the other rows, not end the scan. The fix saves
    /// the scan count across the windowNumber msgSend (frame grown to 80, x9 at [sp,48]) and reloads
    /// it on the mismatch path; without the save it could only branch to the tail-call.
    func testOverrideContinuesScanAfterWindowNumberMismatch() {
        let built = AgentBlob.build(pid: 19)
        let imp = built.code[built.shadowImpOff / 4..<built.shadowImpOff / 4 + built.shadowImpWordCount]
        XCTAssertTrue(touches(imp, offset: 48, store: true, bases: [31]),
                      "the override saves the scan count across the windowNumber call")
        XCTAssertTrue(touches(imp, offset: 48, store: false, bases: [31]),
                      "the override reloads the scan count to continue the scan")
    }

    /// Review #2: `rowAppShadow` is cleared when restore consumes it, so a stale request can't
    /// restore the wrong shadow on a later apply/restore cycle. The restore path stores 0 back
    /// through the row cursor (x3).
    func testRestoreClearsAppShadow() {
        let built = AgentBlob.build(pid: 23)
        let cb = built.code[built.cbOff / 4..<built.cbOff / 4 + built.cbWordCount]
        XCTAssertTrue(cb.contains { $0 == Arc64.strZero(base: 3, offset: AgentBlob.rowAppShadow) },
                      "restore zeroes rowAppShadow after consuming it")
    }

    /// Review #3/#4: when the teardown keeps the pages (a stacked swizzle still calls our IMP), the
    /// IMP must become a pass-through — every row's op is zeroed so no stale op==1 row keeps forcing
    /// NO — and the released CF slots are zeroed so a second teardown on kept pages cannot double-free.
    func testTeardownRetiresRowsAndZeroesReleasedSlots() {
        let built = AgentBlob.build(pid: 29)
        let td = built.code[built.teardownOff / 4..<built.teardownOff / 4 + built.teardownWordCount]
        XCTAssertTrue(touches(td, offset: AgentBlob.rowOp, store: true, bases: [2]),
                      "teardown zeroes rowOp across the table (the IMP becomes pass-through)")
        for slot in [AgentBlob.observerRefSlot, AgentBlob.wakeTimerSlot,
                     AgentBlob.machPortRefSlot, AgentBlob.srcRefSlot] {
            XCTAssertTrue(td.contains { $0 == Arc64.strZero(base: 17, offset: slot) },
                          "teardown zeroes the released slot \(slot)")
        }
    }

    /// Op-table row eviction: when an apply finds no free row it reuses a finished row rather than
    /// refusing, so a shared `initRow` clears the fields a reused row would carry over stale —
    /// rowObject and rowAppShadow (both stored through the row cursor x2). The eviction scan reads
    /// rowOp: it reuses a completed restore or an apply row whose window is gone (see
    /// testAFullTableReusesTheRowOfAGoneWindow).
    func testEvictionInitClearsStaleRowFields() {
        let built = AgentBlob.build(pid: 31)
        let cb = built.code[built.cbOff / 4..<built.cbOff / 4 + built.cbWordCount]
        XCTAssertTrue(cb.contains { $0 == Arc64.strZero(base: 2, offset: AgentBlob.rowObject) },
                      "initRow clears the reused row's stale object identity")
        XCTAssertTrue(cb.contains { $0 == Arc64.strZero(base: 2, offset: AgentBlob.rowAppShadow) },
                      "initRow clears the reused row's stale app-shadow request")
    }

    /// A full table reuses an apply row whose window is gone — closed, or never existed (an apply
    /// that answers notFound keeps the row it initialized). [NSApp windowWithWindowNumber:] is
    /// asked for the ROW's wid; a live window keeps its row. A completed restore is reusable as
    /// before. Either way the pending check runs last, after the calls, and a pending row is kept
    /// (2026-12-05: rows of gone windows were never freed, so 16 of them made every new window in
    /// the app answer table-full).
    func testAFullTableReusesTheRowOfAGoneWindow() throws {
        let built = AgentBlob.build(pid: 4242)
        let cbStart = built.cbOff / 4
        let cb = Array(built.code[cbStart..<(cbStart + built.cbWordCount)])
        func isCond(_ word: UInt32, _ cond: UInt32) -> Bool { word & 0xFF00_001F == 0x5400_0000 | cond }
        let initRow = try XCTUnwrap((0..<(cb.count - 2)).first {
            cb[$0] == Arc64.ldr(dst: 2, base: 31, offset: 152)
                && cb[$0 + 1] == Arc64.ldr(dst: 0, base: 31, offset: 88)
                && cb[$0 + 2] == Arc64.str(src: 0, base: 2, offset: AgentBlob.rowWid)
        })
        let ask = try XCTUnwrap((0..<(cb.count - 2)).first {
            cb[$0] == Arc64.ldr(dst: 1, base: 17, offset: AgentBlob.selWindowSlot)
                && cb[$0 + 1] == Arc64.ldr(dst: 2, base: 31, offset: 152)
                && cb[$0 + 2] == Arc64.ldr(dst: 2, base: 2, offset: AgentBlob.rowWid)
        })
        let idle = ask + 6, next = ask + 17
        // The scan's head: a completed restore goes straight to the pending check.
        XCTAssertEqual(Array(cb[(ask - 10)..<(ask - 7)]),
                       [Arc64.ldr(dst: 2, base: 31, offset: 152),
                        Arc64.ldr(dst: 0, base: 2, offset: AgentBlob.rowOp),
                        Arc64.cmpImm(src: 0, imm: 2)])
        XCTAssertTrue(isCond(cb[ask - 7], 0), "b.eq")
        XCTAssertEqual(target(of: cb, at: ask - 7), idle, "a completed restore: to the pending check")
        // An apply row: [NSApp sharedApplication], then windowWithWindowNumber: for the row's wid.
        XCTAssertEqual(Array(cb[(ask - 6)..<(ask - 3)]),
                       [Arc64.ldr(dst: 17, base: 31, offset: 64),
                        Arc64.ldr(dst: 0, base: 17, offset: AgentBlob.nsAppClassSlot),
                        Arc64.ldr(dst: 1, base: 17, offset: AgentBlob.selSharedAppSlot)])
        XCTAssertEqual(cb[ask + 4], Arc64.blr(16))
        XCTAssertEqual(cb[ask + 5] & 0xFF00_001F, 0xB500_0000, "cbnz x0: the window exists")
        XCTAssertEqual(target(of: cb, at: ask + 5), next, "a live window keeps its row")
        // The pending check, after the calls: parity of flags bit 3, then reuse.
        XCTAssertEqual(Array(cb[idle..<(idle + 2)]),
                       [Arc64.ldr(dst: 2, base: 31, offset: 152),
                        Arc64.ldr(dst: 0, base: 2, offset: AgentBlob.rowFlags)])
        XCTAssertEqual(Array(cb[(ask + 8)..<(ask + 14)]),
                       [Arc64.movz(dst: 3, value: 8),
                        Arc64.udiv(dst: 1, lhs: 0, rhs: 3),
                        Arc64.movz(dst: 3, value: 2),
                        Arc64.udiv(dst: 4, lhs: 1, rhs: 3),
                        Arc64.mul(dst: 4, lhs: 4, rhs: 3),
                        Arc64.subReg(dst: 1, lhs: 1, rhs: 4)], "flags bit 3: (flags / 8) mod 2")
        XCTAssertEqual(Array(cb[(ask - 2)..<ask]), [Arc64.blr(16), Arc64.ldr(dst: 17, base: 31, offset: 64)])
        XCTAssertEqual(cb[ask - 3], cb[ask + 3], "the same objc_msgSend load before both calls")
        XCTAssertEqual(cb[ask + 14], Arc64.cmpImm(src: 1, imm: 0))
        XCTAssertTrue(isCond(cb[ask + 15], 1), "b.ne")
        XCTAssertEqual(target(of: cb, at: ask + 15), next, "a pending row is kept")
        XCTAssertEqual(cb[ask + 16] & 0xFC00_0000, 0x1400_0000, "b")
        XCTAssertEqual(target(of: cb, at: ask + 16), initRow, "an idle restore or gone-window row is reused")
        XCTAssertEqual(Array(cb[next..<(next + 2)]),
                       [Arc64.ldr(dst: 2, base: 31, offset: 152),
                        Arc64.addImmBytes(dst: 2, src: 2, imm: AgentBlob.opEntryBytes)],
                       "evictNext: on to the next row")
    }

    /// A nested apply (depth > 0) that finds no free row answers deferred and never evicts: the row
    /// it would reuse can be the outer op's own, whose originals initRow would zero mid-restore.
    func testANestedApplyDefersInsteadOfEvicting() throws {
        let built = AgentBlob.build(pid: 4242)
        let cbStart = built.cbOff / 4
        let cb = Array(built.code[cbStart..<(cbStart + built.cbWordCount)])
        let guardAt = try XCTUnwrap((0..<(cb.count - 3)).first {
            cb[$0] == Arc64.ldr(dst: 16, base: 17, offset: AgentBlob.depthSlot)
                && cb[$0 + 2] == Arc64.ldr(dst: 17, base: 31, offset: 64)
                && cb[$0 + 3] == Arc64.movz(dst: 15, value: UInt16(AgentBlob.opTableCount))
        })
        XCTAssertEqual(cb[guardAt - 1], Arc64.ldr(dst: 17, base: 31, offset: 64))
        XCTAssertEqual(cb[guardAt + 1] & 0xFF00_001F, 0xB500_0010, "cbnz x16: nested")
        XCTAssertEqual(cb[target(of: cb, at: guardAt + 1)],
                       Arc64.movz(dst: 16, value: UInt16(AgentBlob.statusDeferred)), "answers deferred")
    }

    /// initRow, the one entry for a fresh or reused row, clears every field a previous window left:
    /// its identity, its app-shadow request and its captured originals. A capture skips a getter the
    /// window lacks and leaves the field at 0, so a stale original would be restored onto the next
    /// window (2026-12-05).
    func testInitRowClearsEveryStaleField() throws {
        let built = AgentBlob.build(pid: 4242)
        let cbStart = built.cbOff / 4
        let cb = Array(built.code[cbStart..<(cbStart + built.cbWordCount)])
        let initRow = try XCTUnwrap((0..<(cb.count - 2)).first {
            cb[$0] == Arc64.ldr(dst: 2, base: 31, offset: 152)
                && cb[$0 + 1] == Arc64.ldr(dst: 0, base: 31, offset: 88)
                && cb[$0 + 2] == Arc64.str(src: 0, base: 2, offset: AgentBlob.rowWid)
        })
        let end = try XCTUnwrap((initRow..<cb.count).first { cb[$0] == Arc64.str(src: 2, base: 31, offset: 120) })
        let block = Set(cb[initRow..<end])
        for field in [AgentBlob.rowObject, AgentBlob.rowAppShadow, AgentBlob.rowOrigShadow,
                      AgentBlob.rowOrigRadius, AgentBlob.rowOrigButton0, AgentBlob.rowOrigButton1,
                      AgentBlob.rowOrigButton2, AgentBlob.rowOrigDecoration] {
            XCTAssertTrue(block.contains(Arc64.strZero(base: 2, offset: field)), "initRow clears offset \(field)")
        }
    }

    /// Leftover reclaim: the agent magic sits in the 8 bytes immediately before the setHasShadow:
    /// IMP entry, and the observer's install guard reads [curImp-8] (curImp stripped into x9, read
    /// through x1) and compares it to
    /// the blob magic — so an override left by a prior instance (force-kill, no teardown) is
    /// recognized and reclaimed instead of skipped as foreign.
    func testOverrideCarriesMagicAndGuardReadsIt() {
        let built = AgentBlob.build(pid: 41)
        XCTAssertEqual(built.code[built.shadowImpOff / 4 - 2], UInt32(truncatingIfNeeded: AgentBlob.magic),
                       "magic low word precedes the IMP")
        XCTAssertEqual(built.code[built.shadowImpOff / 4 - 1], UInt32(truncatingIfNeeded: AgentBlob.magic >> 32),
                       "magic high word precedes the IMP")
        let obs = built.code[built.observerOff / 4..<built.observerOff / 4 + built.observerWordCount]
        XCTAssertTrue(obs.contains(Arc64.subImmBytes(dst: 1, src: 9, imm: 8)), "guard computes curImp-8")
        XCTAssertTrue(obs.contains(Arc64.ldr(dst: 1, base: 1, offset: 0)), "guard reads the word before curImp")
        XCTAssertTrue(obs.contains(Arc64.ldr(dst: 16, base: 17, offset: AgentBlob.magicSlot)),
                      "guard loads the blob magic to compare")
    }

    /// Sandbox rendezvous: the planted-port slot and the CFMachPortCreateWithPort slot are fresh,
    /// 8-aligned, inside the state page, and distinct from the override slots; the function resolves
    /// and stays out of the 22-entry table (so cbAddrSlot and the offsets below it do not move).
    func testPlantedPortSlotsAndAddress() throws {
        let slots = [AgentBlob.plantedPortSlot, AgentBlob.cfMachPortCreateWithPortSlot]
        for slot in slots {
            XCTAssertGreaterThanOrEqual(slot, AgentBlob.keepPagesSlot + 8, "slot \(slot) collides")
            XCTAssertEqual(slot % 8, 0, "slot \(slot) not 8-aligned")
            XCTAssertLessThan(slot + 8, AgentBlob.pageSize, "slot \(slot) overruns the state page")
        }
        XCTAssertEqual(Set(slots).count, slots.count)
        guard let a = AgentAddresses.current() else { throw XCTSkip("no agent addresses") }
        XCTAssertNotEqual(a.cfMachPortCreateWithPort, 0)
        XCTAssertEqual(a.table.count, 22, "the function table must not grow")
        XCTAssertFalse(a.table.contains(a.cfMachPortCreateWithPort))
    }

    /// The digits cursor stores live in the entry (`strb …, [x4, #8]`, `strb …, [x8]`); they are
    /// cursors over the state page. The entry audit above admits the state base directly; this
    /// pins the cursor stores' existence — the audit would pass a build that never wrote them.
    func testAuditSeesTheDigitStores() {
        let built = AgentBlob.build(pid: 99)
        let words = built.code[0..<built.cbOff / 4]
        var sawCursorStore = false
        for word in words where decode(word)?.name == "strb" {
            if let base = decode(word)?.base, base == 4 || base == 8 { sawCursorStore = true }
        }
        XCTAssertTrue(sawCursorStore, "the itoa/rev loops store through their cursors")
    }

    func testBlobEntryScriptPlans() throws {
        guard let addresses = AddressTable.current() else { throw XCTSkip("no addresses") }
        let script = RemoteScript.blobEntry(state: 0x1000, entry: 0x2000)
        let handback = ThreadHandback(registers: Array(repeating: 0, count: 31), sp: 0, pc: 0)
        let bytes = Trampoline.scratchBytes(script, addresses: addresses, handback: handback,
                                            dispatch: Trampoline.DispatchContext(codeBase: 0, flagAddress: 0,
                                                                                 resultAddress: 0))
        XCTAssertGreaterThan(bytes, 0)
        let code = Trampoline.code(script, addresses: addresses, handback: handback,
                                   dispatch: Trampoline.DispatchContext(codeBase: 0x8000, flagAddress: 0x100,
                                                                        resultAddress: 0x108))
        // The blob body is three ops (state load, entry load, call); the entry address reaches
        // x16 from the data, so no movImm64 chain appears in the stub — the selector sequence
        // was skipped.
        XCTAssertFalse(code.isEmpty)
    }

    /// The client's statuses are the agent's numbers.
    func testClientStatusesMatchTheAgent() {
        XCTAssertEqual(BlobClient.Status.isKey.rawValue, AgentBlob.statusIsKey)
        XCTAssertEqual(BlobClient.Status.notKey.rawValue, AgentBlob.statusNotKey)
        XCTAssertEqual(BlobClient.Status.noOriginal.rawValue, AgentBlob.statusNoOriginal)
    }

    /// A request skips the HELLO only while this client's own session is the agent's: it said
    /// HELLO, nothing went unanswered since, and the agent's tokenSlot still holds its token
    /// (another client's HELLO replaces it). 2026-12-05: a HELLO per request made the app's main
    /// thread wait on launchd for every window change and key read.
    func testARequestReusesOnlyItsOwnLiveSession() {
        let ours: UInt64 = 0x0123_4567_89ab_cdef
        XCTAssertTrue(BlobClient.reusesSession(helloDone: true, agentToken: ours, ours: ours))
        XCTAssertFalse(BlobClient.reusesSession(helloDone: false, agentToken: ours, ours: ours),
                       "no HELLO yet, or a request went unanswered since")
        XCTAssertFalse(BlobClient.reusesSession(helloDone: true, agentToken: ours &+ 1, ours: ours),
                       "another client said HELLO since")
        XCTAssertFalse(BlobClient.reusesSession(helloDone: true, agentToken: nil, ours: ours),
                       "the token is unreadable: the agent or its pages are gone")
        XCTAssertFalse(BlobClient.reusesSession(helloDone: true, agentToken: 0, ours: ours),
                       "no session at all")
    }

    /// Every way out of the window change lowers the depth before the callback returns: the
    /// change runs at depth 1, and an exit that skips depthDown leaves the agent deferring every
    /// later request and re-arming its 50 ms wake timer for ever (2026-12-05: the "newer
    /// generation pending" exit went straight to armWake). Walks the callback's branches from the
    /// depth increment; a path that reaches ret without passing the decrement fails.
    func testEveryExitFromTheChangeLowersTheDepth() throws {
        let built = AgentBlob.build(pid: 4242)
        let cbStart = built.cbOff / 4
        let cb = Array(built.code[cbStart..<(cbStart + built.cbWordCount)])
        let up = try XCTUnwrap((0..<(cb.count - 1)).first {
            cb[$0] == Arc64.ldr(dst: 16, base: 17, offset: AgentBlob.depthSlot)
                && cb[$0 + 1] == Arc64.addImmBytes(dst: 16, src: 16, imm: 1)
        })
        func lowers(_ i: Int) -> Bool {
            i > 0 && cb[i] == Arc64.subImmBytes(dst: 16, src: 16, imm: 1)
                && cb[i - 1] == Arc64.ldr(dst: 16, base: 17, offset: AgentBlob.depthSlot)
        }
        var seen = Set<Int>(), work = [up + 2], escapes: [Int] = [], lowered = 0
        while let i = work.popLast() {
            guard (0..<cb.count).contains(i) else { escapes.append(i); continue }   // left the callback
            guard seen.insert(i).inserted else { continue }
            if lowers(i) { lowered += 1; continue }
            let word = cb[i]
            if word == 0xD65F_03C0 || word & 0xFFFF_FC1F == 0xD61F_0000 {                    // ret, br
                escapes.append(i); continue
            }
            if word & 0xFC00_0000 == 0x1400_0000 { work.append(target(of: cb, at: i)); continue }   // b
            if word & 0xFF00_0010 == 0x5400_0000 || word & 0x7E00_0000 == 0x3400_0000 {     // b.cond, cbz/cbnz
                work.append(target(of: cb, at: i))
            }
            work.append(i + 1)
        }
        XCTAssertGreaterThan(seen.count, 50, "the walk covered the change path")
        XCTAssertGreaterThan(lowered, 0, "the walk reaches the depth decrement")
        XCTAssertEqual(escapes, [], "a path from the depth increment returns without lowering it")
    }

    /// The newer-generation exit answers deferred through the shared release and depthDown, and
    /// depthDown sends a deferred answer on to the wake timer.
    func testANewerGenerationExitReleasesThenArmsTheWake() throws {
        let built = AgentBlob.build(pid: 4242)
        let cbStart = built.cbOff / 4
        let cb = Array(built.code[cbStart..<(cbStart + built.cbWordCount)])
        func isCond(_ word: UInt32, _ cond: UInt32) -> Bool { word & 0xFF00_001F == 0x5400_0000 | cond }
        let compare = try XCTUnwrap((0..<(cb.count - 3)).first {
            cb[$0] == Arc64.ldr(dst: 0, base: 2, offset: AgentBlob.rowDesiredGen)
                && cb[$0 + 1] == Arc64.ldr(dst: 1, base: 2, offset: AgentBlob.rowDoneGen)
                && cb[$0 + 2] == Arc64.cmpReg(lhs: 0, rhs: 1)
        })
        XCTAssertTrue(isCond(cb[compare + 3], 0), "b.eq: no newer generation")
        XCTAssertEqual(target(of: cb, at: compare + 3), compare + 7, "b.eq skips the deferred exit")
        XCTAssertEqual(Array(cb[(compare + 4)..<(compare + 6)]),
                       [Arc64.movz(dst: 16, value: UInt16(AgentBlob.statusDeferred)),
                        Arc64.str(src: 16, base: 31, offset: 144)])
        // Before the fix compare + 6 is a udiv: decoding it as a branch would index outside cb.
        guard cb[compare + 6] & 0xFC00_0000 == 0x1400_0000 else {
            return XCTFail("b: the newer-generation exit branches to the release")
        }
        let release = target(of: cb, at: compare + 6)
        XCTAssertEqual(Array(cb[release..<(release + 3)]),
                       [Arc64.ldr(dst: 17, base: 31, offset: 64),
                        Arc64.ldr(dst: 0, base: 31, offset: 128),
                        Arc64.ldr(dst: 1, base: 17, offset: AgentBlob.selReleaseSlot)],
                       "the newer-generation exit releases the window")
        // tMsgSend is private to AgentBlob: pin the load's shape (ldr x16, [x17, #imm]), then the call.
        XCTAssertEqual(cb[release + 3] & 0xFFC0_03FF, 0xF940_0230, "ldr x16, [x17, #msgSend]")
        XCTAssertEqual(cb[release + 4], Arc64.blr(16), "release is called")
        let down = try XCTUnwrap((release..<(cb.count - 1)).first {
            cb[$0] == Arc64.ldr(dst: 16, base: 17, offset: AgentBlob.depthSlot)
                && cb[$0 + 1] == Arc64.subImmBytes(dst: 16, src: 16, imm: 1)
        })
        XCTAssertEqual(cb[down + 2], Arc64.str(src: 16, base: 17, offset: AgentBlob.depthSlot))
        XCTAssertEqual(Array(cb[(down + 3)..<(down + 5)]),
                       [Arc64.ldr(dst: 16, base: 31, offset: 144),
                        Arc64.cmpImm(src: 16, imm: Int(AgentBlob.statusDeferred))])
        guard isCond(cb[down + 5], 0) else { return XCTFail("b.eq: deferred") }
        let arm = target(of: cb, at: down + 5)
        XCTAssertEqual(Array(cb[arm..<(arm + 2)]),
                       [Arc64.ldr(dst: 17, base: 31, offset: 64),
                        Arc64.ldr(dst: 16, base: 17, offset: AgentBlob.wakeTimerSlot)], "armWake")
        guard cb[down + 6] & 0xFC00_0000 == 0x1400_0000 else {
            return XCTFail("b: every other answer to ack")
        }
        XCTAssertEqual(cb[target(of: cb, at: down + 6)], Arc64.ldr(dst: 16, base: 31, offset: 56),
                       "ack (its drain check)")
    }

    func testPointerAuthEncodingsAgainstSystemAssembler() throws {
        let asm = AssemblerCheck()
        try XCTSkipUnless(asm.available, "no clang/otool")
        asm.arch = "arm64e"
        let hand = try asm.bytes(forHand: ["paciza x1", "paciza x3", "xpaci x9", "xpaci x16", "braaz x16"])
        let words = try asm.bytes(forWords: [Arc64.paciza(1), Arc64.paciza(3), Arc64.xpaci(9), Arc64.xpaci(16),
                                             Arc64.braaz(16)])
        XCTAssertEqual(hand, words)
    }

    /// Every own code address loaded into an argument register for system code is signed next.
    func testEveryOwnCodePointerHandedOutIsSigned() {
        let built = AgentBlob.build(pid: 1)
        let own = [AgentBlob.cbAddrSlot, AgentBlob.timerCbAddrSlot, AgentBlob.observerCbAddrSlot,
                   AgentBlob.shadowImpAddrSlot, AgentBlob.patchCallAddrSlot, AgentBlob.outlineImpAddrSlot]
        var handedOut = 0
        for (i, word) in built.code.enumerated() {
            for slot in own {
                for reg in 1...4 where word == Arc64.ldr(dst: reg, base: 17, offset: slot) {
                    handedOut += 1
                    XCTAssertEqual(built.code[i + 1], Arc64.paciza(reg), "x\(reg) from slot \(slot) at word \(i)")
                }
            }
        }
        XCTAssertEqual(handedOut, 11)
    }

    /// The override reaches NSWindow's setHasShadow: through the runtime's signed IMP.
    func testOverrideTailCallAuthenticatesTheOriginal() {
        let built = AgentBlob.build(pid: 1)
        let imp = built.code[(built.shadowImpOff / 4)..<(built.shadowImpOff / 4 + built.shadowImpWordCount)]
        XCTAssertTrue(imp.contains(Arc64.braaz(16)))
        XCTAssertFalse(imp.contains(Arc64.br(16)))
    }

    /// IMPs from the runtime are compared and dereferenced only stripped.
    func testRuntimeIMPsAreStrippedBeforeUse() {
        let code = AgentBlob.build(pid: 1).code
        XCTAssertEqual(code.filter { $0 == Arc64.xpaci(9) }.count, 4)    // observer, outline op, both teardowns
        XCTAssertEqual(code.filter { $0 == Arc64.xpaci(16) }.count, 2)   // shadowOrig, outlineOrig
        XCTAssertTrue(code.contains(Arc64.subImmBytes(dst: 1, src: 9, imm: 8)))   // [curImp-8] from x9
    }

    func testPatchSlotsAreFreeDistinctAndInPage() {
        let slots = [AgentBlob.patchArrivedSlot, AgentBlob.patchGoSlot, AgentBlob.patchFnSlot,
                     AgentBlob.patchDoneSlot, AgentBlob.dispatchAsyncFSlot, AgentBlob.dispatchMainQueueSlot,
                     AgentBlob.patchCallAddrSlot, AgentBlob.patchEntryAddrSlot]
        XCTAssertEqual(Set(slots).count, slots.count)
        XCTAssertGreaterThanOrEqual(slots.min()!, AgentBlob.selIsKeyWindowSlot + 8)
        XCTAssertLessThan(slots.max()! + 8, AgentBlob.pageSize)
        XCTAssertTrue(slots.allSatisfy { $0 % 8 == 0 })
    }

    func testPatchEntryHandshakesQueuesAndReturns() {
        let built = AgentBlob.build(pid: 1)
        XCTAssertLessThanOrEqual(built.code.count * 4, AgentBlob.pageSize)
        let start = built.patchEntryOff / 4
        let words = Array(built.code[start..<(start + built.patchEntryWordCount)])
        XCTAssertEqual(words[0], Arc64.adr(dst: 17, immediate: AgentBlob.pageSize - built.patchEntryOff))
        XCTAssertTrue(words.contains(Arc64.ldr(dst: 16, base: 17, offset: AgentBlob.patchGoSlot)))
        XCTAssertTrue(words.contains(Arc64.ldr(dst: 16, base: 17, offset: AgentBlob.dispatchAsyncFSlot)))
        XCTAssertEqual(words.last, Arc64.ret())
        let call = Array(built.code[(built.patchCallOff / 4)..<(built.patchCallOff / 4 + built.patchCallWordCount)])
        XCTAssertTrue(call.contains(Arc64.ldr(dst: 16, base: 0, offset: AgentBlob.patchFnSlot)))
        XCTAssertTrue(call.contains(Arc64.str(src: 16, base: 17, offset: AgentBlob.patchDoneSlot)))
        XCTAssertEqual(call.last, Arc64.ret())
    }

    func testOutlineSlotsAreFreeDistinctAndInPage() {
        let starts = [AgentBlob.selShadowParamsSlot, AgentBlob.selSetShadowParamsSlot, AgentBlob.selMutableCopySlot,
                      AgentBlob.selSetObjectForKeySlot, AgentBlob.selAutoreleaseSlot, AgentBlob.outlineOrigSlot,
                      AgentBlob.outlineImpAddrSlot, AgentBlob.outlineClassCountSlot, AgentBlob.outlineClassTableSlot,
                      AgentBlob.outlineTypesSlot, AgentBlob.rimKeySlot, AgentBlob.rimNumberSlot,
                      AgentBlob.rimDoubleSlot, AgentBlob.cfStringCreateSlot, AgentBlob.cfNumberCreateSlot,
                      AgentBlob.rimKeyNamesSlot]
        XCTAssertEqual(starts, starts.sorted())
        XCTAssertGreaterThanOrEqual(starts.first!, AgentBlob.patchEntryAddrSlot + 8)
        XCTAssertEqual(AgentBlob.outlineClassTableSlot + 8 * AgentBlob.outlineClassTableCount, AgentBlob.outlineTypesSlot)
        XCTAssertLessThanOrEqual(AgentBlob.rimKeyNamesSlot + 4 * 48, AgentBlob.pageSize)
        XCTAssertLessThan(AgentBlob.rimKeyNamesSlot + 4 * 48, 4096, "addImm reaches the names")
        XCTAssertLessThanOrEqual(AgentBlob.rowOutline + 8, AgentBlob.opEntryBytes)
    }

    func testOutlineStatePrefill() {
        let s = AgentBlob.build(pid: 1).state
        func word(_ at: Int) -> UInt64 { (0..<8).reduce(0) { $0 | UInt64(s[at + $1]) << (8 * $1) } }
        func cstr(_ at: Int) -> String { String(decoding: s[at...].prefix { $0 != 0 }, as: UTF8.self) }
        XCTAssertEqual([0, 1, 2].map { Double(bitPattern: word(AgentBlob.rimDoubleSlot + 8 * $0)) }, [0, 0.45, 1.0])
        XCTAssertEqual((0..<4).map { cstr(AgentBlob.rimKeyNamesSlot + 48 * $0) },
                       ["com.apple.WindowShadowRimDensityActive", "com.apple.WindowShadowRimDensityInactive",
                        "com.apple.WindowShadowInnerRimDensityActive", "com.apple.WindowShadowInnerRimDensityInactive"])
        XCTAssertEqual(cstr(AgentBlob.outlineTypesSlot), "@@:")
    }

    func testBlraazEncoding() throws {
        let asm = AssemblerCheck()
        try XCTSkipUnless(asm.available, "no clang/otool")
        asm.arch = "arm64e"
        XCTAssertEqual(try asm.bytes(forHand: ["blraaz x16"]), try asm.bytes(forWords: [Arc64.blraaz(16)]))
    }

    func testOutlineOpIsDispatched() {
        let cb = AgentBlob.build(pid: 1).code
        XCTAssertTrue(cb.contains(Arc64.cmpImm(src: 16, imm: 3004)))
        XCTAssertTrue(cb.contains(Arc64.movz(dst: 9, value: 4)))
    }

    func testOutlineImpCallsTheOriginalSignedAndReplacesTheRims() {
        let b = AgentBlob.build(pid: 1)
        let imp = Array(b.code[(b.outlineImpOff / 4)..<(b.outlineImpOff / 4 + b.outlineImpWordCount)])
        XCTAssertTrue(imp.contains(Arc64.blraaz(16)))
        XCTAssertTrue(imp.contains(Arc64.ldr(dst: 16, base: 17, offset: AgentBlob.outlineOrigSlot)))
        for i in 0..<4 { XCTAssertTrue(imp.contains(Arc64.ldr(dst: 3, base: 17, offset: AgentBlob.rimKeySlot + 8 * i))) }
        XCTAssertTrue(imp.contains(Arc64.ldr(dst: 1, base: 17, offset: AgentBlob.selAutoreleaseSlot)))
        XCTAssertEqual(imp.last, Arc64.ret())
        XCTAssertEqual(b.code[b.outlineImpOff / 4 - 2], UInt32(truncatingIfNeeded: AgentBlob.magic))
    }

    func testTeardownPutsShadowParametersBack() {
        let b = AgentBlob.build(pid: 1)
        let td = Array(b.code[(b.teardownOff / 4)..<(b.teardownOff / 4 + b.teardownWordCount)])
        XCTAssertTrue(td.contains(Arc64.ldr(dst: 16, base: 17, offset: AgentBlob.outlineClassCountSlot)))
        XCTAssertTrue(td.contains(Arc64.ldr(dst: 1, base: 17, offset: AgentBlob.outlineOrigSlot)))
    }

    /// Hide window buttons comes back: each button NoBorder hides is marked in rowFlags (32 << i),
    /// and a request that no longer hides it — a restore, or an apply with the option off — unmarks
    /// it and gives it its captured original. (The loop used to act on the request's mask alone, so
    /// a restore, which carries mask 0, left every button hidden.)
    func testHiddenButtonsAreMarkedAndGivenBack() {
        let cb = AgentBlob.build(pid: 1).code
        for i in 0..<3 {
            XCTAssertTrue(cb.contains(Arc64.addImmBytes(dst: 1, src: 1, imm: 32 << i)), "button \(i) marked")
            XCTAssertTrue(cb.contains(Arc64.subImmBytes(dst: 1, src: 1, imm: 32 << i)), "button \(i) unmarked")
            XCTAssertTrue(cb.contains(Arc64.ldr(dst: 2, base: 3, offset: AgentBlob.rowOrigButton0 + 8 * i)),
                          "button \(i) gets its original")
        }
    }
}
