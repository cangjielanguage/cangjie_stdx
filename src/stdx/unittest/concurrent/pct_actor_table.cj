/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.unittest.concurrent

import std.sync.Monitor
import std.collection.ArrayList

/**
 * The per-actor slot storage of one PCT iteration (the coordinator owns
 * and drives it): one slot per actor in growable parallel arrays. The
 * table stores and decides nothing — policy lives in the scheduler,
 * protocol decisions in the coordinator.
 *
 * LOCK CONTRACT: NOT thread-safe on its own; every method runs under the
 * coordinator's lock, except the lock-free `tidToActor`. Transitions are
 * semantic — each is the full consistent mutation of every array (e.g.
 * `markGated`/`markRunning` also clear the wait registration).
 */

/** Actor states (coordinator-owned; the single source of protocol truth). */
internal enum PctActorState <: Equatable<PctActorState> {
    | Unused
    | Gated // parked on its gate semaphore (registration, switch-out, post-block)
    | Running // token holder
    | Blocked // parked inside a sync primitive (its sync-wrap enter fired)
    | Waiting // mediated wait: parked on its gate inside the sync-wrap
    // ENTER (not inside a runtime primitive), keyed by the waited object
    // (waitKey); woken only by the key owner's completion flip
    | Finished

    public override operator func ==(other: PctActorState): Bool { // cjlint-ignore !G.OPR.01 parameterless enum: the language requires this manual == to satisfy Equatable<T>; match-based constructor comparison is the only possible implementation
        match ((this, other)) {
            case (Unused, Unused) => true
            case (Gated, Gated) => true
            case (Running, Running) => true
            case (Blocked, Blocked) => true
            case (Waiting, Waiting) => true
            case (Finished, Finished) => true
            case _ => false
        }
    }
}

/**
 * Park-until-grant gate: the actor-side half of every token hand-off. An
 * open may precede the park (the grantee can still be in managed frames)
 * and is then consumed by the park loop. A std.sync Monitor: precompiled
 * code, so these parks never re-enter the PCT dispatch.
 */
private class PctGate {
    private let monitor = Monitor()
    private var opened = false

    /** Park the calling actor until a grant consumes the flag. The wait
     * runs in a drain section (pct_engine_lock.cj): parked with the engine
     * lock held, the actor would deadlock the grantee's next region. The
     * drain lives HERE, not at the call sites, and the gate monitor is a
     * leaf (nothing takes the engine lock holding it), so the rest is safe
     * under the lock. Must be called inside a region (every park site is). */
    public func park(): Unit {
        pctWithTemporarilyUnlocked { =>
            monitor.lock()
            while (!opened) {
                monitor.wait()
            }
            opened = false
            monitor.unlock()
        }
    }

    /** Grant one park: wake a parked actor or arm the next one. */
    public func openGate(): Unit {
        monitor.lock()
        opened = true
        monitor.notify()
        monitor.unlock()
    }
}

internal class PctActorTable {
    // cjthread id per actor (>= 1; 0 = not yet started), recorded by each
    // actor at its own registration; see tidToActor for the lock-free rule.
    private var actorTids: Array<Int64>
    // Park-until-grant gates, one per actor (see PctGate).
    private var gates: Array<PctGate>
    private var state: Array<PctActorState>
    private var priority: Array<Int64> // 1 = highest; mutated by PCP/promote
    private var pollCount: Array<UInt64> // per-actor decision counter (replay key)
    // Per-slot stamp of the most recent park-into-Gated (monotone counter);
    // the fair-mode yield picks the smallest — see pickFairYield for why.
    private var gateSeq: Array<UInt64>
    private var gateSeqCounter: UInt64 = 0u64
    // Mediated waits: the key each Waiting actor parked under (a joined
    // future, a condition, a wrapper's mutex/semaphore, a virtual-sleep
    // timer key); None otherwise. The owner's childExit flips every
    // refEq-matching waiter to Gated BEFORE its own Done/Complete pick:
    // one atomic decision, so no runtime wake can race the schedule.
    private var waitKey: Array<?Object>
    // Edge semantics of each Waiting actor's park in the wait-for graph
    // (set and cleared together with waitKey).
    private var waitEdge: Array<PctWaitEdgeKind>
    // Each dynamic child's future identity, recorded at registration (a
    // retained route; see liveChildOwner).
    private var myFuture: Array<?Object>
    // Set when a PctClock timer fires this actor out of its timed Waiting
    // park; its wake path reads it to tell a timeout from a notify flip.
    private var timerFired: Array<Bool>
    // Slots in use: the runner spawns the initial actors in actor order,
    // so initial actor i takes slot i (user-invoked spawns never register).
    // All iteration bounds use this, not actorCount.
    private var slots: Int64

    internal init() {
        gates = []
        actorTids = []
        state = []
        priority = []
        pollCount = []
        waitKey = []
        waitEdge = []
        myFuture = []
        timerFired = []
        gateSeq = []
        slots = 0
    }

    /** How many actor slots are in use (every registered actor so far). */
    internal func slotCount(): Int64 {
        return slots
    }

    /**
     * Grow the table to cover `slot` (a replay may re-bind a lower slot;
     * `slots` never shrinks): under the engine lock every array is rebuilt
     * double-size, element identity preserved, so lock-free readers can
     * keep snapshots of the old arrays. NOTE: `slots` is published BEFORE
     * the arrays are swapped — see tidToActor for the reader-side rule.
     */
    internal func ensureSlot(slot: Int64): Unit {
        if (slot >= slots) {
            slots = slot + 1
        }
        let cap = Int64(state.size)
        if (slots <= cap) {
            return
        }
        var newCap = if (cap == 0) {
            Int64(1)
        } else {
            cap
        }
        while (newCap < slots) {
            newCap = newCap * 2
        }
        state = Array<PctActorState>(newCap, { i => if (i < cap) { state[i] } else { Unused } })
        actorTids = Array<Int64>(newCap, { i => if (i < cap) { actorTids[i] } else { 0 } })
        priority = Array<Int64>(newCap, { i => if (i < cap) { priority[i] } else { 0 } })
        pollCount = Array<UInt64>(newCap, { i => if (i < cap) { pollCount[i] } else { 0u64 } })
        waitKey = Array<?Object>(newCap, { i => if (i < cap) { waitKey[i] } else { None } })
        waitEdge = Array<PctWaitEdgeKind>(newCap, { i => if (i < cap) { waitEdge[i] } else { NoEdge } })
        myFuture = Array<?Object>(newCap, { i => if (i < cap) { myFuture[i] } else { None } })
        timerFired = Array<Bool>(newCap, { i => if (i < cap) { timerFired[i] } else { false } })
        gateSeq = Array<UInt64>(newCap, { i => if (i < cap) { gateSeq[i] } else { 0u64 } })
        gates = Array<PctGate>(newCap, { i => if (i < cap) { gates[i] } else { PctGate() } })
    }

    // --- Identity ---

    // cjthread id -> actor index; 0 (unregistered) never matches a real
    // tid (>= 1). LOCK-FREE, the one exception to the lock contract: each
    // entry is written once by its own actor on its own thread (single
    // writer), and every lookup that matters is the caller's own entry,
    // which its registration precedes in program order. The scan is
    // bounded by the SNAPSHOT'S OWN LENGTH, never `slots`: ensureSlot
    // publishes `slots` before the grown arrays, so a lock-free reader can
    // see the torn pair (new bound, old array), and indexing by `slots`
    // could go out of bounds (mid-grow, or on a still-empty table). An
    // entry beyond the snapshot can only be the reader's own, already in
    // it; the uninitialized tail is 0.
    internal func tidToActor(tid: Int64): ?Int64 {
        let tids = actorTids
        let n = tids.size
        var i: Int64 = 0
        while (i < n) {
            if (tids[i] == tid) {
                return Some(i)
            }
            i++
        }
        return None
    }

    /** Record `slot`'s owning thread id (registration, on its own thread). */
    internal func setTid(slot: Int64, tid: Int64): Unit {
        actorTids[slot] = tid
    }

    /** Claim `tid` for `slot` (on the child's thread): clears a pooled
     * cjthread predecessor's stale tid and returns the first LIVE
     * predecessor still holding it, or -1. A live actor can never share
     * the child's tid, so the caller reports a hit as a protocol failure. */
    internal func claimTid(slot: Int64, tid: Int64): Int64 {
        var live: Int64 = -1
        var i: Int64 = 0
        while (i < slotCount()) {
            if (i != slot && tidOf(i) == tid) {
                if (!isFinished(i) && live < 0) {
                    live = i
                }
                clearTid(i)
            }
            i += 1
        }
        setTid(slot, tid)
        return live
    }

    /** Forget a slot's thread id (pooled-cjthread reuse cleanup). */
    internal func clearTid(slot: Int64): Unit {
        actorTids[slot] = 0
    }

    internal func tidOf(slot: Int64): Int64 {
        return actorTids[slot]
    }

    // --- Protocol state: queries ---

    internal func stateOf(slot: Int64): PctActorState {
        return state[slot]
    }

    /** The stamp of the actor's most recent park-into-Gated (smaller =
     * gated longer); read by the fair-mode yield. */
    internal func gateSeqOf(slot: Int64): UInt64 {
        return gateSeq[slot]
    }

    internal func isGated(slot: Int64): Bool {
        return slot >= 0 && slot < slots && state[slot] == Gated
    }

    internal func isWaiting(slot: Int64): Bool {
        return slot >= 0 && slot < slots && state[slot] == Waiting
    }

    internal func isFinished(slot: Int64): Bool {
        return slot >= 0 && slot < slots && state[slot] == Finished
    }

    /** Any other actor parked on its gate (a fair-scheduling candidate)? */
    internal func hasGatedPeer(me: Int64): Bool {
        var i: Int64 = 0
        while (i < slots) {
            if (i != me && state[i] == Gated) {
                return true
            }
            i++
        }
        return false
    }

    /** The other Gated actors (the obstruction-rescue candidates). */
    internal func gatedPeersOf(me: Int64): Array<Int64> {
        let out = ArrayList<Int64>()
        var i: Int64 = 0
        while (i < slots) {
            if (i != me && state[i] == Gated) {
                out.add(i)
            }
            i += 1
        }
        return out.toArray()
    }

    /** Any actor Blocked or Waiting? (The deadlock record's condition.) */
    internal func anyWaitingOrBlocked(): Bool {
        var i: Int64 = 0
        while (i < slots) {
            if (state[i] == Blocked || state[i] == Waiting) {
                return true
            }
            i++
        }
        return false
    }

    /** Every actor Finished? (The drain's completion condition.) */
    internal func allFinished(): Bool {
        var i: Int64 = 0
        while (i < slots) {
            if (state[i] != Finished) {
                return false
            }
            i++
        }
        return true
    }

    // --- Protocol state: transitions (each the full consistent mutation) ---

    /** Gated and waiting on nothing (also the flip of a notified waiter,
     * whose registration this clears); stamps the gate-order sequence. */
    internal func markGated(slot: Int64): Unit {
        state[slot] = Gated
        gateSeqCounter += 1u64
        gateSeq[slot] = gateSeqCounter
        waitKey[slot] = None
        waitEdge[slot] = NoEdge
    }

    /** A runtime-primitive park (its sync-wrap enter fired). */
    internal func markBlocked(slot: Int64): Unit {
        state[slot] = Blocked
    }

    /** Mediated wait: parked on its own gate, keyed by the waited object. */
    internal func markWaiting(slot: Int64, key: Object, edge: PctWaitEdgeKind): Unit {
        state[slot] = Waiting
        waitKey[slot] = Some(key)
        waitEdge[slot] = edge
    }

    /** Token grant / uncontended acquire: running, no wait registration. */
    internal func markRunning(slot: Int64): Unit {
        state[slot] = Running
        waitKey[slot] = None
        waitEdge[slot] = NoEdge
    }

    /** Actor completion. */
    internal func markFinished(slot: Int64): Unit {
        state[slot] = Finished
    }

    /** The unique Running slot (the token holder), or -1 (quiescence /
     * pre-release). The DPOR spawn-edge hook finds the spawner here: it
     * really-parks on the registrar holding the token, so it stays Running. */
    internal func runningSlot(): Int64 {
        var i: Int64 = 0
        while (i < slots) {
            if (state[i] == Running) {
                return i
            }
            i += 1
        }
        return -1
    }

    // --- Mediated wait registration (wait-for graph queries) ---

    internal func waitKeyOf(slot: Int64): ?Object {
        return waitKey[slot]
    }

    internal func waitEdgeOf(slot: Int64): PctWaitEdgeKind {
        return waitEdge[slot]
    }

    /** Flip up to `max` Waiting actors keyed on `key` (refEq) to Gated
     * (`notify` flips one waiter; `unlock`/`release`/`notifyAll` all), so
     * the very next pick sees them. Returns how many flipped. */
    internal func flipWaiting(key: Object, max!: Int64 = Int64.Max): Int64 {
        var flipped: Int64 = 0
        var i: Int64 = 0
        while (i < slots && flipped < max) {
            if (state[i] == Waiting) {
                if (let Some(k) <- waitKey[i] && refEq(k, key)) {
                    markGated(i)
                    flipped += 1
                }
            }
            i++
        }
        return flipped
    }

    // --- Future ownership (recorded at child registration) ---

    /** Record `slot`'s own future identity (its `ident` at registration). */
    internal func setMyFuture(slot: Int64, f: Object): Unit {
        myFuture[slot] = Some(f)
    }

    /** The live registered child-owner slot of `f` (None = none). The scan
     * is exact: an owner is not Finished exactly while its future may be
     * incomplete (a completed future's owner is Finished, or mid-exit
     * holding the token, which excludes a concurrent waiter). Only
     * future-identified children carry entries (none register today — a
     * retained route; runner actors and external threads never mediate). */
    internal func liveChildOwner(f: Object): ?Int64 {
        var i: Int64 = 0
        while (i < slots) {
            if (state[i] != Finished) {
                if (let Some(mf) <- myFuture[i] && refEq(mf, f)) {
                    return Some(i)
                }
            }
            i++
        }
        return None
    }

    // --- The virtual-timer fired marker (both sides under the engine lock) ---

    internal func setTimerFired(slot: Int64, on: Bool): Unit {
        timerFired[slot] = on
    }

    internal func timerFiredOf(slot: Int64): Bool {
        return timerFired[slot]
    }

    // --- Priorities (storage; the policy stays with the scheduler) ---

    internal func priorityOf(slot: Int64): Int64 {
        return priority[slot]
    }

    internal func setPriority(slot: Int64, p: Int64): Unit {
        priority[slot] = p
    }

    /** The highest priority rank among the other slots (0 when none). */
    internal func maxPriorityOtherThan(slot: Int64): Int64 {
        var maxPrio: Int64 = 0
        var i: Int64 = 0
        while (i < slots) {
            if (i != slot && priority[i] > maxPrio) {
                maxPrio = priority[i]
            }
            i++
        }
        return maxPrio
    }

    /** Assign `slot` the rank `rank`, shifting every priority >= rank up
     * by one (keeping the priority set dense, like promote does). */
    internal func insertPriorityAt(slot: Int64, rank: Int64): Unit {
        var i: Int64 = 0
        while (i < slots) {
            if (i != slot && priority[i] >= rank) {
                priority[i] = priority[i] + 1
            }
            i++
        }
        priority[slot] = rank
    }

    // --- Decision counters (the replay key) ---

    internal func bumpPoll(slot: Int64): Unit {
        pollCount[slot] += 1u64
    }

    internal func pollCountOf(slot: Int64): UInt64 {
        return pollCount[slot]
    }

    /** Reset at (re)registration: a fresh actor's decisions start at 0. */
    internal func resetPoll(slot: Int64): Unit {
        pollCount[slot] = 0u64
    }

    // --- Gates ---

    /** Park the calling actor until a grant (see PctGate). */
    internal func park(slot: Int64): Unit {
        gates[slot].park()
    }

    /** Grant one park on `slot`'s gate (wake or arm). */
    internal func openGate(slot: Int64): Unit {
        gates[slot].openGate()
    }
}
