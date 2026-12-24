/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.unittest.concurrent

import std.time.DateTime
import std.collection.ArrayList

/**
 * A built, immutable concurrent scenario ready to be executed, produced
 * by `ScenarioBuilder.build()`. Call `run()` to execute it.
 *
 * @param S per-iteration state type; `Unit` for capture-based scenarios
 */
public class ConcurrentScenario<S> {
    protected ConcurrentScenario(
        protected let name!: String,
        protected let threadCount!: Int64,
        protected let iterations!: Int64,
        protected let resetBlock!: ?() -> Unit,
        protected let stateFactory!: ?() -> S,
        protected let actors!: Array<Actor<S>>,
        protected let afterBlock!: ?(S) -> Unit,
        protected let verifyBlock!: ?(S) -> Bool,
        protected let consistencyValidator!: ?ConsistencyValidator = None, // cjlint-ignore !G.FUN.01 config-carrier primary constructor: these named parameters are the ScenarioBuilder's scenario-configuration knobs (each defaulted); reducing or splitting them would fragment the DSL API that the 45-test suite exercises
        protected let consistencyModel!: ConsistencyModel = SequentialConsistency, // cjlint-ignore !G.FUN.01
        protected let parallelIterations!: Bool = false, // cjlint-ignore !G.FUN.01
        protected let testMode!: TestMode = Stress, // cjlint-ignore !G.FUN.01
        protected let pcpBudget!: Int64 = 2, // cjlint-ignore !G.FUN.01
        protected let pcpFireProb!: Float64 = 0.05, // cjlint-ignore !G.FUN.01
        protected let starvationThreshold!: UInt64 = 10_000u64, // cjlint-ignore !G.FUN.01
        // -1 = unbounded; see ScenarioBuilder.switchBound.
        protected let switchBound!: Int64 = -1, // cjlint-ignore !G.FUN.01
        protected let sleepCharMode!: DporSleepCharMode = Char, // cjlint-ignore !G.FUN.01
        protected let obstructionPolicy!: ObstructionPolicy = ThrowObstruction, // cjlint-ignore !G.FUN.01
        protected let replaySchedule!: ?PCTSchedule = None, // cjlint-ignore !G.FUN.01
        protected let pctSeed!: ?UInt64 = None // cjlint-ignore !G.FUN.01
    ) {}

    /**
     * Execute the scenario for the configured number of iterations and
     * return the aggregated result.
     *
     * Early exit: when an iteration
     * fails (`verify` returns `false`, an actor throws, or the history is
     * found inconsistent), no further iterations are dispatched and
     * in-flight results are discarded.
     *
     * @return the executed iterations with the total duration and `passed`
     */
    public func run(): ScenarioResult {
        let executor = ScenarioRunner<S>(this)
        let iterationResults = ArrayList<ScenarioIterationResult>()
        let startTime = DateTime.now()

        // A false return is the early-exit signal described above.
        let callback = { iterResult: ScenarioIterationResult, _: Int64 =>
            iterationResults.add(iterResult)
            iterResult.allSucceeded
        }

        executor.executeIterationsWithCallback(iterations, callback: callback)

        let endTime = DateTime.now()

        ScenarioResult(
            scenarioName: name,
            iterationsExecuted: iterationResults.size,
            iterationResults: iterationResults,
            totalDuration: endTime - startTime
        )
    }
}

/**
 * Entry point of the fluent scenario DSL for stateless, capture-based
 * scenarios: returns a `ScenarioBuilder<Unit>` whose operations ignore the
 * `Unit` state placeholder (a default state factory is pre-registered).
 * Call `.withState<S>(factory)` on it for the typed per-iteration-state API.
 *
 * @param name human-readable scenario name, surfaced in reports and
 *        mismatch tables
 * @return a fresh `ScenarioBuilder<Unit>` for fluent chaining
 */
public func scenario(name: String): ScenarioBuilder<Unit> {
    ScenarioBuilder<Unit>(name).defaultStateFactory({ => () })
}

/**
 * `scenario(name)` with the default name `"unnamed_scenario"`.
 *
 * @return a fresh `ScenarioBuilder<Unit>` for fluent chaining
 */
public func scenario(): ScenarioBuilder<Unit> {
    ScenarioBuilder<Unit>().defaultStateFactory({ => () })
}


protected class Actor<S> {
    protected Actor(
        protected let id!: Int64,
        protected let operations!: Array<(S) -> EquatableObj>,
        protected let operationNames!: Array<String>,
        protected let name!: String
    ) {}
}
