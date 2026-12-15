/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.unittest.concurrent

import std.sync.Barrier
import std.time.DateTime
import std.collection.ArrayList
import std.runtime.blackBox

/**
 * The scenario execution lifecycle shared by every mode.
 *
 * The runner owns the per-iteration pieces that are mode-independent:
 * the setup bracket (reset + state factory), the after/verify blocks and
 * the consistency tail, the failed-iteration synthesis, and the
 * per-actor recording core (`ActorRecorder`). The mode-specific loops —
 * how iterations are dispatched, ordered, and stopped — live in the
 * `ModeEngine` strategies (scenario_engine.cj), constructed per run with
 * this runner and calling back into these pieces.
 */
protected class ScenarioRunner<S> {
    protected ScenarioRunner(private let scenario: ConcurrentScenario<S>) {}

    // The current iteration's actor recorders — the iteration's actors:
    // composed upfront against the fresh state by beginActors (the
    // windowed engines, at each window's start — for DPOR before the
    // sync-key boundary, so the composition stays in the schedule's
    // STATE phase), or collected from the actor threads after the drain
    // by executeActors (stress). The window machinery and the helpers
    // below read them here. The slot is per runner, and a runner serves
    // one iteration at a time: the windowed engines are strictly
    // sequential, and parallel stress gives every dispatched iteration
    // its own runner (see StressEngine.executeIterationsParallel).
    private var actors: ?ArrayList<ActorRecorder<S>> = None

    protected func executeIterationsWithCallback(
        iterations: Int64,
        callback!: (ScenarioIterationResult, Int64) -> Bool,
    ): Unit {
        // The engines (scenario_engine.cj) own the mode-specific loops.
        let engine: ModeEngine<S> = match (scenario.testMode) {
            case Stress => StressEngine<S>(this, scenario, parallel: scenario.parallelIterations)
            case PCT => PctEngine<S>(this, scenario)
            case DPOR => DporEngine<S>(this, scenario)
        }
        engine.run(iterations, callback)
    }

    // One actor-result row: the actor's name, its really-measured
    // execution window, and its captured user exception when present.
    internal func actorResultOf(index: Int64, startedAt: DateTime, endedAt: DateTime,
        exception!: ?Exception = None): ActorResult {
        ActorResult(
            actorId: index,
            actorName: scenario.actors[index].name,
            exception: exception,
            startTime: startedAt,
            endTime: endedAt
        )
    }

    // A failed iteration synthesized from an exception that escaped the
    // iteration's own handling (the reset block or state factory throwing,
    // or an engine failure before a result existed): the error rides as
    // the single actor-result exception so the report renders it, and the
    // reproduction artifacts ride along (the schedule; the DPOR report).
    internal func failedIterationResult(iteration: Int64, e: Exception,
        pctSchedule!: ?PCTSchedule = None,
        dporReport!: ?DporReport = None): ScenarioIterationResult {
        let now = DateTime.now()
        let setup = ActorResult(
            actorId: -1,
            actorName: "iteration_setup",
            exception: Some(e),
            startTime: now,
            endTime: now
        )
        ScenarioIterationResult(
            iteration: iteration,
            failedAfter: true,
            actorResults: [setup],
            consistencyValidation: None,
            pctSchedule: pctSchedule,
            dporReport: dporReport
        )
    }

    internal func executeReset(): Unit {
        if (let Some(block) <- scenario.resetBlock) {
            block()
        }
    }

    internal func executeAfter(state: S): Unit {
        if (let Some(block) <- scenario.afterBlock) {
            block(state)
        }
    }

    internal func executeVerify(state: S): Bool {
        match (scenario.verifyBlock) {
            case Some(block) => block(state)
            case None => true
        }
    }

    // The scenario's state factory call (guaranteed Some by
    // ScenarioBuilder.build()), reached through ModeEngine.runIteration.
    internal func newState(): S {
        scenario.stateFactory.getOrThrow()() // cjlint-ignore !G.ERR.03 invariant-guarded extraction: a preceding isNone()/contains() gate (or the ScenarioBuilder contract, see comment) guarantees Some here; None would be a framework bug where throwing is the intended behavior
    }

    // The linearizability counters of one iteration (None under any
    // other consistency model).
    internal func newCounters(): ?Array<Int64> {
        if (let Linearizability <- scenario.consistencyModel) {
            Some(Array<Int64>(scenario.threadCount, { _ => 0 }))
        } else {
            None
        }
    }

    // The windowed modes' actor execution (PCT and DPOR): fresh recorders
    // in actor order (actor i takes slot i), remembered as the iteration's
    // actors for the window scheduler to drive (see ActorRecorder).
    internal func beginActors(state: S): Unit {
        let counters = newCounters() // cjlint-ignore !G.VAR.02 the variable threads state across loop/algorithm iterations (accumulator or framework context); narrowing its scope would change semantics
        let recorders = ArrayList<ActorRecorder<S>>()
        for (actor in scenario.actors) {
            recorders.add(ActorRecorder<S>(actor, state, counters, scenario.threadCount))
        }
        actors = Some(recorders)
    }

    // The iteration's actors, for the window machinery (the coordinator's
    // actor count, the spawn loop); beginActors precedes every window.
    internal func actorList(): ArrayList<ActorRecorder<S>> {
        actors.getOrThrow() // cjlint-ignore !G.ERR.03 invariant-guarded extraction: beginActors precedes every window by construction; None would be a framework bug where throwing is the intended behavior
    }

    // Every actor's invocations go into the history, including a partially
    // unwound actor's completed operations and an actor without operations:
    // its empty slot keeps the actor set dense (actorCount is the key count).
    internal func recordActorHistory(history: ConcurrentHistory): Unit {
        let recorders = actors.getOrThrow() // cjlint-ignore !G.ERR.03 invariant-guarded extraction: every caller runs after the iteration's actors exist (beginActors, or executeActors's drain); None would be a framework bug where throwing is the intended behavior
        for (i in 0..recorders.size) {
            history.recordActorInvocations(i, recorders[i].invocations)
        }
    }

    // The actor-result rows (the same for all three modes): every actor's
    // measured window with its first user exception, so a scenario whose
    // operations throw does not pass silently. An actor without a
    // recorder gets an empty row (a zero-duration success).
    internal func actorResults(): Array<ActorResult> {
        let present = if (let Some(r) <- actors) { // cjlint-ignore !G.VAR.02 the variable threads state across loop/algorithm iterations (accumulator or framework context); narrowing its scope would change semantics
            r
        } else {
            ArrayList<ActorRecorder<S>>()
        }
        let results = ArrayList<ActorResult>()
        for (i in 0..scenario.threadCount) {
            if (i < present.size) {
                let recorder = present[i]
                results.add(actorResultOf(i, recorder.startedAt, recorder.endedAt,
                    exception: firstUserExceptionOf(recorder.invocations)))
            } else {
                let now = DateTime.now()
                results.add(actorResultOf(i, now, now))
            }
        }
        results.toArray()
    }

    // Whether any actor recorded a user exception among its operation
    // results (see firstUserExceptionOf); the DPOR verdict consumes it.
    internal func userExceptionRecorded(): Bool {
        if (let Some(recorders) <- actors) {
            for (rec in recorders) {
                if (firstUserExceptionOf(rec.invocations).isSome()) {
                    return true
                }
            }
        }
        return false
    }

    // The stress mode's actor execution: every actor on its own thread
    // behind the start barrier. Futures are drained in spawn order (actor
    // order), so the collected recorders become the iteration's actors,
    // indexed by actor. An operation exception or an Error rejects its
    // future and propagates out of the drain; StressEngine.runIteration
    // converts it into the failed-iteration result.
    internal func executeActors(state: S, backoffGen: BackoffGenerator): ConcurrentHistory {
        let barrier = Barrier(scenario.threadCount + 1)
        let startSignal = HBClockCounter()
        let futures = ArrayList<Future<ActorRecorder<S>>>()

        // One shared counter set per iteration, across the actor spawn
        // closures (the linearizability vector clocks).
        let counters = newCounters() // cjlint-ignore !G.VAR.02 the variable threads state across loop/algorithm iterations (accumulator or framework context); narrowing its scope would change semantics

        for (actor in scenario.actors) {
            let backoff = backoffGen.next()

            futures.add(spawn {
                executeActorWithHistory(actor, state, barrier, startSignal, backoff, counters, scenario.threadCount)
            })
        }

        barrier.wait()
        startSignal.wait(0)

        let recorders = ArrayList<ActorRecorder<S>>()
        for (i in 0..futures.size) {
            recorders.add(futures[i].get())
        }
        actors = Some(recorders)
        let history = ConcurrentHistory()
        recordActorHistory(history)
        history
    }

    internal func executeActorWithHistory( // cjlint-ignore !G.FUN.01 config-carrier signature: the named parameters are the structured configuration/context of this framework step; bundling them into a struct would only move the count
        actor: Actor<S>,
        state: S,
        barrier: Barrier,
        startSignal: HBClockCounter,
        backoff: Int64,
        counters: ?Array<Int64>,
        actorCount: Int64
    ): ActorRecorder<S> {
        barrier.wait()
        startSignal.waitSpin(1)

        // The actor's real execution window opens at the start signal, so
        // the measured duration (the backoff sigma's calibration input)
        // includes the backoff. The recorder is constructed after the
        // backoff so its vector-clock start snapshot sees live counters.
        let startedAt = DateTime.now()
        performBackoff(backoff)

        let recorder = ActorRecorder<S>(actor, state, counters, actorCount)
        for (i in 0..recorder.opCount()) {
            recorder.invokeOp(i)
        }
        // Re-open the measured window at the start signal: the recorder
        // opened it at the first operation (the PCT/DPOR entry point),
        // but the stress duration is the backoff-inclusive one.
        recorder.startedAt = startedAt
        recorder
    }

    internal func performBackoff(iterations: Int64): Unit {
        var counter: Int64 = 0
        while (counter < iterations) {
            counter++
        }
        blackBox(counter)
    }

    // The verify/consistency tail shared by all three modes (stress,
    // PCT and DPOR): the after/verify blocks plus the consistency
    // validator, with the Exception and Error family brackets converting
    // a throw into the iteration's failed verdict in place (the exception
    // rides in the validator result; the full actor rows are preserved).
    // The composition is never-lowering: the incoming `failed` flag can
    // only be raised here, never cleared.
    internal func runValidationTail(
        state: S,
        history: ConcurrentHistory,
        failed!: Bool
    ): (Bool, ?ConsistencyValidationResult) {
        var result = failed
        var cons: ?ConsistencyValidationResult = None
        try {
            executeAfter(state)
            if (!executeVerify(state)) {
                result = true
            }

            if (let Some(validator) <- scenario.consistencyValidator) {
                let validated = validator.validate(history)
                cons = Some(validated)
                if (!validated.isConsistent) {
                    result = true
                }
            }
        } catch (e: Exception) {
            cons = Some(ConsistencyValidationResult(
                consistencyModel: scenario.consistencyModel,
                matchingPermutation: None,
                operationChecks: 0,
                prunedBranches: 0,
                cacheHits: 0,
                history: history,
                partialOrder: PartialOrder(),
                exception: Some(e)
            ))
            result = true
        } catch (e: Error) {
            // An Error gets the same verdict, wrapped because the
            // validator result carries an Exception; unwrapped it would
            // unwind run() itself.
            cons = Some(ConsistencyValidationResult(
                consistencyModel: scenario.consistencyModel,
                matchingPermutation: None,
                operationChecks: 0,
                prunedBranches: 0,
                cacheHits: 0,
                history: history,
                partialOrder: PartialOrder(),
                exception: Some(Exception("iteration aborted by an Error: ${e}."))
            ))
            result = true
        }
        return (result, cons)
    }
}

// The first user exception captured as an operation result among
// `invocations`. Engine-control exceptions (the wait-for cycle abort,
// the external-wait rejection, the DPOR obstruction recovery) are protocol
// outcomes, not user failures, and are skipped.
internal func firstUserExceptionOf(invocations: ArrayList<OperationInvocation>): ?Exception {
    for (inv in invocations) {
        if (let Some(proxy) <- (inv.result as EqProxy<Exception>)) {
            let e = proxy.value
            if (e is PctDeadlockError || e is PctExternalWaitError || e is ObstructionDetectedException) {
                continue
            }
            return Some(e)
        }
    }
    return None
}

// Per-actor operation recording shared by all three modes: holds the
// mutable state the recording shares (the invocation log and the
// vector-clock counter), so each operation composes one
// snapshot-invoke-snapshot-record step. It is a heap object because
// Cangjie lambdas cannot capture mutable locals for deferred calls.
internal class ActorRecorder<S> {
    private let actor: Actor<S>
    private let state: S
    private let sharedCounters: ?Array<Int64>
    private let actorCount: Int64
    let invocations: ArrayList<OperationInvocation> = ArrayList<OperationInvocation>()
    private var localCounter: Int64 = 0
    private var previousResponseVC: ?Array<Int64> = None
    // The actor's real execution window: opened at the first operation
    // (the PCT/DPOR actor entry) and closed after each operation, so the
    // last close marks op-loop completion; the stress path re-opens it
    // at the start signal (see executeActorWithHistory). Both default to
    // the construction time, so an actor without operations still yields
    // a well-formed zero-length window.
    var startedAt: DateTime = DateTime.now()
    var endedAt: DateTime = DateTime.now()

    init(actor: Actor<S>, state: S, sharedCounters: ?Array<Int64>, actorCount: Int64) {
        this.actor = actor
        this.state = state
        this.sharedCounters = sharedCounters
        this.actorCount = actorCount
        // The start vector clock (linearizability only): the actor's
        // first invocationVC snapshot.
        if (let Some(sharedCounters) <- this.sharedCounters) {
            localCounter++
            sharedCounters[actor.id] = localCounter
            let startVC = Array<Int64>(actorCount, { j => sharedCounters[j] })
            previousResponseVC = Some(startVC)
        }
    }

    func opCount(): Int64 {
        actor.operations.size
    }

    func invokeOp(i: Int64): Unit {
        if (i == 0) {
            startedAt = DateTime.now()
        }
        if (let Some(sharedCounters) <- this.sharedCounters) {
            let invocationVC = previousResponseVC

            let result = actor.operations[i](state)

            localCounter++
            sharedCounters[actor.id] = localCounter
            let responseVC = Array<Int64>(actorCount, { j => sharedCounters[j] })
            previousResponseVC = Some(responseVC)

            invocations.add(OperationInvocation(
                actorId: actor.id,
                operationIndex: i,
                operationName: actor.operationNames[i],
                result: result,
                invocationVC: invocationVC,
                responseVC: Some(responseVC)
            ))
        } else {
            let result = actor.operations[i](state)

            invocations.add(OperationInvocation(
                actorId: actor.id,
                operationIndex: i,
                operationName: actor.operationNames[i],
                result: result
            ))
        }
        endedAt = DateTime.now()
    }
}
