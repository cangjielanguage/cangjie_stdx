/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source code is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.unittest.concurrent

import std.collection.ArrayList
import std.collection.HashMap

/**
 * The per-exploration mtrace collector: bridges the per-thread event
 * buffers and the DPOR segments. One collector serves every window, and
 * the GC-move translation map MUST persist across windows: objects
 * surviving between schedules keep moving, and the canonical (never-moved)
 * address is the join key the race reporter correlates accesses by.
 *
 * `collectSegment` runs at each decision point, on the deciding actor's
 * thread, under the engine lock and inside a suppressed region (the
 * suppression brackets keep the framework's own traffic out of the
 * buffers), so it returns exactly the closing segment's user-code
 * traffic. GC moves fold into the map first (a chain a -> b -> c becomes
 * the single entry c -> a, one hop per lookup); the thread's own events
 * then drain with canonicalized access addresses. Without an mtrace
 * runtime all of this is a no-op and segments carry no accesses.
 */
internal class DporTraceCollector {
    // moved-to -> canonical (pre-move) address. Grows monotonically over
    // the whole exploration: moves are never un-done, and a dead address
    // never collides with a fresh one under the moving GC.
    private let moveMap = HashMap<UInt64, UInt64>()

    /** The canonical address of `addr` (one hop per collapsed chain). */
    internal func translate(addr: UInt64): UInt64 {
        var a = addr
        while (moveMap.contains(a)) {
            a = moveMap.get(a).getOrThrow() // cjlint-ignore !G.ERR.03 invariant-guarded extraction: a preceding isNone()/contains() gate (or the ScenarioBuilder contract, see comment) guarantees Some here; None would be a framework bug where throwing is the intended behavior
        }
        return a
    }

    /**
     * Returns the closing segment's events with canonicalized access
     * addresses (empty without an mtrace runtime).
     */
    internal func collectSegment(): Array<MtraceEvent> {
        if (!isInitialized()) {
            return []
        }
        // Fold GC moves first: MOVE carries to = pc, from = addr.
        while (true) {
            let moves = drainGc()
            if (moves.size == 0) {
                break
            }
            for (m in moves) {
                if (m.kind == MtraceKind.MOVE) {
                    moveMap.add(m.pc, translate(m.addr))
                }
            }
        }
        // ALLOC/SPAWN/markers carry identities, not heap addresses.
        let evs = drainOwn()
        if (evs.size == 0) {
            return []
        }
        let out = ArrayList<MtraceEvent>()
        for (e in evs) {
            if (e.kind == MtraceKind.READ || e.kind == MtraceKind.WRITE ||
                e.kind == MtraceKind.RANGE_READ || e.kind == MtraceKind.RANGE_WRITE) {
                out.add(MtraceEvent(pc: e.pc, addr: translate(e.addr), size: e.size, kind: e.kind, fs: e.fs))
            } else {
                out.add(e)
            }
        }
        return out.toArray()
    }
}
