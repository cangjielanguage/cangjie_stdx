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
 * Configuration of one PCT window: the exploration parameters and the
 * optional replay plan. The seed fully determines the schedule of a
 * deterministic program: every scheduling draw (priority ranks, PCP
 * fire/victim, dynamic-child ranks) comes from `Random(seed)`.
 */
internal struct PctWindowConfig {
    internal PctWindowConfig(
        /** The PCT seed; reproduces the run when passed back in. */
        internal let seed!: UInt64,
        /** Priority-change-point budget (PCT's K). */
        internal let pcpBudget!: Int64 = 2,
        /** Probability a decision point consumes a PCP. */
        internal let pcpFireProb!: Float64 = 0.05,
        /** Grid-poll run that triggers fair scheduling. */
        internal let starvationThreshold!: UInt64 = 10_000u64,
        /** A recorded schedule replayed instead of exploring a fresh one. */
        internal let replaySchedule!: ?PCTSchedule = None,
        /** Per-schedule bound on voluntary (op-boundary/grid) preemption
         *  switches; -1 (default) is unbounded. The PCP budget bounds
         *  priority-change *fires* (one fired PCP can cascade into several
         *  preemptions); this bounds the switches themselves. Forced
         *  transfers (park/wait handoffs) and anti-starvation yields never
         *  count against it, so liveness and replays are unaffected. */
        internal let switchBound!: Int64 = -1
    ) {}
}

/**
 * The outcome of one PCT window: the recorded schedule plus the window's
 * verdicts. The schedule is present on every non-throwing return —
 * including deadlock-aborted windows (it is the reproduction artifact) —
 * and is replayable through `PctWindowConfig.replaySchedule`.
 */
internal struct PctWindowReport {
    internal PctWindowReport(
        /** The recorded schedule of the window's single iteration. */
        internal let schedule!: PCTSchedule,
        /** The authoritative deadlock verdict (a wait-for cycle abort). */
        internal let deadlocked!: Bool,
        /** The first deadlock-abort message, when one occurred. */
        internal let deadlockDetail!: ?String,
        /** The first actor-level exception in actor order (deadlock aborts
         *  excluded), `None` when every actor completed normally; it fails
         *  the whole iteration. An Error surfaces here as a wrapper. */
        internal let firstException!: ?Exception
    ) {}
}

/**
 * Runs one PCT window: the actors run under the PCT token protocol with
 * a scheduling decision (`pollSelf`) between consecutive operations.
 *
 * Each recorder (`ActorRecorder`) is one initial actor, spawned as a
 * dynamic child in recorder order; the window waits for each
 * registration before the next spawn, so the recorded `Spawn` order is
 * deterministic and replayable. User-invoked `spawn`s run as unmanaged
 * threads, never register, and are not drained.
 *
 * Throws on framework misuse only (the @throws cases); operation
 * failures travel in `firstException`. The binary must be compiled with
 * `--cj-pct`; outside any window, code runs unmanaged.
 *
 * @throws Exception when the replay schedule cannot be loaded (schedules
 * containing Resume events or marked deadlocked are not replayable).
 * @throws Exception on framework misuse reported by the window lifecycle:
 * the binary is not compiled with `--cj-pct`, a previous iteration is
 * still active, or a PCT protocol violation (see `runWindowInternal`).
 */
internal func runPctWindow<S>(
    config!: PctWindowConfig,
    runner!: ScenarioRunner<S>
): PctWindowReport {
    let coord = PctCoordinator(
        seed: config.seed,
        actorCount: runner.actorList().size,
        pcpBudget: config.pcpBudget,
        pcpFireProb: config.pcpFireProb,
        starvationThreshold: config.starvationThreshold,
        switchBound: config.switchBound
    )
    if (let Some(s) <- config.replaySchedule) {
        let loadRet = coord.loadReplay(s)
        if (loadRet != 0) {
            throw Exception("PCT replay schedule load failed with code ${loadRet} " +
                "(empty, diverged, deadlocked or Resume-carrying schedules are not replayable; " +
                "a schedule recorded for a different scenario — actor-count mismatch or an " +
                "out-of-range actor slot — is rejected)")
        }
    }
    return runWindowInternal(coord, runner)
}

/**
 * One initial actor's thread body; every coordinator call goes through
 * pctRoute (suppression, one engine region, the failure policy per call);
 * the op-loop machinery between calls is unsuppressed.
 *
 * COMPLETION INVARIANT: childExit(None, ...) runs in the body's finally,
 * BEFORE the actor's future completes (Future.execute's epilogue — result
 * set, notifyAll — runs after the closure returns). The None route skips
 * the joiner flip: an initial actor's future never escapes the window,
 * so no actor can mediated-join it.
 *
 * The registration runs INSIDE the try: a cycle-abort wave reaching the
 * registration park throws PctDeadlockError out of childEnter, and the
 * finally's childExit must still run (its abort branch marks the slot
 * Finished). With the registration outside, the claimed slot would stay
 * Gated and drainActors' allFinished wait would hang an aborted iteration.
 */
private func runInitialActor<S>(coord: PctCoordinator, rec: ActorRecorder<S>): Unit {
    try {
        if (pctRoute(coord, { => coord.childEnter(None, Thread.currentThread.id) }).isNone()) {
            // S-08: the recorded registration failure must not fall
            // through unregistered — rethrow it so the spawn's future
            // carries it (childExit in the finally no-ops for the
            // never-registered tid).
            let failure = coord.recordedFailure() ?? Exception("PCT child registration failed.")
            throw failure
        }
        for (i in 0..rec.opCount()) {
            // PCT decision point between operations: the primary
            // in-actor switch position (optimized builds elide safepoint
            // polls through inlining).
            pctRoute(coord, { => coord.pollSelf() })
            rec.invokeOp(i)
        }
    } finally {
        pctRoute(coord, { => coord.childExit(None, Thread.currentThread.id) })
        // Always fires, even when the exit's region recorded a failure
        // (the route returned None): it runs AFTER the route, outside any
        // engine region — the drainActors handshake is drainMonitor ->
        // engine, and a signal under the engine would invert it.
        coord.signalDrain()
    }
}

/**
 * The shared window lifecycle (runPctWindow's body after the coordinator
 * construction), reused by the DPOR engine with its own coordinator.
 *
 * @throws Exception when activation fails: the binary is not compiled
 * with `--cj-pct` (code -1), a previous iteration is still active after a
 * leak (code -3), or another activation error code is reported.
 */
internal func runWindowInternal<S>(coord: PctCoordinator, runner: ScenarioRunner<S>): PctWindowReport { // cjlint-ignore !G.FUN.01 single cohesive lifecycle over the length budget: install → spawn → drain → report, every exit path dropping the active-window reference — further splits would scatter that invariant
    // activate() guards the --cj-pct compilation contract and the
    // single-active-window invariant; the dispatch functions route
    // through the active-window reference set below.
    let activateRet = coord.activate()
    if (activateRet != 0) {
        if (activateRet == -1) {
            throw Exception("PCT mode requires the test binary to be compiled with --cj-pct " +
                "(without it, blocking inside actor operations is invisible to the scheduler " +
                "and can hang the iteration)")
        }
        if (activateRet == -3) {
            throw Exception("PCT activation failed: a previous iteration is still active " +
                "(leaked after an exception or registration timeout, or another " +
                "scenario run is in flight concurrently).")
        }
        throw Exception("PCT activation failed with code ${activateRet}.")
    }
    // One try/finally spans the install to the return, so every exit path
    // drops the active-window reference (otherwise every later window fails
    // activation with "still active"). The clear is OWNERSHIP-GATED: only
    // a window whose install succeeded may clear, so a concurrent loser
    // never wipes the winner's just-installed reference.
    var installed = false // cjlint-ignore !G.VAR.02 set after the install inside the try, read by the finally: the declaration must span both so the clear stays ownership-gated
    try {
        // The authoritative install, serialized on the iteration guard:
        // activate()'s -3 check above is advisory; the loser fails here.
        let installRet = pctInstallCurrentIteration(coord)
        if (installRet != 0) {
            throw Exception("PCT activation failed: a previous iteration is still active " +
                "(leaked after an exception or registration timeout, or another " +
                "scenario run is in flight concurrently).")
        }
        installed = true

        // Initial actors as dynamic children (actor i takes slot i). This
        // package is precompiled WITHOUT --cj-pct, so its spawn sites carry
        // no instrumentation and childEnter registers each unconditionally.
        let futures = ArrayList<Future<Unit>>()
        let actors = runner.actorList()
        for (rec in actors) {
            futures.add(spawn {
                runInitialActor(coord, rec)
            })
            // Token-free: the child parks at its registration gate, so this
            // bounded wait (it covers thread-start failures) cannot deadlock.
            // Not routed: it must run without the engine lock (see
            // awaitRegisteredActors).
            coord.awaitRegisteredActors(futures.size)
        }
        pctRoute(coord, { => coord.releaseFirst() })

        // The drain never hangs: the token keeps flowing through childExit
        // in each actor's finally, or on a cycle abort every actor unwinds
        // on PctDeadlockError. A deadlock abort becomes the report's
        // verdict; the first other failure becomes the iteration's failure.
        var deadlocked = false
        var deadlockDetail: ?String = None
        var firstException: ?Exception = None
        for (i in 0..futures.size) {
            try {
                let _ = futures[i].get()
            } catch (e: Exception) {
                if (e is PctDeadlockError) {
                    // A proven wait-for cycle: a diagnosis, not a crash.
                    if (!deadlocked) {
                        deadlockDetail = Some(e.message)
                    }
                    deadlocked = true
                } else if (firstException.isNone()) {
                    firstException = Some(e)
                }
            } catch (e: Error) {
                // An Error (StackOverflowError, InternalError, OOM — a
                // hierarchy disjoint from Exception, invisible to the
                // op-result capture) rejects the future. Without this
                // clause the raw Error would unwind the drain thread (the
                // token granter) and leak every still-parked actor.
                if (firstException.isNone()) {
                    firstException = Some(Exception("actor ${i} aborted by an Error: ${e}."))
                }
            }
        }

        // Also drain registered actors beyond the futures list (a retained
        // route — no producer registers such actors today).
        pctRoute(coord, { => coord.drainActors() })

        // The authoritative cycle-abort verdict (op-result capture may
        // have swallowed every PctDeadlockError before the drain).
        if (pctRoute(coord, { => coord.isAborted() }) ?? false) {
            deadlocked = true
        }

        // Throws on protocol violations: the window fails loudly.
        let schedule = coord.buildSchedule()

        PctWindowReport(
            schedule: schedule,
            deadlocked: deadlocked,
            deadlockDetail: deadlockDetail,
            firstException: firstException
        )
    } finally {
        if (installed) {
            pctInstallCurrentIteration(None)
        }
    }
}
