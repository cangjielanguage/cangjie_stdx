/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.unittest.concurrent

import std.sync.AtomicInt64
import std.collection.ArrayList
import std.collection.concurrent.ArrayBlockingQueue
import std.collection.HashMap
import std.random.Random
import std.runtime.getProcessorCount

/**
 * One mode's execution strategy over the scenario lifecycle.
 *
 * The runner (`ScenarioRunner`) owns the lifecycle pieces shared by every
 * mode; an engine owns how iterations are dispatched and ordered, when
 * execution stops, and which reproduction artifacts ride the results.
 *
 * Callback contract: every executed iteration is delivered exactly
 * once as `callback(result, index)`, in completion order where the mode
 * dispatches concurrently; returning `false` stops the dispatch.
 *
 * `runIteration` is the single setup bracket: the reset block and the
 * state factory (both user code) run under one Exception/Error bracket
 * that converts a throw into the failed-iteration result. The body runs
 * OUTSIDE it: the windowed engines (PCT, DPOR) invoke the window
 * machinery from the body, and its failures (uninstrumented binary,
 * leaked window, protocol violation) must escape `run()` fail-fast
 * (pinned by pct_uninstrumented_test), while user-code failures are
 * handled in place. Stress brackets its whole body instead: it is all
 * user code.
 */
internal abstract class ModeEngine<S> {
    internal ModeEngine(
        protected let runner: ScenarioRunner<S>,
        protected let scenario: ConcurrentScenario<S>
    ) {}

    /**
     * Executes `iterations` iterations; see the class doc for the contract.
     */
    public func run(iterations: Int64, callback: (ScenarioIterationResult, Int64) -> Bool): Unit

    /** The iteration body on the fresh state: everything after the setup. */
    public func runIterationBody(iteration: Int64, state: S): ScenarioIterationResult

    /**
     * One iteration: the setup under the bracket, then the body outside it.
     */
    public open func runIteration(iteration: Int64): ScenarioIterationResult {
        let state: S = try {
            runner.executeReset()
            runner.newState()
        } catch (e: Exception) {
            return runner.failedIterationResult(iteration, e)
        } catch (e: Error) {
            return runner.failedIterationResult(iteration, Exception("iteration aborted by an Error: ${e}."))
        }
        runIterationBody(iteration, state)
    }
}

/**
 * The stress engine: plain timed iterations — actors run concurrently on
 * their own threads with a Gaussian actor-entry backoff — dispatched
 * sequentially or through a bounded parallel pool (`parallelIterations`).
 */
internal class StressEngine<S> <: ModeEngine<S> {
    private let parallel: Bool
    private let backoffGenerator: BackoffGenerator

    internal StressEngine(runner: ScenarioRunner<S>, scenario: ConcurrentScenario<S>,
        parallel!: Bool, backoffGenerator!: ?BackoffGenerator = None) {
        super(runner, scenario)
        this.parallel = parallel
        if (let Some(gen) <- backoffGenerator) {
            this.backoffGenerator = gen
        } else {
            this.backoffGenerator = BackoffGenerator(random: Random())
        }
    }

    public override func run(iterations: Int64, callback: (ScenarioIterationResult, Int64) -> Bool): Unit {
        // Iteration 0 always runs first, sequentially: it calibrates the
        // backoff sigma, and tests rely on it being the first result.
        let firstResult = runIteration(0)
        updateBackoffSigma(firstResult.avgDuration.toNanoseconds())

        if (!callback(firstResult, 0)) {
            return
        }

        if (iterations <= 1) {
            return
        }

        if (parallel) {
            executeIterationsParallel(iterations, callback: callback)
        } else {
            for (iter in 1..iterations) {
                let iterResult = runIteration(iter) // cjlint-ignore !G.VAR.02 the variable threads state across loop/algorithm iterations (accumulator or framework context); narrowing its scope would change semantics
                if (!callback(iterResult, iter)) {
                    return
                }
            }
        }
    }

    // The stress body is entirely user code, so the whole iteration runs
    // under the Exception/Error bracket, not just the setup (class doc).
    public override func runIteration(iteration: Int64): ScenarioIterationResult {
        try {
            runner.executeReset()
            let state = runner.newState()
            runIterationBody(iteration, state)
        } catch (e: Exception) {
            // Failed before producing a result (the reset block, the state
            // factory, an engine failure): synthesize one, so a throw
            // neither unwinds run() nor hangs the parallel result drain.
            return runner.failedIterationResult(iteration, e)
        } catch (e: Error) {
            // The Error family (a hierarchy separate from Exception in
            // Cangjie) needs the same synthesis: it would unwind run().
            return runner.failedIterationResult(iteration, Exception("iteration aborted by an Error: ${e}."))
        }
    }

    public override func runIterationBody(iteration: Int64, state: S): ScenarioIterationResult {
        let history = runner.executeActors(state, backoffGenerator)

        // The shared verify/consistency tail converts a validation throw
        // into the failed verdict in place; runIteration's bracket is the
        // last resort, and the only guard of the setup and the actor phase.
        let (verifyFailed, consistencyResult) = runner.runValidationTail(state, history, failed: false)

        // The rows come from the shared row builder: a scenario whose
        // operations throw must not pass silently in any mode.
        ScenarioIterationResult(
            iteration: iteration,
            failedAfter: verifyFailed,
            actorResults: runner.actorResults(),
            consistencyValidation: consistencyResult
        )
    }

    private func updateBackoffSigma(avgDurationNanos: Int64): Unit {
        // A non-positive average means the wall clock rolled back (an NTP
        // step, a container suspend/resume): the measurement is garbage,
        // so keep the previous sigma.
        if (avgDurationNanos <= 0) {
            return
        }
        // Float division keeps the sub-millisecond remainder of the average.
        backoffGenerator.sigma = Float64(avgDurationNanos) / 10.0
    }

    // Parallel dispatch of iterations 1..iterations-1: the work is fixed
    // upfront, so at most poolSize iterations are in flight and each
    // completed result spawns a replacement (no persistent worker pool).
    // Results reach the callback in completion order, only from this drain
    // thread, so the callback needs no thread safety. After the callback
    // returns false nothing more is dispatched or reported; in-flight
    // iterations run to completion and are discarded, so no worker blocks
    // on resultQueue.add forever.
    private func executeIterationsParallel( // cjlint-ignore !G.FUN.01 single cohesive algorithm block; splitting it would scatter the invariant across helpers without simplifying any step
        iterations: Int64,
        callback!: (ScenarioIterationResult, Int64) -> Bool,
    ): Unit {
        let totalParallel = iterations - 1
        let procCount = getProcessorCount()
        // poolSize * threadCount is roughly the processor count.

        let threadCount = scenario.threadCount
        let poolSize = if (procCount < 1 || threadCount < 1) {
            Int64(1)
        } else if (threadCount >= procCount) {
            Int64(1)
        } else {
            procCount / threadCount
        }

        let resultQueue = ArrayBlockingQueue<ScenarioIterationResult>(poolSize) // cjlint-ignore !G.VAR.02 the variable threads state across loop/algorithm iterations (accumulator or framework context); narrowing its scope would change semantics
        let cancelled = AtomicInt64(0) // cjlint-ignore !G.VAR.02 the variable threads state across loop/algorithm iterations (accumulator or framework context); narrowing its scope would change semantics

        // Per-iteration backoff. Iteration 0 already used the shared
        // backoffGenerator (and calibrated sigma). Each parallel iteration
        // gets its own BackoffGenerator with the calibrated sigma and a fresh
        // RNG seeded from the shared one — drawn lazily, one seed per
        // dispatch, still sequentially on this drain thread, so workers
        // never touch the shared one: no upfront seed-array allocation.
        // cjlint-ignore -start !G.VAR.02 the variables below thread state across loop/algorithm iterations (accumulators or framework context); narrowing their scopes would change semantics
        let calibratedSigma = backoffGenerator.sigma
        let sharedRandom = backoffGenerator.random

        var nextSeedIdx: Int64 = 0
        var dispatched: Int64 = 0
        var completed: Int64 = 0
        // cjlint-ignore -end

        while (completed < totalParallel) {
            if (cancelled.load() == 0 &&
                nextSeedIdx < totalParallel &&
                dispatched - completed < poolSize)
            {
                let iterNum = nextSeedIdx + 1 // cjlint-ignore !G.VAR.02 the variable threads state across loop/algorithm iterations (accumulator or framework context); narrowing its scope would change semantics
                let seed = sharedRandom.nextUInt64()
                let iterBackoff = BackoffGenerator(random: Random(seed), sigma: calibratedSigma) // cjlint-ignore !G.VAR.02 the variable threads state across loop/algorithm iterations (accumulator or framework context); narrowing its scope would change semantics
                spawn {
                    // A per-dispatch engine with its own runner: the row
                    // builder reads the runner's actor slot, so concurrent
                    // workers must never share one. runIteration handles
                    // the throws.
                    let worker = StressEngine<S>(ScenarioRunner<S>(scenario), scenario,
                        parallel: false, backoffGenerator: Some(iterBackoff))
                    let r = worker.runIteration(iterNum)
                    resultQueue.add(r)
                }
                dispatched++
                nextSeedIdx++
                continue
            }

            if (completed >= dispatched) {
                break
            }

            let result = resultQueue.remove() // cjlint-ignore !G.VAR.02 the variable threads state across loop/algorithm iterations (accumulator or framework context); narrowing its scope would change semantics
            completed++
            if (cancelled.load() == 0) {
                if (!callback(result, result.iteration)) {
                    cancelled.store(1)
                }
            }
        }
    }
}

/**
 * The PCT engine: strictly sequential iterations (the token protocol
 * requires serialized actors); every iteration is an independent
 * PCT-armed window with its own seed.
 */
internal class PctEngine<S> <: ModeEngine<S> {
    // Per-run seed source, recorded per iteration in the PCTSchedule.
    private let pctSeedRandom: Random = Random()

    internal PctEngine(runner: ScenarioRunner<S>, scenario: ConcurrentScenario<S>) {
        super(runner, scenario)
    }

    public override func run(iterations: Int64, callback: (ScenarioIterationResult, Int64) -> Bool): Unit {
        for (iter in 0..iterations) {
            let iterResult = runIteration(iter) // cjlint-ignore !G.VAR.02 the variable threads state across loop/algorithm iterations (accumulator or framework context); narrowing its scope would change semantics
            if (!callback(iterResult, iter)) {
                return
            }
        }
    }

    // PCT mode.
    //
    // A token protocol with all policy on the Cangjie side: the
    // coordinator (pct_coordinator.cj) hands a single token to one actor
    // at a time, switching at actor operation boundaries, blocking
    // operations and completion; the iteration choreography lives in this
    // package and is driven through `runPctWindow`.
    //
    // Instrumentation is compile-time only: code built with --cj-pct gets
    // a PCT grid point after every atomic operation and its std.sync
    // imports redirected to stdx.unittest.sync, whose wrappers report
    // lock/wait parks to the coordinator via pctSyncEnter/pctSyncExit.
    // The runtime is PCT-free.

    public override func runIterationBody(iteration: Int64, state: S): ScenarioIterationResult { // cjlint-ignore !G.FUN.01 single cohesive algorithm block; splitting it would scatter the invariant across helpers without simplifying any step
        let history = ConcurrentHistory()
        runner.beginActors(state)

        // Seed source: the engine's per-iteration draw, or the scenario's
        // fixed seed (a reproducible single-iteration run — pctSeed).
        let seed = if (let Some(fixed) <- scenario.pctSeed) {
            fixed
        } else {
            pctSeedRandom.nextUInt64()
        }

        let windowReport = runPctWindow(
            config: PctWindowConfig(
                seed: seed,
                pcpBudget: scenario.pcpBudget,
                pcpFireProb: scenario.pcpFireProb,
                starvationThreshold: scenario.starvationThreshold,
                replaySchedule: scenario.replaySchedule,
                switchBound: scenario.switchBound
            ),
            runner: runner
        )

        let deadlockAbort = windowReport.deadlocked
        let schedule = windowReport.schedule

        // A proven wait-for cycle aborted the iteration: this is the
        // diagnosis, not a crash — fail the iteration with the recorded
        // schedule rather than re-throwing.
        if (deadlockAbort) {
            match (windowReport.deadlockDetail) {
                case Some(detail) => println("[PCT] ${detail}")
                case None => println("[PCT] scenario \"${scenario.name}\" iteration ${iteration}: " +
                    "deadlock (wait-for cycle) — iteration aborted, every actor unwound")
            }
        }

        // An actor-level exception (an engine-control failure that unwound
        // an actor at an operation boundary, or an Error the drain's Error
        // bracket converted) fails the whole iteration; in-operation user
        // exceptions never land here (the op wrappers capture them). The
        // deadlock verdict stays authoritative when both apply.
        if (!deadlockAbort) {
            if (let Some(e) <- windowReport.firstException) {
                printPctSeedHint(schedule, iteration)
                return runner.failedIterationResult(iteration, e, pctSchedule: Some(schedule))
            }
        }

        runner.recordActorHistory(history)

        // The deadlock abort keeps its own verdict path (the failed
        // iteration carries the schedule, not a setup row).
        if (deadlockAbort) {
            printPctSeedHint(schedule, iteration)
        }

        // The deadlock abort keeps its own verdict path: no verify tail
        // runs, the failed verdict is the deadlock's.
        var verifyFailed = deadlockAbort
        let consistencyResult: ?ConsistencyValidationResult = if (deadlockAbort) {
            None
        } else {
            let (tailFailed, tailCons) = runner.runValidationTail(state, history, failed: false)
            verifyFailed = tailFailed
            tailCons
        }

        if (verifyFailed && !deadlockAbort) {
            printPctSeedHint(schedule, iteration) // the abort branch printed it already
        }

        ScenarioIterationResult(
            iteration: iteration,
            failedAfter: verifyFailed,
            actorResults: runner.actorResults(),
            consistencyValidation: consistencyResult,
            pctSchedule: Some(schedule)
        )
    }

    // Reproduction hint for a failed PCT iteration. The seed alone
    // re-derives only a deterministic program's schedule (every draw
    // comes from the coordinator's Random(seed)); a wall-clock-dependent
    // one (unmanaged threads, user-spawned futures, waitUntil timeouts)
    // needs replaySchedule, which re-applies the recorded events.
    private func printPctSeedHint(schedule: PCTSchedule, iteration: Int64): Unit {
        println("[PCT] scenario \"${scenario.name}\" iteration ${iteration} failed " +
            "(seed=${schedule.seed}): reproduce with .pctSeed(${schedule.seed}) " +
            "(deterministic schedules; use replaySchedule for guaranteed reproduction)")
    }
}

/**
 * The DPOR engine: one deterministic exploration over the
 * dependency-driven schedule space. The scenario's `iterations` is the
 * schedule budget, and every explored schedule is one iteration — one
 * full scenario lifecycle through the unified iteration wrapper
 * (`runIteration`), numbered by its schedule — delivered to the callback
 * in order. The first failing schedule or the first race stops the
 * exploration, so a failed result is always the last one. The
 * reproduction artifacts, its schedule and the exploration report, ride
 * on it, and on the last result when that one passed: the earlier
 * schedules all passed, and their schedules are of no use. A failed setup
 * carries the report alone: that schedule never ran, so there is none to
 * attach.
 */
internal class DporEngine<S> <: ModeEngine<S> {
    // The exploration state of this run (see DporExploration).
    private var exploration: ?DporExploration<S> = None

    internal DporEngine(runner: ScenarioRunner<S>, scenario: ConcurrentScenario<S>) {
        super(runner, scenario)
    }

    public override func run(iterations: Int64, callback: (ScenarioIterationResult, Int64) -> Bool): Unit {
        let ctx = DporExploration<S>(
            popDriver: DporPopDriver(switchBound: scenario.switchBound,
                sleepChar: scenario.sleepCharMode == Char),
            collector: DporTraceCollector())
        exploration = Some(ctx)

        // The driver thread's own traffic is framework noise: suppress it
        // for the whole exploration (a no-op without an mtrace runtime);
        // the try/finally keeps the depth balanced on a misuse throw.
        suppressBegin()
        try {
            while (ctx.run < iterations && !ctx.stopped) {
                // The driver's next task: a whole pinned node E1·σ (an
                // empty guide for the root window).
                ctx.popTask = None
                match (ctx.popDriver.nextTask()) {
                    case Some(t) =>
                        ctx.popTask = Some(t)
                    case None =>
                        // An empty stack is genuine exhaustion only when no
                        // child was switch-bound pruned and no window was
                        // dropped as diverged (a diverged window never
                        // pushed its children).
                        ctx.exhausted = ctx.popDriver.prunedCount() == 0 && ctx.popDriver.divergedCount() == 0
                        break
                }
                // mtrace lifecycle per window: clean buffers, record
                // during the window only, account for drops (each drop
                // is a potential missed race).
                resetAll()
                setEnabled(true)
                // The sync-key bracket of this schedule's setup opens here,
                // before the setup, and closes at the body's keyBoundary,
                // after the actor composition: the sync objects constructed
                // in between are the STATE phase, carrying window-relative
                // offsets for cross-schedule matching (see PctSyncKey).
                ctx.keyBase = pctSyncKeyCounterNow()
                // One explored schedule is one iteration, the setup under
                // the bracket and the window outside it (fail-fast — see
                // ModeEngine). A failing one ends the exploration, so it
                // is always the last; its own result is the iteration's.
                let iterResult = runIteration(ctx.run)
                // Each result arrives with its own schedule; only the
                // latest keeps it, for the delivery to attach to the last
                // one. The previous schedule passed — a failing one ends
                // the exploration — and its schedule is of no use.
                if (!ctx.results.isEmpty()) {
                    let previous = ctx.results.size - 1
                    ctx.results[previous] = ctx.results[previous].withoutArtifacts()
                }
                ctx.results.add(iterResult)
                if (iterResult.failedAfter) {
                    ctx.stopped = true
                }
            }
        } finally {
            setEnabled(false)
            suppressEnd()
        }

        deliver(ctx, callback)
    }

    // The explored schedules, delivered as the iterations in order (the
    // class doc): the earlier ones without the artifacts, the last one
    // with its schedule and the exploration report. The callback's false
    // stops the delivery, as in the other modes.
    private func deliver(
        ctx: DporExploration<S>,
        callback: (ScenarioIterationResult, Int64) -> Bool): Unit {
        let last = ctx.results.size - 1
        for (i in 0..last) {
            if (!callback(ctx.results[i], i)) {
                return
            }
        }
        if (last >= 0) {
            callback(ctx.results[last].withDporReport(explorationReport(ctx)), last)
        }
    }

    // The exploration's report: how far it got, why it ended, the last
    // executed schedule and the race findings. A failed setup leaves no
    // schedule behind (that one never ran): an empty one stands in.
    private func explorationReport(ctx: DporExploration<S>): DporReport {
        let schedule = match (ctx.lastSchedule) {
            case Some(s) => s
            case None =>
                PCTSchedule(seed: 0u64, actorCount: 0, pcpBudget: 0,
                    events: [],
                    diverged: false, deadlocked: false, pollCount: 0u64, gridPoints: 0u64,
                    starvationSwitches: 0u64, spawnedActors: 0u64, deadlockCycle: None)
        }
        DporReport(
            schedulesExplored: ctx.run,
            exhausted: ctx.exhausted,
            deadlocked: ctx.deadlocked,
            lastSchedule: schedule,
            racePairs: ctx.racePairs.toArray(),
            stoppedOnRace: ctx.stoppedOnRace,
            droppedEvents: ctx.droppedEvents,
            divergedRuns: ctx.popDriver.divergedCount(),
            sleepSkippedRuns: ctx.popDriver.sleepSkippedCount(),
            depthPruned: ctx.popDriver.prunedCount() > 0,
            stats: ctx.popDriver.statsLine())
    }

    public override func runIterationBody(iteration: Int64, state: S): ScenarioIterationResult { // cjlint-ignore !G.FUN.01 single cohesive algorithm block; splitting it would scatter the invariant across helpers without simplifying any step
        let ctx = exploration.getOrThrow() // cjlint-ignore !G.ERR.03 invariant-guarded extraction: run() installs the exploration before the first schedule; None would be a framework bug where throwing is the intended behavior
        let task = ctx.popTask.getOrThrow() // cjlint-ignore !G.ERR.03 invariant-guarded extraction: a preceding isNone()/contains() gate (or the ScenarioBuilder contract, see comment) guarantees Some here; None would be a framework bug where throwing is the intended behavior

        // The sync-key bracket opened in run closes here, after the actor
        // composition and before the window.
        runner.beginActors(state)
        let keyBoundary = pctSyncKeyCounterNow()
        let (report, data) = runDporWindowSingle(
            entries: task.guide,
            collector: ctx.collector,
            starvationThreshold: scenario.starvationThreshold,
            obstructionPolicy: scenario.obstructionPolicy,
            keyBase: ctx.keyBase,
            keyBoundary: keyBoundary,
            runner: runner)
        setEnabled(false)
        ctx.droppedEvents += droppedCount()
        ctx.lastSchedule = Some(report.schedule)
        if (report.deadlocked) {
            // Record it; the race scan below still runs on the partial
            // data. A proven cycle is a first failure like any other: the
            // `failed` verdict below ends the exploration in run() — other
            // branches are not tried.
            ctx.deadlocked = true
        }
        // The race scan runs on every window's own segment data (races are
        // per-execution findings). The first racing schedule stops the
        // exploration, below, once this schedule's outcome is recorded.
        let windowRaces = dporScanRaces(data)
        dporRecordWindowRaces(windowRaces, ctx.raceSeen, ctx.racePairs)
        ctx.popDriver.recordWindow(task, data)
        ctx.run += 1

        if (report.deadlocked) {
            match (report.deadlockDetail) {
                case Some(detail) => println("[DPOR] ${detail}")
                case None => println("[DPOR] scenario \"${scenario.name}\": deadlock " +
                    "(wait-for cycle) in schedule #${ctx.run - 1}")
            }
        }

        let history = ConcurrentHistory()
        runner.recordActorHistory(history)

        // An actor-level exception (see PctEngine) fails the schedule; a
        // deadlocked window skips the tail (its failed verdict is the
        // deadlock's, and the race scan above still ran on the partial
        // data).
        var failed = report.deadlocked || report.firstException.isSome()
        let cons: ?ConsistencyValidationResult = if (report.deadlocked) {
            None
        } else {
            let (tailFailed, tailCons) = runner.runValidationTail(state, history, failed: failed)
            failed = tailFailed
            tailCons
        }

        // A user exception captured as an operation result (see
        // firstUserExceptionOf) also fails the schedule.
        if (runner.userExceptionRecorded()) {
            failed = true
        }

        if (windowRaces.size > 0) {
            ctx.stoppedOnRace = true
            ctx.stopped = true // first race stops the exploration
        }

        // This schedule's own iteration result, delivered by run; the
        // loop reads its failedAfter as the stop signal. An actor-level
        // exception rides as the synthesized failed result, as in PCT.
        if (let Some(e) <- report.firstException) {
            return runner.failedIterationResult(iteration, e, pctSchedule: Some(report.schedule))
        }
        ScenarioIterationResult(
            iteration: iteration,
            failedAfter: failed,
            actorResults: runner.actorResults(),
            consistencyValidation: cons,
            pctSchedule: Some(report.schedule)
        )
    }
}

// The exploration state of one DPOR run: the driver-loop state, every
// explored schedule's iteration result and the exploration's findings.
// DporEngine.run initializes it before the loop and delivers the results
// after; runIterationBody mutates it per schedule. Strictly sequential,
// and the engine lives for exactly one run.
private class DporExploration<S> {
    let popDriver: DporPopDriver
    // One collector for the whole exploration: the GC-move translation
    // map must persist across windows (see DporTraceCollector).
    let collector: DporTraceCollector

    init(popDriver!: DporPopDriver, collector!: DporTraceCollector) {
        this.popDriver = popDriver
        this.collector = collector
    }

    // The driver's current task (the schedule guide being explored).
    var popTask: ?DporPopTask = None
    // The sync-key bracket of the current schedule's setup (see DporEngine).
    var keyBase: Int64 = 0
    var run: Int64 = 0
    var stopped = false
    var exhausted = false
    var deadlocked = false
    var lastSchedule: ?PCTSchedule = None
    var stoppedOnRace = false
    var droppedEvents: UInt64 = 0u64
    let racePairs = ArrayList<DporRacePair>()
    // Race-key dedup of the reported pairs (see dporRecordWindowRaces).
    let raceSeen = HashMap<String, Bool>()
    // Every explored schedule's iteration result, in order; run delivers
    // them, the last one with the artifacts.
    let results = ArrayList<ScenarioIterationResult>()
}
