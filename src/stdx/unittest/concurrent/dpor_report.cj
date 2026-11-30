/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.unittest.concurrent

import std.collection.ArrayList
import std.collection.HashMap

/**
 * The POP sleep-set characterization mode:
 *  - `Char` (default): active — optimal up to the duplicate classes the
 *    post-hoc block-detection windows still explore (each costs one window;
 *    their subtrees are cut at the block).
 *  - `Off`: disabled (the kill switch) — complete and sound, exploring the
 *    duplicate classes of compatible read schedules from one write.
 */
public enum DporSleepCharMode <: Equatable<DporSleepCharMode> & ToString {
    | Char
    | Off

    public override operator func ==(other: DporSleepCharMode): Bool { // cjlint-ignore !G.OPR.01 parameterless enum: the language requires this manual == to satisfy Equatable<T>; match-based constructor comparison is the only possible implementation
        match ((this, other)) {
            case (Char, Char) => true
            case (Off, Off) => true
            case _ => false
        }
    }

    public func toString(): String {
        match (this) {
            case Char => "char"
            case Off => "off"
        }
    }
}

/**
 * The outcome of one DPOR exploration: the exploration statistics and
 * the last executed schedule (the reproduction artifact of the final
 * explored interleaving; a `PCTSchedule`, replayable through the
 * scenario builder's `.replaySchedule(...)`).
 */
public struct DporReport {
    internal DporReport(
        /** Schedules actually executed. */
        public let schedulesExplored!: Int64,
        /** The exploration completed (budget not exhausted, nothing
         *  dropped as diverged — see `divergedRuns`). */
        public let exhausted!: Bool,
        /** Any explored schedule hit a wait-for deadlock (a diagnosis,
         *  reported like PCT's; see "Deadlock detection" in the README). */
        public let deadlocked!: Bool,
        /** The last explored schedule (replayable). */
        public let lastSchedule!: PCTSchedule,
        /** Data races found in the first racing schedule (the exploration
         *  stops there); empty without an mtrace runtime. */
        protected let racePairs!: Array<DporRacePair>,
        /** The exploration stopped because a schedule exhibited a data
         *  race (the racing schedule is the reproduction artifact). */
        public let stoppedOnRace!: Bool,
        /** mtrace events dropped across the exploration (buffer overflow
         *  or memory cap): a non-zero value means the race report is
         *  incomplete. Zero without an mtrace runtime. */
        internal let droppedEvents!: UInt64,
        /** Windows dropped as diverged (determinism-contract violations or
         *  structural failures): a non-zero value means the exploration is
         *  incomplete (`exhausted` is false when any window diverged). */
        public let divergedRuns!: Int64,
        /** Child reversals skipped by the line-7 sleep check (each would
         *  have completed a sleeping schedule — sound skipping, reported
         *  for exploration diagnostics). */
        public let sleepSkippedRuns!: Int64,
        /** Backtrack points pruned by the switch bound (see
         *  `ScenarioBuilder.switchBound`): the exploration is incomplete
         *  for that reason — distinct from budget and first-failure stops. */
        public let depthPruned!: Bool = false, // cjlint-ignore !G.FUN.01 config-carrier signature: the named parameters are the structured configuration/context of this framework step; bundling them into a struct would only move the count
        /** A human-readable exploration statistics line. */
        public let stats!: String
    ) {}
}

/**
 * Run one DPOR window with a fully-formed guide (the engine's per-schedule
 * window): builds the coordinator with a DporScheduler, runs the shared
 * window lifecycle, and returns the report plus the collected run data.
 *
 * @throws Exception when the coordinator's scheduler is not the
 * DporScheduler this window's factory builds (a framework bug — the
 * retrieval below fails loudly, before the window runs).
 *
 * `keyBase`/`keyBoundary` bracket the schedule's setup on the sync-key ID
 * counter (see PctSyncKey): sync objects constructed in between are the
 * STATE phase and carry window-relative offsets for cross-window logical
 * identity in the snapshot layer.
 */
internal func runDporWindowSingle<S>( // cjlint-ignore !G.FUN.01 config-carrier signature: the named parameters are the structured configuration/context of this framework step; bundling them into a struct would only move the count
    entries!: Array<DporGuideEntry>,
    collector!: DporTraceCollector,
    starvationThreshold!: UInt64,
    obstructionPolicy!: ObstructionPolicy,
    keyBase!: Int64,
    keyBoundary!: Int64,
    runner!: ScenarioRunner<S>
): (PctWindowReport, DporRunData) {
    let coord = PctCoordinator(
        seed: 0u64, // the DPOR policy draws no randomness
        actorCount: runner.actorList().size,
        pcpBudget: 0,
        pcpFireProb: 0.0,
        starvationThreshold: starvationThreshold,
        schedulerFactory: Some({ table =>
            DporScheduler(
                guide: entries,
                collector: collector,
                starvationThreshold: starvationThreshold,
                obstructionPolicy: obstructionPolicy,
                keyBase: keyBase,
                keyBoundary: keyBoundary,
                table: table)
        })
    )
    // The scheduler is read back from the coordinator (the factory's
    // product, no capture side channel) and narrowed before the window:
    // a failed downcast is a framework bug, best caught early. The run
    // data is read only after the window.
    let sched = (coord.builtScheduler() as DporScheduler).getOrThrow() // cjlint-ignore !G.ERR.03 intended failure mode: the factory above always builds a DporScheduler; a failed downcast means a framework bug and throwing is correct
    let report = runWindowInternal(coord, runner)
    return (report, sched.runData())
}

/**
 * Record one window's scanned race pairs into the exploration's
 * accumulators, deduplicated by race key (the same (actor, pc, addr) pair
 * recurs within one window's scan). Keys never accumulate across
 * schedules: the exploration stops at the first racing schedule.
 */
internal func dporRecordWindowRaces(windowRaces: Array<DporRacePair>,
    raceSeen: HashMap<String, Bool>, racePairs: ArrayList<DporRacePair>): Unit {
    for (pair in windowRaces) {
        let lo = DporRacePair(actorA: pair.actorA, pcA: pair.pcA, // cjlint-ignore !G.VAR.02 the declaration must span the enclosing branch/loop: the value is assigned (or produced) in one arm and consumed after it, so the live range is already minimal
            actorB: pair.actorB, pcB: pair.pcB, addr: pair.addr, size: pair.size,
            locA: pair.locA, locB: pair.locB)
        let key = "${lo.actorA}|${lo.pcA}|${lo.actorB}|${lo.pcB}|${lo.addr}|${lo.size}" // cjlint-ignore !G.VAR.02 the declaration must span the enclosing branch/loop: the value is assigned (or produced) in one arm and consumed after it, so the live range is already minimal
        if (!raceSeen.contains(key)) {
            raceSeen.add(key, true)
            racePairs.add(lo)
        }
    }
}
