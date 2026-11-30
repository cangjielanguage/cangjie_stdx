/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.unittest.concurrent

/**
 * Execution mode of a concurrent scenario.
 *
 * - `Stress` (default): actors run simultaneously, perturbed by random
 *   Gaussian busy-loop backoff; rare interleavings take many iterations.
 * - `PCT` (Probabilistic Concurrency Testing): one actor holds the token
 *   at a time, switched at operation boundaries, blocking sync operations
 *   and (under `--cj-pct`) after every atomic operation, by random
 *   priorities and a bounded budget of priority-change points. Any bug
 *   needing at most K switches is found in a polynomial number of runs;
 *   every schedule is recorded and replayable. Requires a `--cj-pct` build
 *   (otherwise blocking inside actor operations is invisible to the
 *   scheduler and `activate()` rejects the uninstrumented binary).
 * - `DPOR` (Dynamic Partial Order Reduction with sleep sets): the same
 *   token protocol, but the dependency explorer drives the schedule
 *   deterministically (no seed): every sync dependency between segments of
 *   different actors is explored in both orders and sleep sets prune
 *   provably equivalent siblings. `iterations` is the schedule budget.
 *   Requires `--cj-pct` like PCT; with no mtrace runtime the memory-trace
 *   analysis reports no data races (see mtrace_ffi.cj).
 */
public enum TestMode {
    | Stress
    | PCT
    | DPOR
}

/**
 * How a primitive's current holders block an acquire; the cycle abort's
 * wait-for graph is built from this. Reserved for the unittest
 * infrastructure, not a general-purpose API.
 *
 * - `Exclusive`: at most one holder (mutex, monitor, reentrant mutex);
 *   the waiter gets one wait-edge, whose release is necessary for progress.
 * - `AllHolders`: every holder must act (a ReadWriteLock's shared key);
 *   each tracked holder gets a wait-edge.
 * - `AnyReleaser`: any single release suffices (semaphore permits), so no
 *   sound wait-edge exists and semaphore waits never join cycle detection
 *   (false negatives only).
 */
protected enum PctAcquireSemantics {
    | Exclusive
    | AllHolders
    | AnyReleaser
}

/**
 * Kind of a recorded PCT schedule event. The token moved to `to` in every
 * kind except `Spawn` (`to` is the slot), `Pcp` (`to` is the promoted
 * actor) and `Deadlock` / `Resume` / `Timer` (`to` is -1).
 *
 * - `Switch`: `from` yielded the token (`from == -1`: initial release).
 * - `Block`: `from` blocked in a sync primitive.
 * - `Wait`: `from` parked, keyed by the waited object: a mediated
 *   mutex/semaphore acquire or condition wait (its inner-lock release is
 *   part of this event), or the Mesa re-acquire after a notified wait.
 * - `Done`: `from` finished (`to == -1`: nobody left).
 * - `Complete`: as `Done`, but the actor's completed future also flipped
 *   its waiting joiners to `Gated`; reserved, never produced today.
 * - `Unlock` / `Release`: `from` unlocked a mutex / released a semaphore
 *   with mediated waiters, which flipped to `Gated`; the releaser yielded
 *   and `to` may be `from` itself. Without waiters nothing is logged.
 * - `Notify` / `NotifyAll`: `from` notified a condition with a mediated
 *   waiter: one / every waiter flipped to `Gated`, the notifier yielded,
 *   and `to` may be `from` itself. Without waiters nothing is logged.
 * - `Spawn`: actor `to` registered with inserted priority rank `step`
 *   (initial actor `i` takes slot `i`); `from` is the registering side
 *   (`-1`: the runner's initial spawn).
 * - `Pcp`: a priority-change point promoted `to` to top priority.
 * - `FairYield`: `from` voluntarily yielded at a grid point (fair mode).
 * - `Deadlock`: no gated actor remained while some actor was not done (a
 *   timed-wait expiry or a non-actor release can still revive a waiter),
 *   or the park closed a cycle in the wait-for graph (a proven deadlock).
 *   The iteration aborts and every actor unwinds.
 * - `Resume`: the token was claimed back after a deadlock by an external
 *   wake: a timed-wait expiry, or a non-actor release flipping a mediated
 *   waiter while the token was stranded.
 * - `Timer`: at a quiescence point (no gated actor) the virtual clock
 *   advanced to the deadline in `step` (nanoseconds) and `from` was
 *   granted the token directly. Unlike `Resume` it replays: PCT actor
 *   sleeps and finite waits use the virtual clock, never wall time.
 */
protected enum PctEventKind <: Equatable<PctEventKind> & ToString {
    | Switch
    | Block
    | Wait
    | Done
    | Complete
    | Unlock
    | Release
    | Notify
    | NotifyAll
    | Spawn
    | Pcp
    | Deadlock
    | Resume
    | FairYield
    | Timer

    public override operator func ==(other: PctEventKind): Bool { // cjlint-ignore !G.OPR.01 parameterless enum: the language requires this manual == to satisfy Equatable<T>; match-based constructor comparison is the only possible implementation
        match ((this, other)) {
            case (Switch, Switch) => true
            case (Block, Block) => true
            case (Wait, Wait) => true
            case (Done, Done) => true
            case (Complete, Complete) => true
            case (Unlock, Unlock) => true
            case (Release, Release) => true
            case (Notify, Notify) => true
            case (NotifyAll, NotifyAll) => true
            case (Spawn, Spawn) => true
            case (Pcp, Pcp) => true
            case (FairYield, FairYield) => true
            case (Deadlock, Deadlock) => true
            case (Resume, Resume) => true
            case (Timer, Timer) => true
            case _ => false
        }
    }

    public func toString(): String {
        match (this) {
            case Switch => "Switch"
            case Block => "Block"
            case Wait => "Wait"
            case Done => "Done"
            case Complete => "Complete"
            case Unlock => "Unlock"
            case Release => "Release"
            case Notify => "Notify"
            case NotifyAll => "NotifyAll"
            case Spawn => "Spawn"
            case Pcp => "Pcp"
            case FairYield => "FairYield"
            case Deadlock => "Deadlock"
            case Resume => "Resume"
            case Timer => "Timer"
        }
    }
}

/**
 * One recorded PCT scheduling decision. `step` is the acting actor's
 * decision counter at the event (incremented at each operation boundary);
 * replay keys on it so a recorded switch reproduces at the same boundary.
 */
protected struct PctEvent {
    protected PctEvent(
        protected let kind!: PctEventKind,
        public let from!: Int32 = -1,
        public let to!: Int32 = -1,
        public let step!: UInt64 = 0
    ) {}
}

/**
 * Starvation accounting for one actor, derived from the event log.
 * `waits`/`blocks` count its mediated / runtime parks; a park's span is
 * the number of decision events until the token was granted to the actor
 * again, truncated for parks never answered, which `openWaits` counts.
 */
protected struct PctWaitStat {
    public PctWaitStat(
        public let actorId!: Int64,
        public let waits!: Int64 = 0,
        public let blocks!: Int64 = 0,
        public let totalWaitSpan!: Int64 = 0,
        public let maxWaitSpan!: Int64 = 0,
        public let openWaits!: Int64 = 0
    ) {}
}

/**
 * A recorded (or to-be-replayed) PCT schedule for one scenario iteration.
 * Obtain one from `ScenarioResult.pctSchedule` after a PCT-mode run and
 * pass it to `ScenarioBuilder.replaySchedule(...)` to reproduce the same
 * interleaving with the same binary. Schedules flagged `deadlocked` or
 * `diverged`, or containing `Resume` events, are rejected at replay load.
 *
 * Only the initial actors take slots (actor `i` takes slot `i`, with a
 * `Spawn` event and a drawn priority rank); user-invoked spawns never
 * register. `actorCount` is the initial-actor count, `spawnedActors`
 * counts every registered actor.
 */
public class PCTSchedule {
    protected PCTSchedule(
        protected let seed!: UInt64,
        internal let actorCount!: Int64,
        protected let pcpBudget!: Int64,
        protected let events!: Array<PctEvent>,
        protected let diverged!: Bool = false,
        protected let deadlocked!: Bool = false,
        protected let pollCount!: UInt64 = 0, // cjlint-ignore !G.FUN.01 config-carrier signature: the named parameters are the structured configuration/context of this framework step; bundling them into a struct would only move the count
        protected let gridPoints!: UInt64 = 0, // cjlint-ignore !G.FUN.01
        internal let starvationSwitches!: UInt64 = 0, // cjlint-ignore !G.FUN.01
        /** Actors spawned during the iteration that registered. */
        internal let spawnedActors!: UInt64 = 0, // cjlint-ignore !G.FUN.01
        /**
         * High-water mark of the armed-timer list (virtual clock; diagnostic):
         * exceeds the waiter count only if the stale-entry purge regressed.
         */
        protected let timersHighWater!: Int64 = 0, // cjlint-ignore !G.FUN.01
        /**
         * Actor path of the wait-for cycle that aborted the iteration
         * (e.g. `[1, 0, 1]`); `None` when no cycle was detected.
         */
        protected let deadlockCycle!: ?Array<Int64> = None // cjlint-ignore !G.FUN.01
    ) {}

    /** Single-line diagnostic summary. */
    public func report(): String { // cjlint-ignore !G.FUN.01 single cohesive algorithm block; splitting it would scatter the invariant across helpers without simplifying any step
        // cjlint-ignore -start !G.VAR.02 the variables below thread state across loop/algorithm iterations (accumulators or framework context); narrowing their scopes would change semantics
        var switches = 0
        var pcps = 0
        var blocks = 0
        var waits = 0
        var dones = 0
        var completes = 0
        var unlocks = 0
        var releases = 0
        var notifies = 0
        var notifyAlls = 0
        var spawns = 0
        var fairYields = 0
        var deadlocks = 0
        var timers = 0
        for (ev in events) {
        // cjlint-ignore -end
            match (ev.kind) {
                case Switch => switches++
                case Block => blocks++
                case Wait => waits++
                case Done => dones++
                case Complete => completes++
                case Unlock => unlocks++
                case Release => releases++
                case Notify => notifies++
                case NotifyAll => notifyAlls++
                case Spawn => spawns++
                case Pcp => pcps++
                case FairYield => fairYields++
                case Deadlock => deadlocks++
                case Timer => timers++
                case Resume => ()
            }
        }
        var maxWait = 0 // cjlint-ignore !G.VAR.02 the variable threads state across loop/algorithm iterations (accumulator or framework context); narrowing its scope would change semantics
        for (st in waitStats()) {
            if (maxWait < st.maxWaitSpan) {
                maxWait = st.maxWaitSpan
            }
        }
        var status = if (deadlocked) { // cjlint-ignore !G.VAR.02 the variable threads state across loop/algorithm iterations (accumulator or framework context); narrowing its scope would change semantics
            "DEADLOCKED"
        } else if (diverged) {
            "DIVERGED"
        } else {
            "ok"
        }
        if (let Some(cycle) <- deadlockCycle) {
            status += "(cycle="
            var first = true // cjlint-ignore !G.VAR.02 the variable threads state across loop/algorithm iterations (accumulator or framework context); narrowing its scope would change semantics
            for (a in cycle) {
                if (!first) {
                    status += "->"
                }
                status += "${a}"
                first = false
            }
            status += ")"
        }
        "PCT(seed=${seed}, actors=${actorCount}, pcpBudget=${pcpBudget}, " +
            "polls=${pollCount}, gridPoints=${gridPoints}, events=${events.size}: ${switches} switches, " +
            "${pcps} pcps, ${blocks} blocks, ${waits} waits, ${unlocks} unlocks, ${releases} releases, " +
            "${notifies} notifies, ${notifyAlls} notifyAlls, ${spawns} spawns, ${fairYields} fairYields, " +
            "${dones} dones, ${completes} completes, ${deadlocks} deadlocks, ${timers} timers, " +
            "${starvationSwitches} starvations, maxWait=${maxWait}, ${status})"
    }

    /** One `PctWaitStat` per referenced actor slot, derived on demand. */
    protected func waitStats(): Array<PctWaitStat> { // cjlint-ignore !G.FUN.01 single cohesive algorithm block; splitting it would scatter the invariant across helpers without simplifying any step
        var slots = actorCount
        for (ev in events) {
            if (Int64(ev.from) + 1 > slots) {
                slots = Int64(ev.from) + 1
            }
            if (Int64(ev.to) + 1 > slots) {
                slots = Int64(ev.to) + 1
            }
        }
        if (slots <= 0) {
            return []
        }
        // cjlint-ignore -start !G.VAR.02 the variables below thread state across loop/algorithm iterations (accumulators or framework context); narrowing their scopes would change semantics
        let waits = Array<Int64>(slots, { _ => 0 })
        let blocks = Array<Int64>(slots, { _ => 0 })
        let totalSpan = Array<Int64>(slots, { _ => 0 })
        let maxSpan = Array<Int64>(slots, { _ => 0 })
        let open = Array<Int64>(slots, { _ => 0 })
        var i = 0
        // cjlint-ignore -end
        while (i < events.size) {
            let ev = events[i]
            if ((ev.kind == Wait || ev.kind == Block) && ev.from >= 0) {
                let a = Int64(ev.from)
                if (ev.kind == Wait) {
                    waits[a] += 1
                } else {
                    blocks[a] += 1
                }
                // The grant: the next event targeting `a`, or its `Resume`.
                var granted = -1
                var j = i + 1
                while (j < events.size) {
                    let g = events[j]
                    if (Int64(g.to) == a || (g.kind == Resume && Int64(g.from) == a)) {
                        granted = j
                        break
                    }
                    j++
                }
                let span = if (granted >= 0) {
                    granted - i
                } else {
                    events.size - i // never answered: the truncated span
                }
                totalSpan[a] += span
                if (span > maxSpan[a]) {
                    maxSpan[a] = span
                }
                if (granted < 0) {
                    open[a] += 1
                }
            }
            i++
        }
        let stats = Array<PctWaitStat>(slots, { i => PctWaitStat(
            actorId: Int64(i),
            waits: waits[i],
            blocks: blocks[i],
            totalWaitSpan: totalSpan[i],
            maxWaitSpan: maxSpan[i],
            openWaits: open[i]
        ) })
        return stats
    }

    /** Multi-line per-actor starvation report. */
    public func waitStatsReport(): String {
        let stats = waitStats()
        if (stats.size == 0) {
            return "wait stats: no actors"
        }
        var s = "wait stats (spans in decision events):\n"
        for (st in stats) {
            s += "  actor ${st.actorId}: waits=${st.waits} blocks=${st.blocks} " +
                "totalSpan=${st.totalWaitSpan} maxSpan=${st.maxWaitSpan} open=${st.openWaits}\n"
        }
        return s
    }
}