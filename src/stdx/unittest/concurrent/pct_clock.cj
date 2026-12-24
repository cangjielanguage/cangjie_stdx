/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.unittest.concurrent

import std.collection.ArrayList

/**
 * One armed virtual timer: absolute logical deadline, the waiting actor
 * and the key it was parked under at arm time. An entry is LIVE exactly
 * while its actor is still `Waiting` on that key (anything else makes it
 * stale); stale entries are purged lazily, at fire time.
 */
internal class PctTimerEntry {
    internal let deadline: Int64
    internal let actor: Int64
    internal let key: Object

    internal init(deadline!: Int64, actor!: Int64, key!: Object) {
        this.deadline = deadline
        this.actor = actor
        this.key = key
    }
}

/**
 * The virtual clock of one iteration (PctScheduler drives it): a logical
 * nanosecond counter unrelated to wall time, plus the armed timers. It
 * advances ONLY at scheduled quiescence (the token stranded, nobody
 * gated), when the earliest valid timer fires and its waiter is granted
 * the token directly (the replayable `Timer` event) — so time never
 * overtakes a runnable actor and notify-vs-timeout races resolve
 * schedule-driven.
 *
 * LOCK CONTRACT: not thread-safe on its own; every method runs under the
 * engine lock. No RNG draws: the pick (earliest deadline, ties by lowest
 * slot) is deterministic, so replays cannot desync.
 */
internal class PctClock {
    // Armed timers; a linear scan suffices (few actors) and keeps the
    // tie-break (earliest deadline, then lowest slot) explicit.
    private let timers = ArrayList<PctTimerEntry>()
    // Largest size the armed list ever reached (a diagnostic; see arm()).
    private var highWater: Int64 = 0 // cjlint-ignore !G.VAR.02 the variable threads state across loop/algorithm iterations (accumulator or framework context); narrowing its scope would change semantics
    // The logical now in nanoseconds; only advanceTo moves it forward.
    private var now: Int64 = 0

    /** Arm a timer for `me` (parked Waiting on `key`): the deadline is
     * fixed now (the wait's entry), saturating at Int64.Max; a barging
     * re-wait never re-arms, so it cannot extend. */
    internal func arm(me: Int64, key: Object, nanos: Int64): Unit {
        // Drop `me`'s previous entry: it is stale by construction (that
        // wait ended by a notify — a fire consumes its entry via `take`).
        // Purging here, not only in earliestValid (the quiescence path),
        // bounds the list to one entry per parked waiter; a wait/notify
        // loop that never strands would otherwise grow it without bound.
        var i: Int64 = Int64(timers.size) - 1
        while (i >= 0) {
            if (timers[i].actor == me) {
                timers.remove(at: i)
            }
            i -= 1
        }
        var deadline = Int64.Max // cjlint-ignore !G.VAR.02 the variable threads state across loop/algorithm iterations (accumulator or framework context); narrowing its scope would change semantics
        if (nanos < Int64.Max - now) {
            deadline = now + nanos
        }
        timers.add(PctTimerEntry(deadline: deadline, actor: me, key: key))
        let size = Int64(timers.size)
        if (size > highWater) {
            highWater = size
        }
    }

    /** Largest armed-list size seen in this window (a diagnostic). */
    internal func armedHighWater(): Int64 {
        return highWater
    }

    /**
     * The earliest LIVE timer, purging stale entries (the actor no longer
     * Waiting on the entry's key). NOT removed: the fire decision checks
     * the replay cursor first and `take`s the entry only when it fires (a
     * diverged replay still fires).
     */
    internal func earliestValid(table: PctActorTable): ?PctTimerEntry {
        var best: ?PctTimerEntry = None
        var i: Int64 = Int64(timers.size) - 1
        while (i >= 0) {
            let e = timers[i]
            var live = false
            if (table.stateOf(e.actor) == Waiting) {
                if (let Some(k) <- table.waitKeyOf(e.actor)) {
                    live = refEq(k, e.key)
                }
            }
            if (!live) {
                timers.remove(at: i)
            } else if (best.isNone()) {
                best = Some(e)
            } else {
                let b = best.getOrThrow() // cjlint-ignore !G.ERR.03 invariant-guarded extraction: a preceding isNone()/contains() gate (or the ScenarioBuilder contract, see comment) guarantees Some here; None would be a framework bug where throwing is the intended behavior
                if (e.deadline < b.deadline || (e.deadline == b.deadline && e.actor < b.actor)) {
                    best = Some(e)
                }
            }
            i--
        }
        return best
    }

    /** Consume a fired entry (by identity). */
    internal func take(entry: PctTimerEntry): Unit {
        var i: Int64 = 0
        while (i < Int64(timers.size)) {
            if (refEq(timers[i], entry)) {
                timers.remove(at: i)
                return
            }
            i++
        }
    }

    /** Advance the logical clock to a fired deadline (monotone). */
    internal func advanceTo(deadline: Int64): Unit {
        if (deadline > now) {
            now = deadline
        }
    }
}
