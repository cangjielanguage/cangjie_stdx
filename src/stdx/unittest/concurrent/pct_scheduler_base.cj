/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.unittest.concurrent

/**
 * How a segment touched a synchronizing key (see noteSync). DPOR's
 * dependency oracle: a shared key is a dependency unless BOTH sides
 * touched it with pure reads (`AtomicRead` notes commute); lock,
 * condition and future keys always depend both ways. The race reporter
 * derives only release -> acquire happens-before edges (a `Release`
 * segment happens before another actor's later-closing `Acquire` of the
 * same key); atomics carry none — key identities yield no read-from
 * relation.
 */
internal enum PctSyncNoteKind <: Equatable<PctSyncNoteKind> {
    | Acquire // an acquire attempt / completed acquire / condition wait / mediated join
    | Release // a release / unlock / notify / condition-wait's lock release / child completion
    | AtomicRead  // an atomic read (a load; a FAILED compare-and-swap)
    | AtomicWrite // an atomic write (a store, swap or RMW; a SUCCESSFUL compare-and-swap)

    public override operator func ==(other: PctSyncNoteKind): Bool { // cjlint-ignore !G.OPR.01 parameterless enum: the language requires this manual == to satisfy Equatable<T>; match-based constructor comparison is the only possible implementation
        match ((this, other)) {
            case (Acquire, Acquire) => true
            case (Release, Release) => true
            case (AtomicRead, AtomicRead) => true
            case (AtomicWrite, AtomicWrite) => true
            case _ => false
        }
    }
}

/**
 * The verdict of the starvation recovery point (noteGridContinue):
 * `RunOn` — continue; `YieldNow` — the iteration switches to fair
 * scheduling and the caller yields; `Obstruct` — the caller leaves the
 * engine region and throws the carried exception.
 */
internal enum GridWallVerdict {
    | RunOn
    | YieldNow
    | Obstruct(ObstructionDetectedException)
}

/**
 * The abstract scheduling policy of one iteration (pct_coordinator.cj
 * owns and drives it). The transfer methods are TEMPLATES — replay
 * consumption, grant validation, the divergence flag and event recording
 * live here — and each fresh PICK is a `pick*` hook: the defaults are the
 * PCT picks, DporScheduler overrides them with guide-driven decisions.
 * The `on*` hooks are documented at their definitions. Everything is a
 * pure function of the actor table plus the policy's own decision state:
 * no parks, wakes or token bookkeeping (the coordinator's protocol).
 *
 * LOCK CONTRACT: NOT thread-safe on its own; every method is called by the
 * coordinator under its lock.
 */
internal abstract class PctBaseScheduler {
    protected let table: PctActorTable
    // The recorded event stream + replay state (see PctScheduleLog).
    protected let log = PctScheduleLog()
    // The virtual clock (pct_clock.cj); fires only at quiescence (fireTimer).
    protected let clock = PctClock()

    // Anti-starvation (every policy): a serializing scheduler can livelock
    // on an operation waiting for a frozen peer, so `starvationThreshold`
    // consecutive grid checks trigger `obstructionPolicy`: always
    // YieldFairly for PCT (the liveness mechanism), the scenario's choice
    // for DPOR (default ThrowObstruction).
    protected let starvationThreshold: UInt64
    protected let obstructionPolicy: ObstructionPolicy
    protected var starvationPolls: UInt64 = 0
    protected var fairMode: Bool = false
    private var starvationSwitches: UInt64 = 0

    // Voluntary-switch bound (PctWindowConfig.switchBound): the maximum
    // number of op-boundary/grid preemptions per schedule, -1 = unbounded.
    // Counted by opBoundarySwitch (record and replay alike), enforced by
    // the PCT pick only (DPOR is bounded plan-side); forced transfers and
    // fair-mode yields never count (liveness, not exploration).
    protected let switchBound: Int64
    private var voluntarySwitches: UInt64 = 0

    // Decision accounting (reported on the schedule).
    private var gridPoints: UInt64 = 0 // grid dispatches reached
    private var totalPolls: UInt64 = 0

    protected init(starvationThreshold!: UInt64, table!: PctActorTable, switchBound!: Int64 = -1,
        obstructionPolicy!: ObstructionPolicy = YieldFairly) {
        this.starvationThreshold = starvationThreshold
        this.obstructionPolicy = obstructionPolicy
        this.switchBound = switchBound
        this.table = table
    }

    // --- Policy hooks ---

    /** Head of every transfer decision, before the replay-or-fresh branch.
     * PCT: the priority-change-point machinery (the RNG draw in record
     * mode, the recorded event's consumption in replay). Default: nothing. */
    protected open func onDecisionPoint(holder: Int64): Unit {}

    /** Head of a decision made on an actor's own thread: `me`'s mtrace
     * segment is closing here (drainable). DPOR drains it and logs the
     * decision; PCT does nothing. `kind` is the event kind the decision
     * will record; `fromGrid` tells grid polls from op boundaries. */
    protected open func onDecisionEnter(me: Int64, kind: PctEventKind, fromGrid: Bool): Unit {}

    /** A synchronizing event the coordinator mediates for `me`: the key
     * (an atomic, a mutex/semaphore, a condition, a future) and how the
     * segment touched it (PctSyncNoteKind). Called under the engine lock,
     * BEFORE the decision the event ends in; DPOR attaches the note to
     * `me`'s closing segment, PCT does nothing. Routes through the
     * overridable `onSyncKey` (`internal` members cannot be `open`). */
    internal func noteSync(me: Int64, key: Object, kind: PctSyncNoteKind): Unit {
        onSyncKey(me, key, kind)
    }

    protected open func onSyncKey(me: Int64, key: Object, kind: PctSyncNoteKind): Unit {}

    /** A child actor registered (slot claimed, gated at the registration
     * park); `spawner` is the token holder, -1 for the runner's initial
     * actors (no actor's recorded accesses precede them). Called under the
     * engine lock, BEFORE the registration park; DPOR records the spawn
     * happens-before edge (the spawner's in-progress segment into the
     * child's first). */
    internal func childRegistered(child: Int64, spawner: Int64): Unit {
        onChildRegistered(child, spawner)
    }

    protected open func onChildRegistered(child: Int64, spawner: Int64): Unit {}

    protected open func pickInitial(): Int64 {
        return pickNextGated()
    }

    /** An op-boundary (or grid-point) switch decision: PCT preempts only
     * for a strictly higher-priority gated actor, and never once the
     * switch bound is spent (forced transfers and fair-mode yields still
     * move the token, so liveness is unaffected). Replay never calls it. */
    protected open func pickOpBoundary(me: Int64): Int64 {
        if (switchBound >= 0 && voluntarySwitches >= UInt64(switchBound)) {
            return -1
        }
        return pickHigherPriorityGated(me)
    }

    /** A token-release decision (blocking park, unlock/release/notify
     * yield, exit): PCT grants the highest-priority gated actor — the
     * releaser is Gated by now and competes. */
    protected open func pickTransferAny(me: Int64, kind: PctEventKind): Int64 {
        return pickNextGated()
    }

    /** A fair-mode voluntary yield: the longest-gated actor other than me —
     * NOT a priority or slot-order pick, which lets >= 2 waiters spinning
     * on a parked producer starve it by yielding to each other forever:
     * park order reaches the producer first (it gated before their yields). */
    protected open func pickFairYield(me: Int64): Int64 {
        return pickOldestGatedOther(me)
    }

    /** A spawn registration's priority rank. Base default (DPOR): append at
     * the bottom priority; PctScheduler overrides it with its seeded draw
     * in [1, max+1]. applySpawnRank performs the insertion. */
    protected open func drawSpawnRank(slot: Int64): Int64 {
        return table.maxPriorityOtherThan(slot) + 1
    }

    /** Deadlock recovery pick (external revival; unsound schedules). */
    protected open func pickRevival(): Int64 {
        return pickNextGated()
    }

    /** The drain pick (drainActors' stranded-token push): a pure function
     * of the table, never logged (record and replay must agree without an
     * event). Routes through `pickDrain`, like noteSync. */
    internal func drainPick(): Int64 {
        return pickDrain()
    }

    protected open func pickDrain(): Int64 {
        return pickNextGated()
    }

    // --- Decision accounting ---

    internal func bumpTotalPolls(): Unit {
        totalPolls += 1u64
    }

    /** One more grid dispatch reached (a --cj-pct binary's fine grid). */
    internal func noteGridPoint(): Unit {
        gridPoints += 1u64
    }

    internal func totalPollCount(): UInt64 {
        return totalPolls
    }

    internal func gridPointCount(): UInt64 {
        return gridPoints
    }

    internal func starvationSwitchCount(): UInt64 {
        return starvationSwitches
    }

    // --- Starvation recovery (fair mode) ---

    /** Is this iteration in fair mode (grid points are yields)? */
    internal func isFairMode(): Bool {
        return fairMode
    }

    /** Obstruction detected at the recovery point (ThrowObstruction): the
     * scheduler is about to throw. Default: nothing. DPOR records the
     * decision that triggered the streak (where a rescue branch grants
     * instead) and the gated rescue candidates, so its driver can push
     * peer-grant children modeling wall-resolved completions that neither
     * the throw nor the race machinery can reach. */
    protected open func onObstructionDetected(me: Int64, gatedPeers: Array<Int64>): Unit {}

    /** A fast-mode grid continue by the holder (no token transfer): count
     * the run; at the threshold with a gated peer to rescue, YieldFairly
     * switches the iteration to fair scheduling (the caller yields) or
     * ThrowObstruction returns the exception the caller throws AFTER
     * leaving the engine region. The throw branch resets the streak (no
     * transfer does it), else every later operation would throw after a
     * single check instead of one full bounded wait. */
    internal func noteGridContinue(me: Int64): GridWallVerdict {
        starvationPolls += 1u64
        if (starvationPolls >= starvationThreshold) {
            if (!table.hasGatedPeer(me)) {
                return RunOn
            }
            if (obstructionPolicy == ThrowObstruction) {
                // No transfer, no event: the throw is a deterministic
                // function of streak + gate state, so replay re-derives it.
                let polls = starvationPolls
                starvationPolls = 0u64
                onObstructionDetected(me, table.gatedPeersOf(me))
                println("[PCT] actor ${me}: ${starvationThreshold} consecutive grid checks " +
                    "without an operation boundary; obstruction detected — throwing " +
                    "ObstructionDetectedException (the operation waits for a frozen peer " +
                    "the guide never runs; it gives up after the bounded wait instead of " +
                    "fair-yielding)")
                return Obstruct(ObstructionDetectedException(
                    actorId: me, polls: polls, threshold: starvationThreshold))
            }
            fairMode = true
            starvationSwitches += 1u64
            println("[PCT] actor ${me}: ${starvationThreshold} consecutive grid checks " +
                "without an operation boundary; switching to fair scheduling " +
                "(the operation likely waits for a frozen peer — obstruction freedom " +
                "violated, e.g. a spin on an in-flight producer)")
            return YieldNow
        }
        return RunOn
    }

    /** A token transfer or a deadlock record ends the grid-poll run. */
    internal func resetStarvation(): Unit {
        starvationPolls = 0u64
    }

    // --- Replay helpers ---

    // A clean replay consumes recorded events; once diverged (or in record
    // mode) every decision runs fresh and its outcome is logged.
    protected func inCleanReplay(): Bool {
        return log.isReplayMode() && !log.isDiverged()
    }

    protected func isFreshDecision(): Bool {
        return !log.isReplayMode() || log.isDiverged()
    }

    protected func diverge(): Unit {
        log.markDiverged()
    }

    // Validate a replayed grant against the live gated set. Most decisions
    // never record to = -1 (a recorded -1 there is a divergence); park/exit
    // legitimately record it (the token stranded), hence `minusOneOk`.
    protected func validatedGrant(to: Int64, minusOneOk!: Bool): Int64 {
        if (to != -1 || !minusOneOk) {
            if (!table.isGated(to)) {
                diverge()
                return -1
            }
        }
        return to
    }

    // --- Transfer decisions (the coordinator's request API) ---
    // All replay logic lives here (strict/lenient matching, grant
    // validation, the divergence flag, event recording); the coordinator
    // executes the returned decision blind to its source (loaded replay,
    // policy pick or DPOR guide).

    /** The iteration's first grant (releaseFirst): the token starts
     * stranded. -1 = nobody is gated yet (nothing logged). Strict replay
     * match on the initial `Switch(from = -1)`. */
    internal func initialSwitch(): Int64 {
        onDecisionEnter(Int64(-1), Switch, false)
        var to: Int64 = -1
        if (inCleanReplay()) {
            if (let Some(ev) <- log.tryConsume(Switch, from: Some(Int64(-1)))) {
                to = validatedGrant(Int64(ev.to), minusOneOk: false)
            } else {
                diverge()
            }
        }
        if (isFreshDecision()) {
            to = pickInitial()
        }
        if (to >= 0) {
            log.logEvent(Switch, -1, to, 0)
        }
        return to
    }

    /** An op-boundary or grid-point switch decision (the coordinator's
     * poll): may move the token to another gated actor; -1 = the holder
     * keeps running. Lenient replay match keyed on the decision counter (a
     * non-matching peeked event is a later decision's); a diverged replay
     * keeps the holder running (no fresh pick; the schedule is flagged at
     * the end). */
    internal func opBoundarySwitch(me: Int64, fromGrid!: Bool = false): Int64 {
        onDecisionEnter(me, Switch, fromGrid)
        onDecisionPoint(me)
        var to: Int64 = -1
        if (log.isReplayMode()) {
            if (!log.isDiverged()) {
                if (let Some(ev) <- log.tryConsume(Switch, from: Some(me), step: Some(table.pollCountOf(me)))) {
                    to = validatedGrant(Int64(ev.to), minusOneOk: false)
                }
            }
        } else {
            to = pickOpBoundary(me)
        }
        if (to >= 0) {
            voluntarySwitches += 1u64
            log.logEvent(Switch, me, to, table.pollCountOf(me))
        }
        return to
    }

    /** A fair-mode voluntary yield (yieldToken): the holder parks and the
     * token moves to another gated actor; -1 = nobody yieldable (the caller
     * keeps running, nothing logged). Lenient and decision-counter-keyed
     * like opBoundarySwitch. */
    internal func fairYield(me: Int64): Int64 {
        onDecisionEnter(me, FairYield, false)
        resetStarvation()
        var to: Int64 = -1
        if (inCleanReplay()) {
            if (let Some(ev) <- log.tryConsume(FairYield, from: Some(me), step: Some(table.pollCountOf(me)))) {
                to = validatedGrant(Int64(ev.to), minusOneOk: false)
            }
        }
        if (isFreshDecision()) {
            to = pickFairYield(me)
        }
        if (to >= 0) {
            log.logEvent(FairYield, me, to, table.pollCountOf(me))
        }
        return to
    }

    /** A blocking park transfer (the coordinator's Block/Wait decisions):
     * the token moves to ANY gated actor; at the quiescence this park
     * creates the earliest live virtual timer fires and its waiter is
     * granted instead; otherwise the token strands (the Deadlock marker is
     * recorded; recovery is a later external wake). Strict replay match
     * that also accepts a recorded Deadlock. */
    internal func blockingTransfer(me: Int64, kind: PctEventKind): PctTransfer {
        onDecisionEnter(me, kind, false)
        onDecisionPoint(me)
        var to: Int64 = -1
        if (inCleanReplay()) {
            // A recorded fire at this strand point: its Timer event sits at
            // the cursor just before this park's event — the flip must
            // precede the validation of the event's grant target as Gated.
            if (log.peekIsTimer()) {
                if (fireTimer() < 0) {
                    diverge() // the code's timeouts diverged from the record
                }
            }
            if (let Some(ev) <- log.tryConsume(kind, altKind: Some(Deadlock), from: Some(me))) {
                if (ev.kind == Deadlock) {
                    () // replay the deadlock: no transfer, the strand tail re-records it
                } else {
                    to = validatedGrant(Int64(ev.to), minusOneOk: true)
                }
            } else {
                diverge()
            }
        }
        if (isFreshDecision()) {
            to = pickTransferAny(me, kind) // blocking releases the token to ANYONE gated
            if (to < 0) {
                to = fireTimer() // quiescence: the earliest live virtual timer fires
            }
        }
        if (to >= 0) {
            log.logEvent(kind, me, to, table.pollCountOf(me))
            return Grant(to)
        }
        resetStarvation()
        log.logEvent(Deadlock, me, -1, table.pollCountOf(me))
        return Strand(true)
    }

    /** An unlock/release/notify yield: the gated releaser competes with
     * the flipped waiters for the token; the grant may be `me`. Silent when
     * the fresh pick finds nobody (unreachable: the flipped waiters are
     * gated). Strict replay match — a silent unlock never reaches a
     * decision, so a faithful replay cannot diverge here. */
    internal func unlockTransfer(me: Int64, kind: PctEventKind): PctTransfer {
        onDecisionEnter(me, kind, false)
        onDecisionPoint(me)
        var to: Int64 = -1
        if (inCleanReplay()) {
            if (let Some(ev) <- log.tryConsume(kind, from: Some(me))) {
                to = validatedGrant(Int64(ev.to), minusOneOk: false)
            } else {
                diverge()
            }
        }
        if (isFreshDecision()) {
            to = pickTransferAny(me, kind) // the releaser (now Gated) competes with the flipped waiters
            if (to < 0) {
                // Unreachable in practice; the fire keeps the protocol total.
                to = fireTimer()
            }
        }
        if (to < 0) {
            return Silent
        }
        log.logEvent(kind, me, to, table.pollCountOf(me))
        return Grant(to)
    }

    /** An actor's exit transfer (the shared Done/childExit tail): the token
     * moves to any gated actor, or the exit strands: the `exitKind` event
     * with to = -1 is recorded, plus a Deadlock iff actors remained
     * blocked/waiting (the flag on Strand). Strict replay match: the kind
     * must equal `exitKind` (the joiner flip is deterministic), to = -1 is
     * legitimate, and a trailing recorded Deadlock is consumed leniently
     * to keep the cursor aligned. */
    internal func exitTransfer(me: Int64, exitKind: PctEventKind): PctTransfer {
        onDecisionEnter(me, exitKind, false)
        onDecisionPoint(me)
        var to: Int64 = -1
        if (inCleanReplay()) {
            // A recorded fire at this strand point (see blockingTransfer).
            if (log.peekIsTimer() && fireTimer() < 0) {
                diverge()
            }
            if (let Some(ev) <- log.tryConsume(Done, altKind: Some(Complete), from: Some(me))) {
                if (ev.kind != exitKind) {
                    diverge()
                } else {
                    to = validatedGrant(Int64(ev.to), minusOneOk: true)
                }
                // Only a faithful strand consumes the trailing Deadlock: the
                // kind mismatch or a failed grant validation diverges first.
                if (to == -1 && !log.isDiverged()) {
                    let _ = log.tryConsume(Deadlock, from: Some(me))
                }
            } else {
                diverge()
            }
        }
        if (isFreshDecision()) {
            to = pickTransferAny(me, exitKind)
            if (to < 0) {
                // Quiescence at an exit: only a fireless quiescence strands.
                to = fireTimer()
            }
        }
        if (to >= 0) {
            log.logEvent(exitKind, me, to, table.pollCountOf(me))
            return Grant(to)
        }
        log.logEvent(exitKind, me, -1, table.pollCountOf(me))
        if (table.anyWaitingOrBlocked()) {
            log.logEvent(Deadlock, me, -1, table.pollCountOf(me))
            return Strand(true)
        }
        return Strand(false)
    }

    /** Phase 1 of a spawn registration (childEnter): the slot the child
     * binds, plus the rank recorded in its Spawn event in a faithful
     * replay (re-recorded verbatim, so the replay's schedule equals the
     * loaded one; a missing event diverges: a fresh slot, rank -1). */
    internal func spawnDecision(): PctSpawnDecision {
        if (inCleanReplay()) {
            if (let Some(ev) <- log.tryConsume(Spawn)) {
                log.logEvent(Spawn, Int64(ev.from), Int64(ev.to), ev.step)
                return PctSpawnDecision(slot: Int64(ev.to), rank: Int64(ev.step))
            }
            diverge()
        }
        return PctSpawnDecision(slot: table.slotCount(), rank: Int64(-1))
    }

    /** Phase 2 of a spawn registration (the slot is in the table): apply
     * the replayed rank or the policy's draw, which is then logged,
     * attributed to `spawner` (the live token holder). */
    internal func applySpawnRank(d: PctSpawnDecision, spawner: Int64): Unit {
        if (d.rank >= 0) {
            table.insertPriorityAt(d.slot, d.rank)
            return
        }
        let rank = drawSpawnRank(d.slot)
        table.insertPriorityAt(d.slot, rank)
        log.logEvent(Spawn, spawner, d.slot, UInt64(rank))
    }

    /** Deadlock recovery by a timed waiter's own expiry (onSyncExit): the
     * externally-woken actor claims the stranded token. A clean replay
     * diverges here: wall-clock recovery is not replayable. */
    internal func recordResumeClaim(me: Int64): Unit {
        if (inCleanReplay()) {
            diverge() // a Resume-free schedule must not deadlock
        }
        log.logEvent(Resume, me, -1, table.pollCountOf(me))
    }

    /** Deadlock recovery by an external releaser (medRelease's non-actor
     * path): pick a gated actor, hand it the stranded token, and record
     * the Resume. Returns the revived actor, or -1 when nobody is gated. */
    internal func externalRevival(): Int64 {
        let to = pickRevival()
        if (to >= 0) {
            log.logEvent(Resume, to, -1, table.pollCountOf(to))
        }
        return to
    }

    /** A proven wait-for cycle (the cycle abort): record the Deadlock
     * marker. Deadlocked schedules are rejected at replay load. */
    internal func recordProvenDeadlock(me: Int64): Unit {
        log.logEvent(Deadlock, me, -1, table.pollCountOf(me))
        resetStarvation()
    }

    /** Arm a virtual timer for a finite wait: the caller is parked Waiting
     * on `key`; `nanos` is the budget in logical nanoseconds (Int64.Max =
     * untimed, never armed). The deadline is fixed at the wait's entry; a
     * barging re-wait never re-arms, so it cannot extend. */
    internal func armTimer(me: Int64, key: Object, nanos: Int64): Unit {
        if (nanos == Int64.Max) {
            return
        }
        clock.arm(me, key, nanos)
    }

    /** The armed-timer list's high-water mark for this window (a diagnostic
     * in the recorded schedule). LOCK HELD, like every clock access. */
    internal func timersHighWater(): Int64 {
        return clock.armedHighWater()
    }

    /** The quiescence fire decision, consulted by the strand paths before
     * stranding: advance the clock to the earliest live timer (ties by
     * lowest slot), flip its waiter Waiting -> Gated (wait key and edge
     * dropped), mark it timer-fired, record the `Timer` event, and return
     * it as a direct grant target. A clean replay consumes its recorded
     * counterpart first (the pick is deterministic, so a faithful replay
     * finds the same entry); a mismatch diverges and the fire proceeds
     * fresh. -1 when no live timer exists. No RNG draws. LOCK HELD. */
    internal func fireTimer(): Int64 {
        let e = clock.earliestValid(table) ?? return -1
        if (inCleanReplay()) {
            if (log.tryConsume(Timer, from: Some(e.actor)).isNone()) {
                diverge()
            }
        }
        clock.take(e)
        clock.advanceTo(e.deadline)
        table.markGated(e.actor) // Waiting -> Gated; the grant below marks Running
        table.setTimerFired(e.actor, true)
        log.logEvent(Timer, e.actor, -1, UInt64(e.deadline))
        return e.actor
    }

    /**
     * Load a recorded schedule for replay (see PctScheduleLog). Returns
     * 0 on success, -1 empty, -2 containing Resume events, -3 marked
     * deadlocked, -4 marked diverged, -5 an actor-count mismatch with
     * `expectedActorCount`, -6 an event slot outside the scenario's
     * actor table. Call before spawning any thread.
     */
    internal func loadReplay(schedule: PCTSchedule, expectedActorCount: Int64): Int32 {
        return log.loadForReplay(schedule, expectedActorCount)
    }

    /** The reported schedule's events (for the coordinator's buildSchedule). */
    internal func scheduleEventsSnapshot(): Array<PctEvent> {
        return log.eventsSnapshot()
    }

    /** The reported schedule's divergence flag (for buildSchedule). */
    internal func scheduleDiverged(): Bool {
        return log.isDiverged()
    }

    // --- Grant picks (pure functions of the table; hook building blocks) ---

    /** Highest-priority `Gated` actor (block/done/release picks). */
    protected func pickNextGated(): Int64 {
        var best: Int64 = -1
        var bestPrio: Int64 = Int64.Max // cjlint-ignore !G.VAR.02 the variable threads state across loop/algorithm iterations (accumulator or framework context); narrowing its scope would change semantics
        var i: Int64 = 0
        while (i < table.slotCount()) {
            if (table.isGated(i)) {
                if (table.priorityOf(i) < bestPrio) {
                    bestPrio = table.priorityOf(i)
                    best = i
                }
            }
            i++
        }
        return best
    }

    /** ... iff strictly higher priority than `me` (op-boundary picks). */
    protected func pickHigherPriorityGated(me: Int64): Int64 {
        let myPrio = table.priorityOf(me)
        var best: Int64 = -1
        var bestPrio: Int64 = myPrio // cjlint-ignore !G.VAR.02 the variable threads state across loop/algorithm iterations (accumulator or framework context); narrowing its scope would change semantics
        var i: Int64 = 0
        while (i < table.slotCount()) {
            if (i != me && table.isGated(i)) {
                if (table.priorityOf(i) < bestPrio) {
                    bestPrio = table.priorityOf(i)
                    best = i
                }
            }
            i++
        }
        return best
    }

    /** Longest-gated `Gated` actor other than `me`, by the park stamp of
     * PctActorTable.gateSeqOf (fair-mode yields). */
    protected func pickOldestGatedOther(me: Int64): Int64 {
        var best: Int64 = -1
        var bestSeq: UInt64 = UInt64.Max // cjlint-ignore !G.VAR.02 the variable threads state across loop/algorithm iterations (accumulator or framework context); narrowing its scope would change semantics
        var i: Int64 = 0
        while (i < table.slotCount()) {
            if (i != me && table.isGated(i)) {
                if (table.gateSeqOf(i) < bestSeq) {
                    bestSeq = table.gateSeqOf(i)
                    best = i
                }
            }
            i++
        }
        return best
    }
}
