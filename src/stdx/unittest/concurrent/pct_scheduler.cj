/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.unittest.concurrent

import std.random.Random

/**
 * Outcome of a transfer decision (the request API in PctBaseScheduler):
 * the scheduler records the event and branches replay vs record; the
 * coordinator only executes the token protocol on the result.
 */
internal enum PctTransfer {
    /** The token moves to the actor; the event is logged. */
    | Grant(Int64)
    /** The token strands; a `Deadlock` event is logged iff the flag is set
     * (blocked/waiting actors remained). */
    | Strand(Bool)
    /** Nothing happened or was logged; the caller keeps running. */
    | Silent
}

/**
 * A spawn registration decision (phase 1 of childEnter's two-phase
 * handshake): the child's slot, and its priority rank (`-1`: draw fresh
 * at apply time; a faithful replay uses the rank from the Spawn event).
 */
internal struct PctSpawnDecision {
    internal PctSpawnDecision(
        internal let slot!: Int64,
        internal let rank!: Int64
    ) {}
}

/**
 * The PCT scheduling policy, driven by pct_coordinator.cj: the seeded
 * decision stream, priority-change-point machinery and spawn-rank draw;
 * the rest is inherited from PctBaseScheduler, whose default hook bodies
 * are the PCT picks.
 *
 * Same seed gives the same schedule for a deterministic program, so
 * reproducibility is coupled to std.random's algorithm (MT19937-64).
 *
 * LOCK CONTRACT: not thread-safe; every method runs under the engine
 * lock, which is what keeps the non-thread-safe RNG single-threaded.
 */
internal class PctScheduler <: PctBaseScheduler {
    // Record-mode decision stream; replay mode never draws.
    private let rng: Random
    private var pcpsRemaining: Int64
    private let pcpFireProb: Float64

    internal init(seed!: UInt64, pcpBudget!: Int64, pcpFireProb!: Float64,
        starvationThreshold!: UInt64, switchBound!: Int64 = -1, table!: PctActorTable) {
        super(starvationThreshold: starvationThreshold, switchBound: switchBound, table: table)
        rng = Random(seed)
        pcpsRemaining = pcpBudget
        this.pcpFireProb = pcpFireProb
    }

    /**
     * Priority-change point, at every decision point in both modes: replay
     * mode consumes and re-logs the recorded PCP events (no RNG draws, so
     * the replay cannot desync); record mode lets the RNG decide.
     */
    protected override func onDecisionPoint(holderId: Int64): Unit {
        if (log.isReplayMode()) {
            if (log.isDiverged()) {
                return
            }
            log.consumePcps({ victim => promote(victim) })
            return
        }
        if (pcpsRemaining == 0 || pcpFireProb <= 0.0) {
            return
        }
        if (rng.nextFloat64() >= pcpFireProb) {
            return
        }
        pcpsRemaining--
        // Victim range: the full live slot range. It grows deterministically
        // with the Spawn order, so the draw is a function of the schedule.
        let victim = Int64(rng.nextUInt64(UInt64(table.slotCount())))
        promote(victim)
        log.logEvent(Pcp, holderId, victim, table.pollCountOf(holderId))
    }

    /**
     * The newcomer's registration draw: r in [1, max+1], inserted densely
     * by the base's applySpawnRank. Recorded in the Spawn event, so replay
     * applies it through insertPriorityAt without drawing.
     */
    protected override func drawSpawnRank(slot: Int64): Int64 {
        let maxPrio = table.maxPriorityOtherThan(slot)
        return 1 + Int64(rng.nextUInt64(UInt64(maxPrio + 1)))
    }

    /** Promote `victim` to top priority; everyone between shifts down one. */
    private func promote(victim: Int64): Unit {
        let oldPrio = table.priorityOf(victim)
        if (oldPrio == 1 || oldPrio == 0) {
            return // already top / unregistered slot
        }
        var i: Int64 = 0
        while (i < table.slotCount()) {
            let p = table.priorityOf(i)
            if (p < oldPrio && p != 0) {
                table.setPriority(i, p + 1)
            }
            i++
        }
        table.setPriority(victim, 1)
    }
}
