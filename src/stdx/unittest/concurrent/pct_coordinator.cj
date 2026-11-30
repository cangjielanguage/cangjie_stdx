/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.unittest.concurrent

import std.collection.ArrayList
import std.random.Random
import std.sync.Monitor

/**
 * The Cangjie-side PCT coordinator: the token protocol engine of one PCT
 * iteration (every park, wake and token transfer) plus the iteration lifecycle
 * (activation, registration, the window drain, the schedule snapshot) — the one
 * class external callers talk to. It composes PctActorTable (per-actor slots),
 * PctScheduler (the policy and its schedule log, driven through the PctTransfer
 * API — the log, the replay cursor and the divergence flag stay
 * scheduler-internal), PctWaitForGraph (cycle detection), PctSpawnRegistrar
 * (spawn registration) and the ABI entries of pct_dispatch.cj.
 *
 * LOCKING: every method runs inside ONE engine region owned by its caller's
 * route (pctRoute in pct_dispatch.cj; the primitive in pct_engine_lock.cj).
 * Bodies are assume-locked code (the *Locked naming) and never manage the lock:
 * blocking waits go through drain sections (pctWithTemporarilyUnlocked, owned
 * by PctGate.park and the two monitor waits — a park under the lock would
 * deadlock the grantee), so a route's region survives a body's parks and nested
 * bodies are plain nested calls. Wakes run under the lock (a gate open is a
 * non-blocking notify; the gate monitors are leaves): the woken thread merely
 * contends until the waking region ends. Not routed: buildSchedule (its throws
 * ARE the surfacing), awaitRegisteredActors and onSpawnSiteAfter (the
 * registrar's waits need the engine lock free for the registering child's
 * route), and activate/loadReplay (called before the reference install).
 *
 * EXCEPTIONS: the route's catch delegates to handleException. Engine-control
 * aborts and wrapped user-closure failures (PctUserClosureError) rethrow to
 * unwind user code; anything else is recorded as the iteration's protocol
 * failure and the route returns None (the caller applies its degraded value).
 *
 * DISPATCH: all decision points are dispatch calls through the package-level
 * active-iteration reference — compiler-emitted in `--cj-pct`-compiled code, or
 * made by the precompiled stdx.unittest.sync wrappers (`pctGridDispatchRw`
 * after every atomic operation; `pctSyncEnter`/`pctSyncExit` around the
 * deliberately unmediated parks only — timed condition/monitor and MCM waits,
 * whose expiry or wake is external by design; contended acquires are mediated
 * instead; the runner-driven op boundaries, pollSelf). This class filters and
 * dedups by its own state: thread-id -> actor (the table, recorded at
 * child-entry registration); a sync enter only for the token holder (the
 * transfer is the dedup: a re-entrant dispatch meets a non-`Running` actor and
 * is absorbed); a sync exit only for `Blocked` actors; `Finished` absorbs
 * expected. Anything else increments `protocolViolations`, which must stay zero
 * (buildSchedule fails loudly otherwise). The framework's own synchronization
 * is plain std.sync: this package is precompiled WITHOUT `--cj-pct`, so
 * inserted dispatch calls exist only in user-binary code and can never re-enter
 * the coordinator through framework-internal parks (the compilation boundary).
 *
 * Decision sites (all serialized by the engine lock): `poll`,
 * `handleBlockEventLocked`, `handleParkEventLocked`, `medAcquire`/`medRelease`,
 * `medCondWait`, `onSyncExit`, `childExit`, `releaseFirst`.
 *
 * Deadlock finality: every park runs a wait-for cycle check first; a closed
 * cycle is a proven deadlock, and abortIterationLocked unwinds every actor. A
 * cycle-free deadlock (a starved semaphore, an unnotified condition) keeps the
 * recoverable park + `Deadlock` + `Resume` behavior: an external thread may
 * still act, so it cannot be proven final.
 */
/**
 * The cycle abort's exception, thrown by every coordinator entry once a
 * wait-for cycle has been detected (and by the detecting park). It unwinds the
 * actor's user code through its child entry, and `Future.execute` contains it
 * into the actor's future, so the runner's drain completes instead of hanging.
 * Internal on purpose: user code must not catch it.
 */
internal class PctDeadlockError <: Exception {
    internal init(message: String) {
        super(message)
    }
}

/**
 * Thrown by the future-wait mediation gate (currently unreachable — the
 * compiler emits no future-wait gate) when a registered actor joins a future
 * owned outside the scenario (an uninstrumented spawn, a stray thread, any
 * completion source the coordinator cannot see): no flip source exists, so the
 * join could never be mediated. The wait is rejected and the failure recorded
 * as the iteration's protocol failure (surfaced by buildSchedule even if user
 * code catches the throw). Internal on purpose.
 */
internal class PctExternalWaitError <: Exception {
    internal init(message: String) {
        super(message)
    }
}

/**
 * Wraps a user closure's own failure (an acquire probe, a condition wait's
 * inner lock release) inside an engine region. Thrown by the closure brackets
 * (medAcquire's probe, medCondWait's release) so nested regions rethrow it
 * verbatim past the protocol-failure record (a region cannot know whether it is
 * the outermost), and unwrapped to the original at the route (pctRoute,
 * pct_dispatch.cj): the operation must see its own exception, not a framework
 * failure. Internal; user code never sees it.
 */
internal class PctUserClosureError <: Exception {
    internal let inner: Exception

    internal init(inner: Exception) {
        super("${inner}")
        this.inner = inner
    }
}

internal class PctCoordinator {
    // One iteration's configuration, echoed in the schedule report.
    private let seed: UInt64
    private let actorCount: Int64
    private let pcpBudget0: Int64

    // Protocol state (under the engine lock, pct_engine_lock.cj): the per-actor
    // slots, grown at registration (see pct_actor_table.cj).
    private let table = PctActorTable()
    // The cycle abort's wait-for graph: detection only (pct_wait_graph.cj); the
    // abort action stays below. Holder side: the holds tracked by
    // medAcquire/medRelease/medCondWait; waiter side: each actor's wait key +
    // edge kind.
    private let graph = PctWaitForGraph(table: table)
    private var holder: Int64 = -1
    private var deadlocked: Bool = false

    // The scheduling policy: PctScheduler (PCT's seeded decision stream) or the
    // factory-injected policy (DPOR's guide-driven scheduler) — a pure function
    // of the actor table plus its own state, no parks or wakes; driven under
    // `lock`, which keeps the not-thread-safe RNG safe.
    private let sched: PctBaseScheduler

    // Registration coordination for dynamic actors (expectation, bounded waits,
    // actor count) — see the Dynamic actors section at childEnter.
    private let registrar = PctSpawnRegistrar()
    // Set by a wait-for cycle abort: every actor-side entry then throws
    // PctDeadlockError, exits complete silently, and the runner fails the
    // iteration with the recorded schedule instead of draining forever.
    private var aborted: Bool = false
    // The actor path of the detected cycle (reported on the schedule).
    private var deadlockCycle: ?Array<Int64> = None
    // Window-close drain: every Finished transition signals it; the draining
    // thread waits on it between token pushes until every slot is Finished.
    private let drainMonitor = Monitor()

    // A dispatch failure recorded by the route (handleException) — neither an
    // engine-control abort nor a wrapped user-closure failure. Handlers never
    // throw into user frames: the caller gets None and degrades.
    private var protocolFailure: ?Exception = None
    // Dispatch calls absorbed in an unexpected protocol state (a live
    // non-holder reaching a dispatch, an exit without its Blocked enter, an
    // absorb-marker exit while not Running). Impossible while the token
    // protocol and the compilation boundary hold: the count must stay zero.
    private var protocolViolations: Int64 = 0

    /**
     * The engine's exception policy for one region failure, called by the
     * dispatch route's catch (pctRoute in pct_dispatch.cj). Engine-control
     * aborts (the wait-for cycle abort, the external-wait rejection, the DPOR
     * obstruction recovery) rethrow — they must unwind user code to the actor
     * boundary; a wrapped user-closure failure never reaches here (the route
     * unwraps the PctUserClosureError marker first). Everything else is
     * recorded into `protocolFailure` under the engine lock (a fresh region:
     * routes are entered only from outside, so the failed region has released)
     * and surfaced by buildSchedule. The route returns None and the caller
     * applies its degraded value — except childEnter's registration, which
     * rethrows through recordedFailure.
     */
    internal func handleException(e: Exception): Unit {
        if (e is PctDeadlockError || e is ObstructionDetectedException || e is PctExternalWaitError) {
            throw e // the engine-control abort must unwind user code
        }
        pctOnLocked { => protocolFailure = e }
    }

    /**
     * The recorded protocol failure, read under the engine lock.
     */
    internal func recordedFailure(): ?Exception {
        return pctOnLocked { => protocolFailure }
    }

    /**
     * Whether `tid` is bound to a registered actor — the dispatch route's
     * lock-free absorb filter (pctActiveCoordForActor). Safe without the engine
     * lock only for the CALLING thread's own tid (its registration is ordered
     * ahead of its own dispatches; see PctActorTable's
     * single-writer/program-order note); cross-thread or state-dependent
     * queries must run inside an engine region.
     */
    internal func isActorTid(tid: Int64): Bool {
        return table.tidToActor(tid).isSome()
    }

    /**
     * Test support only (same-module tests — see stdx.concurrent_test_util and
     * pctInjectProtocolFailureForTest): run one locked region that throws, so
     * tests can assert the route records the failure, releases the lock, and
     * buildSchedule fails loudly.
     */
    internal func debugInjectProtocolFailure(message: String): Unit {
        throw Exception(message)
    }

    internal init(seed!: UInt64, actorCount!: Int64, pcpBudget!: Int64, pcpFireProb!: Float64,
        starvationThreshold!: UInt64 = 10_000u64,
        switchBound!: Int64 = -1,
        schedulerFactory!: ?(PctActorTable) -> PctBaseScheduler = None) { // cjlint-ignore !G.FUN.01 config-carrier signature: the named parameters are the structured configuration/context of this framework step; bundling them into a struct would only move the count
        this.seed = seed
        this.actorCount = actorCount
        this.pcpBudget0 = pcpBudget
        sched = if (let Some(factory) <- schedulerFactory) {
            factory(table)
        } else {
            PctScheduler(seed: seed, pcpBudget: pcpBudget, pcpFireProb: pcpFireProb,
                starvationThreshold: starvationThreshold, switchBound: switchBound, table: table)
        }
        // Actors register dynamically and draw their rank there (in the Spawn
        // event), so slots grow at registration and the RNG stream is
        // per-registration; actorCount is only the reported initial count.
    }

    /**
     * The scheduling policy this coordinator runs, read-only for the window's
     * driver. The reference is final, so it may be fetched before the window
     * (the DPOR driver narrows it first — see runDporWindowSingle); the
     * scheduler's run data is engine-lock guarded: read it only after the
     * window, on the driver thread.
     */
    internal func builtScheduler(): PctBaseScheduler {
        sched
    }

    /**
     * Load a recorded schedule for replay; call before spawning any thread.
     * Returns 0 on success, -1 for an empty schedule, -2 for one containing
     * Resume events (deadlock recovery depends on external wake timing and is
     * not replayable), -3 for one marked deadlocked (a cycle abort unwound the
     * actors mid-flight; the trailing decisions never happened).
     */
    internal func loadReplay(schedule: PCTSchedule): Int32 {
        return sched.loadReplay(schedule, actorCount)
    }

    /**
     * Activate PCT for this coordinator. Returns 0 on success, -1 if the binary
     * was not compiled with --cj-pct (blocking inside actor operations would be
     * invisible to the scheduler), -3 if a previous iteration is still active.
     * The -3 check is advisory only: a concurrent scenario run can slip between
     * this check and the window's install step. The authoritative guard is
     * `pctInstallCurrentIteration` (pct_dispatch.cj); the loser fails its
     * install loudly instead of overwriting the active-window reference (whose
     * dispatches would be tid-filtered into absorption — a near-empty "passing"
     * run).
     */
    internal func activate(): Int32 {
        if (!pctInstrumentedBinary) {
            return -1
        }
        if (pctActiveCoord.isSome()) {
            return -3
        }
        return 0
    }

    /**
     * The spawn authority check for the spawn-site brackets: user-code spawns
     * come from the token holder — the only thread running user code inside the
     * window; anything else is a stray thread (a pre-window spawn still
     * running) whose spawns stay unmanaged. LOCK-FREE (the table's tid map is
     * single-writer/program-order readable).
     */
    private func isSpawnAuthority(tid: Int64): Bool {
        return table.tidToActor(tid) == Some(holder)
    }

    /** Main thread: give the token to the highest-priority actor and wake
     *  it. LOCK HELD (the window's route). */
    internal func releaseFirst(): Unit {
        let pick = sched.initialSwitch()
        if (pick >= 0) {
            transferLocked(pick)
            wake(pick) // under the engine lock: a gate open is a non-blocking notify (the woken thread contends until the route's region ends)
        }
    }

    /**
     * Actor operation boundary (the runner's operation loop): a PCT decision
     * point that may switch the token away and park the caller until it is
     * granted again. The caller must be the token holder; a non-holder poll is
     * a protocol violation — recorded by the route, never thrown into the op
     * loop (that would misread an engine failure as the op's result).
     */
    internal func poll(me: Int64, fromGrid!: Bool = false): Unit {
        throwIfAbortedLocked() // cycle abort: unwind at the op boundary
        if (holder != me) {
            throw Exception("PCT protocol violation: op boundary polled by non-holder actor ${me}")
        }
        // Deterministic replay key: holder execution is serialized by the
        // token protocol, so per-actor decision counts are schedule-stable.
        table.bumpPoll(me)
        sched.bumpTotalPolls()
        var to: Int64 = -1
        if (fromGrid && sched.isFairMode()) {
            // Fair scheduling: the grid point is a voluntary yield (budget-
            // free, like blocking; see the scheduler's starvation note).
            to = fairYieldLocked(me) // gates me; -1 = nobody to yield to
        } else {
            to = sched.opBoundarySwitch(me, fromGrid: fromGrid)
            if (to >= 0) {
                table.markGated(me)
                transferLocked(to)
            } else if (fromGrid) {
            // Fast-mode grid continue: the holder keeps the token and runs on,
            // unless the streak trips the obstruction policy (see below).
                to = applyGridContinuePolicyLocked(me) // gates me on a yield
            }
        }
        if (to >= 0) {
            wake(to)
            table.park(me) // switch-out / fair-yield park until the token returns (the park owns its drain)
            // Re-granted: holder == me again; the park's drain restored the
            // hold.
        }
    }

    /**
     * The fast-mode grid-continue policy (LOCK HELD, called from poll): an
     * unbroken run of consecutive grid polls means an operation waits for a
     * frozen peer and would livelock once the switch budget is spent, so the
     * scheduler counts the run (deterministic: replay re-triggers at the same
     * decision) and applies the obstruction policy. Returns -1 when the holder
     * keeps the token, or the grant target when the policy yielded (the caller
     * wakes it and parks outside the lock); or throws the obstruction
     * exception, which unwinds the obstructed operation to its per-op capture
     * (the body's wrapper then releases the lock, so the actor's next
     * coordinator entry cannot deadlock on it).
     */
    private func applyGridContinuePolicyLocked(me: Int64): Int64 {
        match (sched.noteGridContinue(me)) {
            case RunOn => -1
            case YieldNow => fairYieldLocked(me)
            case Obstruct(exc) =>
                throw exc
        }
    }

    /**
     * Fine-grained grid point: `pctGridDispatchRw` (the stdx.unittest.sync
     * atomic wrappers, after every atomic operation in --cj-pct-compiled code)
     * with the atomic's identity (the sync key of the completed operation — the
     * scheduler's dependency bookkeeping; PCT ignores it) and its access class.
     * Non-actor tids are absorbed (the grid fires for every thread in the
     * process), `Finished` absorbs are expected, and a registered non-holder
     * actor is a protocol violation (counted loudly). Otherwise the holder
     * polls — the same decision core as an operation boundary (shared replay
     * key space); in fair mode it is a voluntary yield.
     */
    internal func onGridPointRw(key: Object, write: Bool): Unit {
        // LOCK HELD (the entry's route); the poll below runs in the same
        // region — its park drains and restores the hold.
        let me = table.tidToActor(Thread.currentThread.id) ?? return ()
        if (table.isFinished(me)) {
            return
        }
        throwIfAbortedLocked() // cycle abort: unwind at the grid point
        if (holder != me) {
            protocolViolations++
            return
        }
        sched.noteSync(me, key,
            if (write) { PctSyncNoteKind.AtomicWrite } else { PctSyncNoteKind.AtomicRead })
        sched.noteGridPoint()
        // poll may switch the token away or throw the DPOR obstruction
        // recovery, which must unwind user code (never swallow it here: the
        // spinning poll loop would then run forever).
        poll(me, fromGrid: true)
    }

    // Sync dispatch entry points (the wrappers' pctSyncEnter/pctSyncExit
    // brackets). They may allocate, take the engine lock and log, but MUST NOT
    // throw; failures are recorded and surfaced by buildSchedule.

    /**
     * Sync wrap entry: the calling thread is about to enter a blocking sync
     * intrinsic bracketed by the wrapper package (MCM wait, waitUntil's polling
     * loop, the condition fallback). A real block iff the actor is the current
     * holder; anything else is a protocol violation (impossible; counted
     * loudly). The runtime park that follows happens inside the wrapped call;
     * onSyncExit is the unblock. LOCK HELD (the entry's route).
     */
    internal func onSyncEnter(tid: Int64): Unit {
        let me = table.tidToActor(tid) ?? return () // not a PCT actor (e.g. the main thread's sleep/future polls)
        throwIfAbortedLocked() // cycle abort: unwind before any park
        if (holder != me) {
            absorbEnterLocked(me)
        } else {
            let wakeTarget = handleBlockEventLocked(me)
            if (wakeTarget >= 0) {
                wake(wakeTarget)
            }
        }
    }

    /**
     * Sync wrap exit: the thread's real runtime park inside a wrapper bracket
     * completed. For a `Blocked` actor this is the unblock: it re-gates (parks
     * on its gate in a managed frame below the user's call) or, after deadlock
     * recovery, claims the token and returns without parking. `Finished`
     * absorbs silently (pooled-cjthread reuse); any other state is counted
     * loudly. The future-wait gate has no exit: it is the only touchpoint of a
     * mediated future wait, and external-owner waits are rejected before any
     * park.
     */
    internal func onSyncExit(tid: Int64): Unit {
        let me = table.tidToActor(tid) ?? return ()
        let st = table.stateOf(me)
        if (st == Finished) {
            return
        }
        if (aborted) {
            // cycle abort wave: this park returned without a grant — claim
            // nothing; the caller's next coordinator entry throws.
            return
        }
        if (st != Blocked) {
            protocolViolations++
            return
        }
        if (holder == -1) {
            // Deadlock recovery: claim the token (RESUME), no park.
            sched.recordResumeClaim(me)
            deadlocked = false
            transferLocked(me)
            return // run as holder
        }
        table.markGated(me)
        table.park(me) // re-gate park, in managed frames below the user's call (the park owns its drain)
        // Re-granted: holder == me again (the park's drain restored the hold).
    }

    /**
     * An actor's operation boundary by thread identity, called by the runner's
     * operation loop from inside the actor body (the slot is assigned at
     * child-entry registration, so the caller cannot know it). Unregistered
     * threads (strays) are absorbed; the rest polls its slot.
     */
    internal func pollSelf(): Unit {
        poll(table.tidToActor(Thread.currentThread.id) ?? return ())
    }

    // Mediated mutex/semaphore/condition traffic, called from the
    // stdx.unittest.sync wrappers (precompiled WITHOUT --cj-pct, so they
    // dispatch explicitly). The inner std.sync primitive stays authoritative
    // (the de-risking rule): the wrapper probes with tryLock/tryAcquire first;
    // only a failed probe reaches the coordinator (park and wake).

    /**
     * A contended acquire by an actor: park on the coordinator gate, keyed by
     * the wrapper object, until the releaser's flip and a token grant make the
     * primitive available; then retry the probe. The probe runs inside the
     * engine region after the Waiting registration, which closes the
     * lost-wakeup race with a release landing in between (it either still holds
     * the lock: park, the NEXT release flips us; or has completed: the probe
     * succeeds, no park, no event). `semantics` says how the key's holders
     * block future waiters (see PctAcquireSemantics).
     *
     * False sends the wrapper to its plain bracketed runtime park (non-actor
     * threads, binaries without an active coordinator); a granted waiter whose
     * retry probe fails (a non-actor thread barged in — the mixed-traffic
     * limitation) re-Waits.
     *
     * The probe is user code and may throw (e.g. a semaphore amount out of
     * range): that failure is the actor's own — the registration is undone and
     * the exception re-thrown wrapped in PctUserClosureError.
     */
    internal func medAcquire(key: Object, probe: () -> Bool, semantics: PctAcquireSemantics): Bool { // cjlint-ignore !G.FUN.01 single cohesive algorithm block; splitting it would scatter the invariant across helpers without simplifying any step
        // LOCK HELD (the entry's route); the non-actor absorb filter
        // already ran at the entry (pctMedAcquire).
        let me = table.tidToActor(Thread.currentThread.id) ?? return false // not a PCT actor: the wrapper's fallback applies
        let edgeKind = graph.edgeKindFor(semantics) // cjlint-ignore !G.VAR.02 the variable threads state across loop/algorithm iterations (accumulator or framework context); narrowing its scope would change semantics
        // Every acquire attempt notes the key — uncontended acquires are silent
        // — so two segments touching the same lock are dependent.
        sched.noteSync(me, key, PctSyncNoteKind.Acquire)
        while (true) {
            if (table.isFinished(me)) {
                return false // pooled-cjthread reuse: absorb
            }
            throwIfAbortedLocked() // cycle abort: unwind before any park
            if (holder != me || table.stateOf(me) != Running) {
                // Wrapper code runs only on the token holder; anything
                // else would be a protocol violation (counted loudly).
                protocolViolations++
                return false
            }
            table.markWaiting(me, key, edgeKind)
            var probeOk = false
            try {
                // The probe's own failure: restore the pre-registration state
                // (the actor keeps the token) and re-throw wrapped.
                probeOk = probe()
            } catch (e: Exception) {
                table.markRunning(me)
                throw PctUserClosureError(e)
            }
            if (probeOk) {
                // Available since the wrapper's try-probe: take it, no event.
                table.markRunning(me)
                graph.holderAdd(key, me) // cycle abort: track the hold
                // The success belongs to THIS segment, not an earlier parked
                // one.
                sched.noteSync(me, key, PctSyncNoteKind.Acquire)
                return true
            }
            // A cycle abort throws from here; the unwind releases the lock.
            sched.noteSync(me, key, PctSyncNoteKind.Acquire) // the contended park's key (segment close)
            let wakeTarget = parkDecisionLocked(me)
            if (wakeTarget >= 0) {
                wake(wakeTarget)
            }
            table.park(me) // mediated park: gated until the releaser's flip + a grant (the park owns its drain)
            // Granted: holder == me again (an abort wave instead opens the gate
            // without a grant — the loop top's abort check throws).
        }
        return false // unreachable: the loop exits only via return
    }

    /**
     * A PCT actor's virtual sleep (the compiler reroutes SLEEP to pctSleep,
     * which lands here): arm a virtual timer on a per-sleep private key
     * (nothing but the timer can flip it) and park on the coordinator gate — no
     * wall time; the expiry is the Timer event, a deterministic decision.
     * Virtual time advances only at quiescence, so a sleep never delays
     * runnable peers. Returns true when handled; false when the caller must
     * take the real sleep (a non-actor thread). `nanos` of Int64.Max is a
     * forever sleep: no timer, and the park strands at quiescence.
     */
    internal func medSleep(nanos: Int64): Bool {
        // LOCK HELD (the entry's route); the non-actor absorb filter
        // already ran at the entry (pctSleep).
        let me = table.tidToActor(Thread.currentThread.id) ?? return false // not a PCT actor: the real sleep applies
        if (table.isFinished(me)) {
            return false // pooled-cjthread reuse: absorb
        }
        throwIfAbortedLocked() // cycle abort: unwind before the park
        if (holder != me || table.stateOf(me) != Running) {
            protocolViolations++
            return false
        }
        let key = Object() // per-sleep identity: only its timer can flip it
        sched.armTimer(me, key, nanos)
        let wakeTarget = handleParkEventLocked(me, key) // edge: NoEdge (a sleep waits on nothing)
        if (wakeTarget >= 0) {
            wake(wakeTarget)
        }
        table.park(me) // the virtual sleep park (the park owns its drain)
            // Woken by the timer, or by an abort wave (the check throws).
        throwIfAbortedLocked()
        if (table.timerFiredOf(me)) {
            table.setTimerFired(me, false)
        }
        return true
    }

    /**
     * The future-wait mediation gate — the only coordinator touchpoint of a
     * mediated future wait (it has no exit): carries the future object and the
     * wait's timeout (Int64 nanoseconds; Int64.Max — `Future.get()`). With a
     * live registered child owner the wait is mediated: park on the coordinator
     * gate (a virtual timer for a finite timeout; its expiry is the Timer
     * event) and return the budget the wrapped intrinsic may still consume: 1ns
     * after a fired timer (never 0 — some waitqueue paths special-case zero),
     * the full timeout otherwise (the future is complete by construction — the
     * only flip path is the owner's childExit — so the intrinsic returns
     * without parking). A future with no live registered owner is REJECTED (see
     * PctExternalWaitError). Non-actors and no-scenario callers pass the
     * timeout through unchanged. Retained engine-side entry, currently
     * unreachable. Cycle abort wave: the park returns WITHOUT a grant — pass
     * the full budget and let the intrinsic resolve against the owner's
     * completing future; the next coordinator entry throws.
     */
    internal func futureGate(tid: Int64, f: Object, timeout: Int64): Int64 { // cjlint-ignore !G.FUN.01 single cohesive algorithm block; splitting it would scatter the invariant across helpers without simplifying any step
        // LOCK HELD (the entry's route); the non-actor absorb filter
        // already ran at the entry (pctFutureGate).
        let me = table.tidToActor(tid) ?? return timeout // not a PCT actor (e.g. the main thread's future polls)
        throwIfAbortedLocked() // cycle abort: unwind before any park
        // Ownership first: the actionable diagnostic wins over the token
        // anomaly below (a managed child registers before its spawner).
        if (table.liveChildOwner(f).isNone()) {
            let err = PctExternalWaitError(
                "PCT protocol violation: actor #${me} waited on a future owned outside the scenario " +
                "(uninstrumented spawn or stray thread); joins in a PCT scenario must target " +
                "futures spawned inside the scenario.")
            protocolFailure = err // surfaced by buildSchedule even if user code catches the throw
            throw err
        }
        if (holder != me) {
            absorbEnterLocked(me)
            return timeout
        }
        if (timeout != Int64.Max) {
            // A virtual deadline: the expiry is a decision, not a wall clock.
            sched.armTimer(me, f, timeout)
        }
        sched.noteSync(me, f, PctSyncNoteKind.Acquire) // the joined future's key (DPOR segments)
        let wakeTarget = handleParkEventLocked(me, f, edge: JoinFuture)
        if (wakeTarget >= 0) {
            wake(wakeTarget)
        }
        table.park(me) // mediated park: gated until the owner's flip + a grant (the park owns its drain)
        let firedNow = table.timerFiredOf(me)
        if (firedNow) {
            table.setTimerFired(me, false)
        }
        if (!firedNow) {
            // The join edge's acquire side; a timed-out join notes nothing.
            sched.noteSync(me, f, PctSyncNoteKind.Acquire)
        }
        if (firedNow) {
            return 1
        }
        return timeout
    }

    /**
     * An unlock/release/notify with mediated waiters on `key`, called by the
     * wrappers AFTER the inner operation (so the primitive is genuinely
     * available when the flipped waiters retry); flips up to `maxFlips` waiters
     * (a notify flips a single one). Actor releaser: the yield point of locked
     * decision 1 — waiters and releaser all become Gated, and the pick grants
     * the token (possibly back to the releaser; unlocks without waiters stay
     * silent). Non-actor releaser: flip only, plus a stranded-token grant (the
     * drainActors precedent) so a recorded deadlock can recover —
     * wall-clock-timed, so it logs a Resume event and makes the schedule
     * non-replayable, like a timed-wait expiry.
     */
    internal func medRelease(key: Object, kind: PctEventKind, maxFlips!: Int64 = Int64.Max): Unit {
        // LOCK HELD (the entry's route). The entry deliberately does NOT
        // filter non-actors: a non-actor release is an external event
        // the schedule must observe (the external-release revival).
        let meOpt = table.tidToActor(Thread.currentThread.id)
        if (aborted) {
            // cycle abort: the waiters are unwinding (the wave woke
            // them); no flips, no picks, no revival bookkeeping.
            return
        }
        if (meOpt.isNone()) {
            // Non-actor releaser: forget the key's holders — sound: a forgotten
            // holder only misses cycles, never fakes one.
            graph.holderClear(key)
            let flipped = table.flipWaiting(key, max: maxFlips)
            if (flipped > 0 && holder == -1) {
                let revived = sched.externalRevival()
                if (revived >= 0) {
                    deadlocked = false
                    transferLocked(revived)
                    wake(revived)
                    return
                }
            }
            return
        }
        let me = meOpt.getOrThrow() // cjlint-ignore !G.ERR.03 invariant-guarded extraction: a preceding isNone()/contains() gate (or the ScenarioBuilder contract, see comment) guarantees Some here; None would be a framework bug where throwing is the intended behavior
        if (table.isFinished(me)) {
            return // pooled-cjthread reuse: absorb
        }
        if (holder != me) {
            protocolViolations++ // impossible (only the holder runs); loud
            return
        }
        graph.holderRemove(key, me) // cycle abort: one (counted) hold dropped
        // Every release notes the key: a flipless release is no decision.
        sched.noteSync(me, key, PctSyncNoteKind.Release)
        let to = handleUnlockEventLocked(me, key, kind, maxFlips: maxFlips)
        if (to >= 0 && to != me) {
            wake(to)
            table.park(me) // yield park until the token returns (the park owns its drain)
        }
        // to == me (won its own yield pick) or -1 (no waiters): keep running.
    }

    /**
     * The mediated condition-wait protocol (an actor's
     * `Monitor.wait`/`Condition.wait`, timed or untimed): release the inner
     * lock, park on the coordinator gate keyed by the condition, then Mesa
     * re-acquire — one merged decision. `release` (one lock level: a
     * lock-depth-one protocol) runs in the engine region after the actor
     * checks; the lock's own mediated waiters flip silently (their eligibility
     * IS the release; no Unlock event — the park decision subsumes the
     * handoff); the waiter registers Waiting on `condKey` and parks. A finite
     * `timeout` (virtual time) arms a timer at entry, firing at quiescence (the
     * Timer event), never by wall clock. Notified or timed out alike (Mesa
     * semantics: the wait returns holding the lock either way), the waiter
     * re-acquires the inner lock through medAcquire (`probe`, the owner lock's
     * try operation; a contended re-acquire parks keyed by `lockKey` — the
     * two-stage Mesa re-wait).
     *
     * Returns Some(true) when completed by a notify, Some(false) when timed
     * out, and None when the caller must fall back to the plain bracketed
     * runtime wait (non-actor thread, pooled reuse).
     *
     * `release` and `probe` are user code and may throw (e.g. a condition wait
     * without holding the owner lock): the failure is the actor's own — nothing
     * is mutated before the release runs, and it is re-thrown wrapped.
     */
    internal func medCondWait(condKey: Object, lockKey: Object, release: () -> Unit, probe: () -> Bool, // cjlint-ignore !G.FUN.01 single cohesive algorithm block; splitting it would scatter the invariant across helpers without simplifying any step
        timeout!: Duration = Duration.Max): ?Bool {
        // LOCK HELD (the entry's route); the non-actor absorb filter
        // already ran at the entry (pctCondWait).
        let me = table.tidToActor(Thread.currentThread.id) ?? return None // not a PCT actor: the wrapper's fallback applies
        if (table.isFinished(me)) {
            return None // pooled-cjthread reuse: absorb
        }
        throwIfAbortedLocked() // cycle abort: unwind before any park
        if (holder != me || table.stateOf(me) != Running) {
            // Wrapper code runs only on the token holder; anything
            // else would be a protocol violation (counted loudly).
            protocolViolations++
            return None
        }
        try {
            release()
        } catch (e: Exception) {
            throw PctUserClosureError(e)
        }
        graph.holderRemove(lockKey, me) // cycle abort: the one-level hold drop
        table.flipWaiting(lockKey) // silent: the park decision below subsumes this handoff
        sched.armTimer(me, condKey, pctDurationNanos(timeout))
        // The park decision closes a segment touching both keys.
        sched.noteSync(me, condKey, PctSyncNoteKind.Acquire)
        sched.noteSync(me, lockKey, PctSyncNoteKind.Release)
        let wakeTarget = handleParkEventLocked(me, condKey) // edge: NoEdge (a condition wait)
        if (wakeTarget >= 0) {
            wake(wakeTarget)
        }
        table.park(me) // mediated condition park, timer-fired or notified (the park owns its drain)
        // Woken by a notify-side grant, a timer fire, or a cycle abort wave
        // (the re-acquire's entry check throws). Read the fired marker first.
        var timedOut = false
        if (table.timerFiredOf(me)) {
            table.setTimerFired(me, false)
            timedOut = true
        }
        // Mesa re-acquire: a plain nested call in the SAME region.
        let reAcquired = medAcquire(lockKey, probe, PctAcquireSemantics.Exclusive)
        if (!reAcquired) {
            return None
        }
        if (!timedOut) {
            // The notify edge's acquire side (a timed-out wait has none).
            sched.noteSync(me, condKey, PctSyncNoteKind.Acquire)
        }
        return Some(!timedOut)
    }

    // The mediated unlock/release/notify yield decision: flip up to `maxFlips`
    // waiters on `key`, gate the releaser, and let the scheduler pick among all
    // Gated actors (a priority pick, not first-waker). LOCK HELD; returns the
    // grant target (may be `me`) or -1 (a silent unlock).
    private func handleUnlockEventLocked(me: Int64, key: Object, kind: PctEventKind, maxFlips!: Int64 = Int64.Max): Int64 {
        if (table.flipWaiting(key, max: maxFlips) == 0) {
            return -1
        }
        table.markGated(me)
        match (sched.unlockTransfer(me, kind)) {
            case Grant(to) =>
                transferLocked(to)
                return to
            case _ =>
                // Unreachable in practice (the flipped waiters are Gated); keep
                // the protocol total by running on.
                table.markRunning(me)
                return -1
        }
    }

    // Dynamic actors: one entry pair (childEnter/childExit) distinguished by
    // the join identity — None for the runner's initial actors, Some(future)
    // for future-identified children, a retained route with no producer today
    // (the compiler emits no spawn interception; see pct_children.cj).

    /** Spawn-site bracket: record the expectation (retained, no producer). */
    internal func onSpawnSiteBefore(ident: Object, tid: Int64): Unit {
        // A plain engine region (no route — nothing dispatches here yet); an
        // abort rethrows through pctOnLocked's finally. Only the token holder
        // runs the spawn-site machinery; strays are absorbed, unmanaged.
        if (!isSpawnAuthority(tid)) {
            return
        }
        pctOnLocked { =>
            throwIfAbortedLocked() // cycle abort: unwind before spawning
            registrar.setExpectation(ident)
        }
    }

    /** Spawn-site bracket: wait for the registration. Retained, unreachable. */
    internal func onSpawnSiteAfter(tid: Int64): Unit {
        try {
            if (!isSpawnAuthority(tid)) {
                return
            }
            // Registration needs no token, so this cannot deadlock; the bound
            // covers thread-start failures (a protocol failure).
            if (!registrar.awaitRegistration()) {
                pctOnLocked { =>
                    protocolFailure = Exception(
                        "PCT protocol violation: spawned child failed to register within " +
                        "${PctSpawnRegistrar.REGISTRATION_TIMEOUT_MS}ms (thread creation stalled?)")
                }
            }
        } catch (e: Exception) {
            pctOnLocked { => protocolFailure = e }
        }
    }

    /**
     * Child prologue (on the child's thread): register as a dynamic actor and
     * park at the registration gate until the first grant. `ident`, the child's
     * join identity, selects the route:
     *  - Some(future): the future-identified route (retained; no producer
     *    today) — matched against the spawn-site expectation (unmatched strays
     *    absorb and run unmanaged); the future becomes the slot's join identity
     *    for mediated joiners.
     *  - None: the runner's initial actors (only its closures pass None) — no
     *    expectation, unconditional registration, no join identity.
     * Both draw the spawn decision (slot + rank) at registration, and the
     * runner waits for each registration before its next spawn, so the Spawn
     * event stream equals its sequential spawn order (replayable).
     */
    internal func childEnter(ident: ?Object, tid: Int64): Unit {
        // LOCK HELD (the spawn closure's route). A recorded registration
        // failure (the route returns None) is rethrown by the CALLER —
        // runInitialActor, via recordedFailure — so the child never falls
        // through unregistered (the S-08 contract).
        if (let Some(id) <- ident) {
            var matched = false
            if (let Some(pending) <- registrar.expectation() && refEq(pending, id)) {
                matched = true
            }
            if (!matched) {
                return
            }
            // Consume the expectation and release the waiting spawner
            // BEFORE parking: the spawner's wait must never depend on a
            // token grant.
            registrar.clearExpectation()
        }
        // The spawn registration decision: replay binds the recorded slot and
        // rank; a missing Spawn event diverges (recording continues).
        let d = sched.spawnDecision()
        claimSlotLocked(d, tid, ident)
        // The spawn happens-before edge's spawner side (-1 for the runner's
        // initial actors; PCT: no-op).
        sched.childRegistered(d.slot, table.runningSlot())
        // The registration tail: release the spawner in a drained section —
        // notifyRegistered takes spawnMonitor, and the registrar's waits take
        // the engine lock while holding it (spawnMonitor -> engine lock, the
        // documented order, which a notify under the engine lock would invert);
        // then the registration park (token-free, cannot deadlock); then the
        // abort check (an abort wave opens the gate without a grant: the body
        // must never run).
        pctWithTemporarilyUnlocked { =>
            registrar.notifyRegistered()
        }
        table.park(d.slot) // registration park until the first grant
        // Granted: this slot holds the token; the child entry proceeds.
        throwIfAbortedLocked()
    }

    /**
     * The shared registration core (LOCK HELD): grow the table for the slot,
     * clear a pooled-cjthread predecessor's tid, claim and gate the slot, apply
     * the spawn rank, and count the actor.
     */
    private func claimSlotLocked(d: PctSpawnDecision, tid: Int64, ident: ?Object): Unit {
        let slot = d.slot
        table.ensureSlot(slot)
        // Pooled-cjthread reuse: this tid may have belonged to a Finished
        // predecessor; a collision with a live actor is a protocol failure.
        if (table.claimTid(slot, tid) >= 0) {
            protocolFailure = Exception(
                "PCT protocol violation: spawn registration tid collision with a live actor")
        }
        table.markGated(slot)
        table.resetPoll(slot)
        if (let Some(f) <- ident) {
            table.setMyFuture(slot, f)
        }
        sched.applySpawnRank(d, holder)
        registrar.noteRegistered()
    }

    /**
     * Child epilogue (finally, on the child's thread): mark the dynamic actor
     * Finished and transfer the token. Never-registered tids absorb. `ident`
     * selects the route like childEnter's: Some(future) is the
     * future-identified route (retained; no producer today); None is the
     * runner's initial actors, whose futures never escape the runner (so nobody
     * can be mediated-waiting on them): the joiner flip is skipped and the exit
     * logs Done, never Complete (if the API ever exposes them, a join takes the
     * unmediated Deadlock + Resume fallback — non-replayable, but loud).
     *
     * The drain signal is the EXIT CALLER's tail (runInitialActor, after its
     * route), never under the engine lock — see signalDrain; a future producer
     * for the Some route must follow the same shape.
     *
     * Mediated completion (the Some route): Future.execute completed the future
     * BEFORE this finally, so every Waiting joiner is flipped to Gated here,
     * under the lock, BEFORE the Done/Complete pick — one atomic decision; no
     * runtime wake can race the schedule.
     */
    internal func childExit(ident: ?Object, tid: Int64): Unit {
        // LOCK HELD (the spawn closure's route). The drain signal does
        // NOT fire here: the caller (runInitialActor) signals AFTER its
        // route returns — under the engine lock the signal would invert
        // the drainActors handshake (drainMonitor -> engine).
        let me = table.tidToActor(tid) ?? return ()
        if (table.isFinished(me)) {
            return
        }
        // cycle abort: no joiner flip (the wave already woke every waiter).
        var flipped = false
        if (let Some(id) <- ident) {
            if (!aborted) {
                flipped = table.flipWaiting(id) > 0
            }
            // The exit's decision closes a segment keyed by the child's future
            // identity: a Release (the join edge's release side).
            sched.noteSync(me, id, PctSyncNoteKind.Release)
        }
        let to = finishLocked(me, completedWaiters: flipped)
        if (to >= 0) {
            wake(to)
        }
    }

    /**
     * The runner's bounded wait for the initial actor it just spawned — NOT
     * routed: the registrar's waits (spawnMonitor) must run without the engine
     * lock, or the registering child's route could never take it (a 10s stall,
     * then a spurious protocol failure). Token-free, so it cannot deadlock; the
     * bound covers thread-start failures. One wait per spawn keeps registration
     * order (and the recorded Spawn order) equal to the runner's sequential
     * spawn order.
     */
    internal func awaitRegisteredActors(count: Int64): Unit {
        if (!registrar.awaitSpawnCount(count)) {
            pctOnLocked { =>
                protocolFailure = Exception(
                    "PCT protocol violation: initial actor failed to register within " +
                    "${PctSpawnRegistrar.REGISTRATION_TIMEOUT_MS}ms (thread creation stalled?)")
            }
        }
    }

    /**
     * Window-close drain: run every remaining registered actor to completion
     * (any beyond the initial ones — a retained route with no producer today).
     * The draining thread pushes the token to the highest-priority Gated actor
     * whenever it is stranded (holder == -1) and otherwise waits on the drain
     * monitor; the pick is a pure function of the (replayed) priorities, so
     * record and replay agree without logging a drain event. Deadlocks with a
     * cycle never reach the drain (the cycle abort unwinds every actor first);
     * cycle-free ones hang here like the runner's future drain. Call after the
     * initial futures resolved, before buildSchedule.
     */
    internal func drainActors(): Unit {
        // LOCK HELD (the window's route). drainMonitor is held across the
        // engine re-acquisition of the drained wait (drainMonitor -> engine) —
        // safe: the drain signal (childExit's callers, post-route) never takes
        // drainMonitor under the engine.
        drainMonitor.lock()
        while (true) {
            let allDone = table.allFinished()
            var to: Int64 = -1
            if (!allDone && holder == -1 && !aborted) {
                to = sched.drainPick()
                if (to >= 0) {
                    transferLocked(to)
                }
            }
            if (to >= 0) {
                wake(to)
                continue
            }
            if (allDone) {
                break
            }
            // the drain wait runs with the engine lock released
            pctWithTemporarilyUnlocked { =>
                drainMonitor.wait()
            }
        }
        drainMonitor.unlock()
        // A crashed spawn site may leave a stale expectation; clear it.
        registrar.clearExpectation()
    }

    // Private dynamic-actor helpers ("Locked" = the engine lock is held).

    /**
     * Wake the draining thread — only AFTER the caller's route returned, never
     * under the engine lock: drainActors holds drainMonitor across its engine
     * re-acquisition (drainMonitor -> engine), so a signal under the engine
     * would invert the order.
     */
    internal func signalDrain(): Unit {
        drainMonitor.lock()
        drainMonitor.notify()
        drainMonitor.unlock()
    }

    /**
     * Did a wait-for cycle abort this iteration? The runner's authoritative
     * verdict: the op wrappers may swallow PctDeadlockError (execResultOf
     * captures every exception as the op's recorded result), so the flag, not
     * the exception, is the signal. Call after the drain (every actor Finished;
     * no concurrent writer remains).
     */
    internal func isAborted(): Bool {
        // LOCK HELD (the window's route).
        return aborted
    }

    /**
     * Snapshot the recorded schedule (after all actor futures resolved).
     *
     * @throws Exception on a PCT protocol violation: dispatch events were
     * recorded in an unexpected state (instrumented code ran off-token, or
     * an enter/exit bracket mismatched), or a recorded dispatch failure
     * surfaced.
     */
    internal func buildSchedule(): PCTSchedule {
        // A plain engine region (not a route — plain pctOnLocked): the snapshot
        // has no park and no user closure, and its throws are the
        // SURFACING (they must reach the runner, not be recorded).
        return pctOnLocked { =>
            let schedule = PCTSchedule(
                seed: seed,
                actorCount: actorCount,
                pcpBudget: pcpBudget0,
                events: sched.scheduleEventsSnapshot(),
                diverged: sched.scheduleDiverged(),
                deadlocked: deadlocked,
                pollCount: sched.totalPollCount(),
                gridPoints: sched.gridPointCount(),
                starvationSwitches: sched.starvationSwitchCount(),
                spawnedActors: registrar.spawnCount(),
                timersHighWater: sched.timersHighWater(),
                deadlockCycle: deadlockCycle
            )
            // A cycle abort already fails the iteration; the loud protocol
            // guards would only bury the deadlock diagnosis.
            if (!aborted) {
                if (protocolViolations != 0) {
                    // Only the holder executes dispatch-carrying code and every
                    // wrap exit matches its enter, so a non-zero count means an
                    // invariant broke: the schedule cannot be trusted.
                    throw Exception("PCT protocol violation: ${protocolViolations} dispatch event(s) in unexpected state " +
                        "(instrumented code ran off-token, or an enter/exit bracket mismatched).")
                }
                if (let Some(e) <- protocolFailure) {
                    throw Exception("PCT protocol dispatch failure: ${e.message}.")
                }
            }
            return schedule
        }
    }

    // Private protocol helpers. "Locked" = the engine lock is held; wakes run
    // under it (non-blocking gate opens; see the class doc).

    // Mark `me` Finished and transfer the token (the shared tail of done and
    // childExit). LOCK HELD; returns the actor to wake (-1 = nobody).
    // `completedWaiters`: Waiting joiners were flipped to Gated before this
    // call, so the exit logs `Complete` instead of `Done` (a replayed kind
    // mismatch is a real divergence the scheduler detects).
    private func finishLocked(me: Int64, completedWaiters!: Bool = false): Int64 {
        if (aborted) {
            // cycle abort unwind: complete silently — no flip (the wave already
            // woke every waiter), no event, no pick.
            table.markFinished(me)
            return -1
        }
        table.markFinished(me)
        let exitKind = if (completedWaiters) {
            Complete
        } else {
            Done
        }
        match (sched.exitTransfer(me, exitKind)) {
            case Grant(to) =>
                transferLocked(to)
                return to
            case Strand(strandedWithWaiters) =>
                holder = -1
                if (strandedWithWaiters) {
                    deadlocked = true
                }
                return -1
            case Silent =>
                return -1 // unreachable: exits always record a decision
        }
    }

    // Absorb a sync-wrap enter by a non-holder actor: impossible (a non-holder
    // actor is parked); counted loudly. `Finished` is expected.
    private func absorbEnterLocked(me: Int64): Unit {
        if (!table.isFinished(me)) {
            protocolViolations++
        }
    }

    // The holder is about to park inside a sync primitive: the token must move
    // (or the deadlock is recorded). LOCK HELD; returns the wake target.
    private func handleBlockEventLocked(me: Int64): Int64 {
        table.markBlocked(me)
        match (sched.blockingTransfer(me, Block)) {
            case Grant(to) =>
                transferLocked(to)
                return to
            case Strand(_) =>
                // Nobody gated: recovery comes when an external wake (a
                // timed-wait expiry) unblocks an actor; its exit resumes.
                holder = -1
                deadlocked = true
                return -1
            case Silent =>
                return -1 // unreachable: blocks always record a decision
        }
    }

    // The holder is entering a mediated wait (a future join on a live
    // registered child, a condition wait, a virtual sleep): record Waiting with
    // the wait key, then the same token move (or deadlock record) as a block.
    // The caller then parks on its own gate; only a token grant wakes it. LOCK
    // HELD; returns the actor to wake, or -1.
    private func handleParkEventLocked(me: Int64, key: Object,
        edge!: PctWaitEdgeKind = NoEdge): Int64 {
        table.markWaiting(me, key, edge)
        return parkDecisionLocked(me)
    }

    // The mediated-park decision core (state and key already recorded): the
    // wait-for cycle check first — a cycle closed by this park is a proven
    // deadlock: the abort unlocks, waves every parked actor and throws, never
    // returning — then the scheduler's Wait transfer. LOCK HELD.
    private func parkDecisionLocked(me: Int64): Int64 {
        if (!aborted) {
            if (let Some(cycle) <- graph.detectCycle(me)) {
                abortIterationLocked(me, cycle) // unlocks and throws
            }
        }
        match (sched.blockingTransfer(me, Wait)) {
            case Grant(to) =>
                transferLocked(to)
                return to
            case Strand(_) =>
                // Nobody gated: recovery needs an external act — the waited
                // child resumes and completes (childExit flips this waiter), or
                // a non-actor thread releases (medRelease revives it).
                holder = -1
                deadlocked = true
                return -1
            case Silent =>
                return -1 // unreachable: parks always record a decision
        }
    }

    // The wait-for cycle abort: detection lives in pct_wait_graph.cj; this
    // section is the protocol response — the abort gate every actor-side entry
    // checks, and the wave that unwinds the iteration.
    // LOCK HELD for everything in this section.

    /**
     * Abort check for actor-side coordinator entries. LOCK HELD; throws
     * once the iteration has aborted — the enclosing route
     * region releases the lock on the unwind.
     *
     * @throws PctDeadlockError when the iteration has aborted after a
     * detected wait-for deadlock.
     */
    private func throwIfAbortedLocked(): Unit {
        if (aborted) {
            throw PctDeadlockError("PCT iteration aborted after a detected wait-for deadlock.")
        }
    }

    /**
     * Abort the iteration on a detected wait-for cycle (the cycle abort):
     * record the cycle, log the `Deadlock` event, strand the token, wake every
     * actor parked on its gate (their parks return without a grant, and every
     * coordinator entry throws from there, so each actor unwinds through its
     * child entry, its future resolves, and the runner's drain completes), and
     * throw out of the detector's park. LOCK HELD on entry; the caller's route
     * releases on the throw; never returns. The wakes run under the lock — the
     * woken threads only contend until it ends.
     *
     * @throws PctDeadlockError always: the engine-control abort that
     * unwinds the detector's park.
     */
    private func abortIterationLocked(me: Int64, cycle: Array<Int64>): Unit {
        aborted = true
        deadlocked = true
        deadlockCycle = Some(cycle)
        sched.recordProvenDeadlock(me)
        holder = -1
        let waved = ArrayList<Int64>()
        var i: Int64 = 0
        while (i < table.slotCount()) {
            if (i != me && (table.isWaiting(i) || table.isGated(i))) {
                waved.add(i)
            }
            i++
        }
        var w: Int64 = 0
        while (w < Int64(waved.size)) {
            wake(waved[w])
            w++
        }
        var cycleStr = "" // cjlint-ignore !G.VAR.02 the variable threads state across loop/algorithm iterations (accumulator or framework context); narrowing its scope would change semantics
        var c: Int64 = 0
        while (c < Int64(cycle.size)) {
            if (c > 0) {
                cycleStr += "->"
            }
            cycleStr += "${cycle[c]}"
            c++
        }
        throw PctDeadlockError("PCT deadlock: wait-for cycle ${cycleStr} " +
            "(actor ${me}'s park closed it); iteration aborted, every actor unwound.")
    }

    // Fair-mode yield decision core: gate the holder and pick the longest-gated
    // other actor (park order, not a fixed preference), so >= 2 waiters cannot
    // starve the parked producer they all spin against. Consumes no PCP budget
    // (voluntary, like blocking). LOCK HELD; returns the grant target, or -1
    // when nobody can take the token (keep running).
    private func fairYieldLocked(me: Int64): Int64 {
        table.markGated(me)
        let to = sched.fairYield(me)
        if (to < 0) {
            table.markRunning(me)
            return -1
        }
        transferLocked(to)
        return to
    }

    private func transferLocked(to: Int64): Unit {
        table.markRunning(to)
        holder = to
        sched.resetStarvation() // the new holder's grid-poll run starts fresh
    }

    // Wake a granted target: every park sits on the actor's own gate.
    private func wake(to: Int64): Unit {
        table.openGate(to)
    }
}
