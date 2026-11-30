/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.unittest.concurrent

import std.sync.AtomicInt64
import std.sync.Mutex

/**
 * The compiler/wrapper ABI layer of the PCT scheduler: the active-iteration
 * reference and the dispatch functions called by `--cj-pct`-compiled code
 * and the `stdx.unittest.sync` wrappers. Every entry absorbs when no
 * scenario is active and makes no decision: the coordinator
 * (pct_coordinator.cj) owns all filtering and policy. The entries that
 * can fire inside an actor operation route through pctRoute (one engine
 * region under mtrace suppression — see there).
 *
 * This package is precompiled WITHOUT `--cj-pct`: the framework's own
 * synchronization never re-enters the dispatch (the compilation-boundary
 * invariant the coordinator's lock discipline relies on). Everything here
 * is reserved for the compiler and the unittest infrastructure; none of it
 * is a general-purpose API.
 */

// The active PCT iteration, read by every entry here; only written through
// pctInstallCurrentIteration (internal for the cross-file window lifecycle).
internal var pctActiveCoord: ?PctCoordinator = None // cjlint-ignore !G.VAR.02 the variable threads state across loop/algorithm iterations (accumulator or framework context); narrowing its scope would change semantics

// Set by pctMarkInstrumented before user code runs; consulted by activate().
internal var pctInstrumentedBinary = false // cjlint-ignore !G.VAR.02 the variable threads state across loop/algorithm iterations (accumulator or framework context); narrowing its scope would change semantics

/**
 * Compiler-emitted marker: this binary was compiled with `--cj-pct`.
 * Called once at the executable entry; reserved for the compiler and the
 * unittest infrastructure; not a general-purpose API.
 */
public func pctMarkInstrumented(): Unit {
    pctInstrumentedBinary = true
}

// Process-wide sync-key ID source: monotonic, NEVER reset, so absolute IDs
// stay unique for the process lifetime. Drawn once per `stdx.unittest.sync`
// wrapper construction; the DPOR driver snapshots it around each setup.
internal let PCT_SYNC_KEY_ID_COUNTER = AtomicInt64(0) // cjlint-ignore !G.VAR.02 the variable threads state across loop/algorithm iterations (accumulator or framework context); narrowing its scope would change semantics

/**
 * Logical identity of sync objects, implemented by every
 * `stdx.unittest.sync` wrapper: each draws a process-unique ID at
 * construction. The DPOR cross-window snapshot layer uses the ID's
 * window-relative offset, so the k-th sync object of one schedule is the
 * same logical key as the k-th of any other; within one window every
 * consumer keeps exact object identity, and keys without an ID (futures,
 * raw `std.sync` objects) match by identity alone.
 */
protected interface PctSyncKey {
    /** The object's process-unique sync-key ID (drawn at construction). */
    prop syncKeyId: Int64
}

/** Draw the next sync-key ID (called by the `stdx.unittest.sync` wrapper
 * constructors). */
protected func pctNextSyncKeyId(): Int64 {
    return PCT_SYNC_KEY_ID_COUNTER.fetchAdd(1)
}

/** The counter's current value (the DPOR driver's snapshots). */
internal func pctSyncKeyCounterNow(): Int64 {
    return PCT_SYNC_KEY_ID_COUNTER.load()
}

/**
 * The dispatch entries' shared route: one coordinator body as ONE engine
 * region (pct_engine_lock.cj) under the mtrace-suppression bracket (an
 * inert no-op today — no mtrace runtime exists, see mtrace_ffi.cj). The
 * coordinator runs on the calling actor's thread: unsuppressed, its own
 * field traffic would be recorded into the very segment the decision
 * closes, and the DPOR race reporter would see the framework racing with
 * itself. The parks inside the body own their drains, so coordinator
 * bodies are plain assume-locked code; the finally closes the bracket on
 * every exit path.
 *
 * Returns Some(value) on success, None exactly when handleException
 * RECORDED a framework-internal failure (surfaced by buildSchedule; the
 * caller applies its degraded value). Engine-control aborts rethrow and
 * must be allowed to unwind user code; a wrapped user-closure failure
 * (PctUserClosureError) is unwrapped so the operation sees its own
 * exception. No filtering happens here (see pctActiveCoordForActor).
 */
internal func pctRoute<T>(coord: PctCoordinator, body: () -> T): ?T {
    suppressBegin()
    try {
        return Some(pctOnLocked(body))
    } catch (e: PctUserClosureError) {
        // A user closure's own failure (an acquire probe, a condition
        // wait's inner release) arrives WRAPPED — the brackets wrap it so
        // nested regions rethrow it verbatim; here it is unwrapped.
        throw e.inner
    } catch (e: Exception) {
        coord.handleException(e) // rethrows aborts; records the rest
        return None
    } finally {
        suppressEnd()
    }
}

/**
 * The active coordinator iff the calling thread is one of its registered
 * actors — the absorb-family entries' lock-free pre-filter: the grid and
 * sleep reroute fire for EVERY thread, and a non-actor must absorb before
 * any lock traffic (the engine lock would else serialize unrelated threads
 * for the whole window). The own-tid lookup is lock-free by design (see
 * PctActorTable.tidToActor). The release family must NOT use it: a
 * non-actor release is an external event the schedule must observe.
 */
internal func pctActiveCoordForActor(): ?PctCoordinator {
    if (let Some(coord) <- pctActiveCoord) {
        if (coord.isActorTid(Thread.currentThread.id)) {
            return Some(coord)
        }
    }
    return None
}

/**
 * PCT sync wrap entry around the `stdx.unittest.sync` wrappers' fallback
 * and deliberately-unmediated parks (the acquire/condition fallbacks,
 * MultiConditionMonitor.wait, waitUntil's polling loop), called right
 * before the real runtime park; `pctSyncExit` right after.
 */
protected func pctSyncEnter(): Unit {
    if (let Some(coord) <- pctActiveCoordForActor()) {
        pctRoute(coord, { => coord.onSyncEnter(Thread.currentThread.id) })
    }
}

/** PCT sync wrap exit, the counterpart of `pctSyncEnter`: the unblock of
 * a registered actor whose real park was recorded as a Block. */
protected func pctSyncExit(): Unit {
    if (let Some(coord) <- pctActiveCoordForActor()) {
        pctRoute(coord, { => coord.onSyncExit(Thread.currentThread.id) })
    }
}

/** Whether the calling thread is a registered actor of the active iteration
 * (the lock-free own-tid filter, nothing more); the `stdx.unittest.sync`
 * wrappers use it to pick the std-delegating or the mediated path. */
protected func pctCurrentIsActor(): Bool {
    return pctActiveCoordForActor().isSome()
}

/**
 * Mediated contended acquire (Mutex.lock, Semaphore.acquire, the
 * ReadWriteLock views): park on the coordinator gate keyed by the wrapper
 * object until the releaser's flip and a token grant, then retry `probe`
 * (the same non-blocking try operation the wrapper probed with — it runs
 * inside the engine region, so an uncontended acquire is taken silently,
 * its hold tracked for the wait-for graph). `semantics` says how the key's
 * holders block waiters. Returns true when fully handled, false when the
 * caller must fall back to the plain bracketed runtime park (non-actor
 * thread, or no active coordinator).
 */
protected func pctMedAcquire(key: Object, probe: () -> Bool, semantics: PctAcquireSemantics): Bool {
    if (let Some(coord) <- pctActiveCoordForActor()) {
        return pctRoute(coord, { => coord.medAcquire(key, probe, semantics) }) ?? false
    }
    return false
}

/**
 * Mediated mutex unlock, called by the Mutex wrapper AFTER
 * `inner.unlock()`: flips mediated waiters on the mutex and is an actor
 * releaser's yield point. Unlocks without waiters stay silent.
 */
protected func pctMedUnlock(key: Object): Unit {
    // No actor filter: a non-actor release is an external event to observe.
    if (let Some(coord) <- pctActiveCoord) {
        pctRoute(coord, { => coord.medRelease(key, Unlock) })
    }
}

/** Mediated semaphore release, called by the Semaphore wrapper AFTER
 * `inner.release()`; see `pctMedUnlock`. */
protected func pctMedRelease(key: Object): Unit {
    // No actor filter (see pctMedUnlock): non-actor releases revive.
    if (let Some(coord) <- pctActiveCoord) {
        pctRoute(coord, { => coord.medRelease(key, PctEventKind.Release) })
    }
}

/**
 * Mediated condition wait (Monitor.wait, PctCondition.wait), timed or
 * untimed: `release` drops the inner lock; the caller parks keyed by
 * `condKey` until a notify-side flip and a token grant, or — a finite
 * `timeout` — until the virtual timer fires (never a wall-clock wake),
 * then re-acquires via the mediated acquire protocol (`probe` must be the
 * owner lock's non-blocking try operation; a contended re-acquire parks
 * keyed by `lockKey`). Returns Some(true) for a notify, Some(false) for a
 * timeout (the lock is re-held either way), None when the caller must fall
 * back to the plain bracketed runtime wait.
 */
protected func pctCondWait(condKey: Object, lockKey: Object, release: () -> Unit, probe: () -> Bool,
    timeout!: Duration = Duration.Max): ?Bool {
    if (let Some(coord) <- pctActiveCoordForActor()) {
        return pctRoute(coord, { =>
            coord.medCondWait(condKey, lockKey, release, probe, timeout: timeout)
        }) ?? None
    }
    return None
}

/**
 * A PCT actor's virtual sleep: the compiler reroutes the SLEEP intrinsic
 * of `--cj-pct` code here (the sleep's nanoseconds). For an actor with an
 * active coordinator the sleep is simulated on the virtual clock (the
 * Timer event); everything else takes the real sleep.
 */
protected func pctSleep(nanos: Int64): Unit {
    var mediated = false
    if (let Some(coord) <- pctActiveCoordForActor()) {
        mediated = pctRoute(coord, { => coord.medSleep(nanos) }) ?? false
    }
    if (mediated) {
        return
    }
    if (nanos == Int64.Max) {
        sleep(Duration.Max)
        return
    }
    sleep(Duration.nanosecond * nanos)
}

/**
 * Call-target twin of `pctSleep` with std.core `sleep`'s signature: the
 * compiler redirects `--cj-pct` calls to that symbol here by mangled name
 * (the @Frozen body never inlines into flag modules, so the intrinsic
 * reroute alone would never fire). Duration in, saturated by
 * `pctDurationNanos`, then the same treatment as `pctSleep`.
 */
protected func pctSleepDur(dur: Duration): Unit {
    pctSleep(pctDurationNanos(dur))
}

/**
 * The future-wait mediation gate, the mediated future wait's single
 * coordinator touchpoint (there is no exit call). `timeout` is Int64
 * nanoseconds (Int64.Max = `Future.get()`). A future with a live
 * registered child owner is mediated: the caller parks here (a finite
 * timeout arms a virtual timer) and the return is the budget the wrapped
 * intrinsic may still consume — 1ns after a fired timer, the full timeout
 * otherwise. No live registered owner: REJECTED with `PctExternalWaitError`
 * (recorded for the report) — such a join has no flip source. Non-actors
 * and no-scenario callers get `timeout` back unchanged. Retained
 * engine-side entry: the compiler emits no future-wait gate today.
 */
internal func pctFutureGate(f: Object, timeout: Int64): Int64 {
    if (let Some(coord) <- pctActiveCoordForActor()) {
        return pctRoute(coord, { =>
            coord.futureGate(Thread.currentThread.id, f, timeout)
        }) ?? timeout
    }
    return timeout
}

/** Duration -> logical nanoseconds, sentinels preserved: `Duration.Max`
 * maps to Int64.Max (untimed), anything at or below zero to 0 (the
 * deadline has passed — fires at the next quiescence), out-of-range
 * values saturate instead of throwing. */
internal func pctDurationNanos(d: Duration): Int64 {
    if (d == Duration.Max) {
        return Int64.Max
    }
    if (d <= Duration.Zero) {
        return 0
    }
    // toNanoseconds() throws ArithmeticException past ~292 years; the
    // contract promises saturation, so that is effectively untimed.
    try {
        return d.toNanoseconds()
    } catch (_: ArithmeticException) {
        return Int64.Max
    }
}

/** Mediated condition notify, called by the wrappers AFTER
 * `inner.notify()`: flips a single mediated waiter (without waiters:
 * silent) and is the actor notifier's yield point (a `Notify` event). */
protected func pctMedNotify(condKey: Object): Unit {
    // No actor filter: a non-actor notify flips waiters like a release.
    if (let Some(coord) <- pctActiveCoord) {
        pctRoute(coord, { => coord.medRelease(condKey, Notify, maxFlips: 1) })
    }
}

/** Mediated condition notifyAll, called by the wrappers AFTER
 * `inner.notifyAll()`: flips every mediated waiter; one yield decision
 * covers the batch (a `NotifyAll` event). */
protected func pctMedNotifyAll(condKey: Object): Unit {
    // No actor filter (see pctMedNotify).
    if (let Some(coord) <- pctActiveCoord) {
        pctRoute(coord, { => coord.medRelease(condKey, NotifyAll) })
    }
}

/**
 * Classified grid check, called by the atomic wrappers after every atomic
 * operation of `--cj-pct` code: `key` is the atomic object, `write` false
 * for pure reads (loads, failed CAS), true for writes (stores, swaps, RMW,
 * successful CAS). The DPOR oracle lets two reads of the same key commute;
 * PCT ignores both.
 */
protected func pctGridDispatchRw(key: Object, write: Bool): Unit {
    // The hot path: the non-actor absorb must stay lock-free.
    if (let Some(coord) <- pctActiveCoordForActor()) {
        pctRoute(coord, { => coord.onGridPointRw(key, write) })
    }
}

// The window-exclusivity guard: installs and clears of the active-iteration
// reference serialize here, closing activate()'s check-then-act race (two
// concurrent runs could both see `pctActiveCoord == None`; the second
// install would silently drop the first window's dispatches — a near-empty
// "passing" schedule). Only pctInstallCurrentIteration writes it.
private let pctIterationGuard = Mutex()

/**
 * Install (`coord` is Some) or clear (None) the active iteration under the
 * iteration guard. An install that finds another iteration active fails
 * with -3 instead of overwriting it; the clear always succeeds and is
 * issued only by the window whose install succeeded, so a failed install
 * never wipes the winner. The hot path still reads the plain reference
 * (benign: actor-thread reads are ordered by the window's spawn/join
 * edges, non-actors are absorbed either way); every WRITE goes through
 * here.
 */
internal func pctInstallCurrentIteration(coord: ?PctCoordinator): Int32 {
    pctIterationGuard.lock()
    try {
        match (coord) {
            case Some(_) =>
                if (pctActiveCoord.isSome()) {
                    return -3
                }
                pctActiveCoord = coord
            case None =>
                pctActiveCoord = None
        }
        return 0
    } finally {
        pctIterationGuard.unlock()
    }
}

/**
 * Test support (same-module tests, re-exposed by the
 * stdx.concurrent_test_util bridge): inject a framework-internal failure
 * into the active iteration inside one engine region. It must be recorded
 * and the lock released (the lock-leak regression anchor), and the
 * iteration must fail at buildSchedule. Returns false when no iteration is
 * active.
 */
protected func pctInjectProtocolFailureForTest(message: String): Bool {
    // No actor filter: the test injects from the main thread. The body
    // throws; the route records it and returns None, which is discarded.
    if (let Some(coord) <- pctActiveCoord) {
        pctRoute(coord, { => coord.debugInjectProtocolFailure(message) })
        return true
    }
    return false
}
