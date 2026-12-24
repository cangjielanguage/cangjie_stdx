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
 * The PCT schedule log: the recorded event stream of one iteration and
 * its replay state. PctScheduler owns and drives it; the coordinator
 * never touches it. Replay mode walks the loaded events with a cursor:
 * decision methods peek the next expected event and consume it on a
 * match, or set `diverged` (a diverged replay stops consuming and
 * continues recording; the flag is reported on the schedule).
 *
 * LOCK CONTRACT: not thread-safe; every method runs under the
 * coordinator's lock. The scheduler's decision methods read and write
 * `diverged` directly (divergence is detected at their target checks).
 */
internal class PctScheduleLog {
    private let events = ArrayList<PctEvent>()
    // Replay state: loaded events (validated at load), cursor, diverged flag.
    private var diverged: Bool = false
    private var replayMode: Bool = false
    private var replayEvents: Array<PctEvent> = []
    private var replayCursor: Int64 = 0

    internal func isDiverged(): Bool {
        return diverged
    }

    internal func markDiverged(): Unit {
        diverged = true
    }

    /** Append one decision event (record mode; re-record on replay). */
    internal func logEvent(kind: PctEventKind, from: Int64, to: Int64, step: UInt64): Unit {
        events.add(PctEvent(kind: kind, from: Int32(from), to: Int32(to), step: step))
    }

    internal func eventsSnapshot(): Array<PctEvent> {
        return events.toArray()
    }

    /**
     * Load a recorded schedule for replay; call before spawning any
     * thread. Returns 0 on success, -1 empty schedule, -2 contains
     * `Resume` events (deadlock recovery depends on external wake timing),
     * -3 flagged deadlocked (a cycle abort unwound the actors mid-flight),
     * -4 flagged diverged (its tail is record-mode output), -5 recorded
     * for a different scenario (actor-count mismatch; slots and the
     * priority table are per-scenario), -6 an event names an actor slot
     * outside [0, expectedActorCount) (it would index the actor table out
     * of bounds).
     */
    internal func loadForReplay(schedule: PCTSchedule, expectedActorCount: Int64): Int32 {
        if (schedule.events.size == 0) {
            return -1
        }
        if (schedule.deadlocked) {
            return -3
        }
        if (schedule.diverged) {
            return -4
        }
        if (schedule.actorCount != expectedActorCount) {
            return -5
        }
        for (ev in schedule.events) {
            if (ev.kind == Resume) {
                return -2
            }
            // -1 means "no actor" (initial release, stranded token, timer
            // fire); anything else is a slot index into the actor table.
            if (ev.to >= 0 && Int64(ev.to) >= expectedActorCount) {
                return -6
            }
            if (ev.from >= 0 && Int64(ev.from) >= expectedActorCount) {
                return -6
            }
        }
        replayEvents = schedule.events
        replayCursor = 0
        replayMode = true
        diverged = false
        return 0
    }

    internal func isReplayMode(): Bool {
        return replayMode
    }

    /** The event at the cursor, unconsumed; None at the end or on `Resume`. */
    internal func peek(): ?PctEvent {
        if (replayCursor >= Int64(replayEvents.size)) {
            return None
        }
        let ev = replayEvents[replayCursor]
        if (ev.kind == Resume) {
            return None
        }
        return Some(ev)
    }

    internal func consume(): Unit {
        replayCursor++
    }

    /**
     * Is the next replay event a Timer? A recorded fire sits immediately
     * before the parking decision that triggered it, so transfer decisions
     * check this first: the fire's flip must precede their own consumption.
     */
    internal func peekIsTimer(): Bool {
        if (let Some(ev) <- peek()) {
            return ev.kind == Timer
        }
        return false
    }
    /**
     * The decision methods' replay-matching primitive: consume the peeked
     * event if its kind is `kind` or `altKind` and, when given, `from` and
     * `step` (the actor's decision counter) match. None = any. Returns the
     * consumed event, or None.
     *
     * Divergence is caller policy: a strict decision (block, park, unlock,
     * exit, spawn, the initial switch) treats None as divergence; a lenient
     * one (op-boundary or fair-yield switch: a non-matching event belongs
     * to a later decision) falls through to its fresh pick. Grant-target
     * validation is also the caller's: -1 is a legitimate recorded outcome
     * for park/exit decisions and a divergence for the rest.
     */
    internal func tryConsume(kind: PctEventKind, altKind!: ?PctEventKind = None,
        from!: ?Int64 = None, step!: ?UInt64 = None): ?PctEvent {
        let ev = peek() ?? return None
        if (ev.kind != kind) {
            var altOk = false
            if (let Some(alt) <- altKind) {
                altOk = ev.kind == alt
            }
            if (!altOk) {
                return None
            }
        }
        if (let Some(f) <- from) {
            if (Int64(ev.from) != f) {
                return None
            }
        }
        if (let Some(s) <- step) {
            if (ev.step != s) {
                return None
            }
        }
        consume()
        return Some(ev)
    }

    /**
     * Consume the run of recorded PCP events at the cursor, calling `apply`
     * for each promoted victim and re-logging each event verbatim: a
     * faithful replay's schedule equals the loaded one.
     */
    internal func consumePcps(apply: (Int64) -> Unit): Unit {
        while (replayCursor < Int64(replayEvents.size)) {
            let ev = replayEvents[replayCursor]
            if (ev.kind != Pcp) {
                break
            }
            apply(Int64(ev.to))
            replayCursor++
            logEvent(Pcp, Int64(ev.from), Int64(ev.to), ev.step)
        }
    }
}
