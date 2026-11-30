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
 * Fluent builder for a `ConcurrentScenario<S>`. Obtained from a
 * `scenario(...)` entry point, which pre-registers a `Unit` state
 * factory; a typed scenario starts with `.withState(factory)`. Every
 * fluent method mutates this builder and returns it for chaining, except
 * `withState`, which returns a `ScenarioBuilder<S2>` (a class's type
 * parameter cannot change in place), and `build()`.
 *
 * A valid scenario needs at least one actor and a state factory; `build()`
 * throws `IllegalArgumentException` otherwise.
 *
 * @param S per-iteration state type; `Unit` for capture-based scenarios
 */
public class ScenarioBuilder<S> {
    private var _name: String = "unnamed_scenario"
    private var _iterations: Int64 = 1
    private var _stateFactory: ?() -> S = None
    // True only after withState(factory); the scenario(...) factories
    // pre-register a default factory without setting it. build() keys the
    // auto-validator and parallel-iteration defaults on it.
    private var _stateFactoryExplicit: Bool = false
    // None = auto (parallel iff withState was used); Some = user override.
    private var _parallelIterations: ?Bool = None
    // Mode and PCT/DPOR knobs; Stress is the default mode.
    private var _testMode: TestMode = Stress
    private var _pcpBudget: Int64 = 2
    private var _pcpFireProb: Float64 = 0.05
    private var _starvationThreshold: UInt64 = 10_000u64
    private var _switchBound: Int64 = -1
    private var _sleepCharMode: DporSleepCharMode = Char
    private var _obstructionPolicy: ObstructionPolicy = ThrowObstruction
    private var _replaySchedule: ?PCTSchedule = None
    private var _pctSeed: ?UInt64 = None
    // Not private: the extend ScenarioBuilder<Unit> block below writes
    // them (extensions cannot access private members).
    var _resetBlock: ?() -> Unit = None
    let _actors: ArrayList<Actor<S>> = ArrayList<Actor<S>>()
    var _afterBlock: ?(S) -> Unit = None
    var _verifyBlock: ?(S) -> Bool = None
    private var _consistencyModel: ConsistencyModel = SequentialConsistency
    private var _explicitValidator: ?ConsistencyValidator = None

    /** Unnamed builder; prefer the `scenario(...)` entry points. */
    internal init() {}

    /** Builder pre-seeded with the scenario `name`. */
    internal init(name: String) {
        _name = name
    }

    /**
     * Set the number of iterations the scenario is executed for. See
     * `ConcurrentScenario.run()` for the execution order and the early
     * exit on failure.
     *
     * @param n iteration count, must be `>= 1`
     * @return this builder, for fluent chaining
     * @throws IllegalArgumentException if `n < 1`, or if a replay schedule
     *         is set (a replay runs exactly one iteration)
     */
    public func iterations(n: Int64): ScenarioBuilder<S> {
        if (n < 1) {
            throw IllegalArgumentException("Iteration count must be at least 1.")
        }
        if (_replaySchedule.isSome()) {
            throw IllegalArgumentException(
                "A replay schedule runs exactly one iteration; do not combine replaySchedule(...) with iterations(n > 1)"
            )
        }
        _iterations = n
        this
    }

    /**
     * Select the execution mode: `Stress` (default), `PCT` or `DPOR`; see
     * `TestMode` for what each mode does.
     *
     * PCT and DPOR run one actor at a time (a token protocol), so
     * iterations run sequentially regardless of `parallelIterations`. PCT
     * draws a fresh seed per iteration and records the schedule in
     * `ScenarioResult.pctSchedule`. DPOR is deterministic: `iterations(n)`
     * is the schedule budget, and each explored schedule is one iteration
     * (a full reset/state/verify cycle, delivered as that iteration's
     * result). A failing verify, inconsistent verdict, deadlock or actor
     * exception stops the exploration with that schedule surfaced. Every
     * failed result carries its schedule and the exploration report; when
     * all passed, the last one does (`ScenarioResult.pctSchedule`,
     * `ScenarioResult.dporReport`).
     *
     * Knob scope. PCT only: `priorityChangePoints` (a no-op in DPOR) and
     * `pctSeed`, `replaySchedule` (rejected at `build()` elsewhere). Both
     * PCT and DPOR: `starvationThreshold`, `switchBound`. DPOR only:
     * `sleepCharMode`, `obstructionPolicy` (PCT always fair-yields).
     *
     * @param m execution mode
     * @return this builder, for fluent chaining
     */
    public func mode(m: TestMode): ScenarioBuilder<S> {
        _testMode = m
        this
    }

    /**
     * Set the PCT priority-change-point budget `k` (default 2): PCT finds
     * any bug needing at most `k` scheduling switches within a polynomial
     * number of runs; most real concurrency bugs need `k <= 3`.
     *
     * @param k number of priority change points, must be `>= 0`
     * @return this builder, for fluent chaining
     * @throws IllegalArgumentException if `k < 0`
     */
    public func priorityChangePoints(k: Int64): ScenarioBuilder<S> {
        if (k < 0) {
            throw IllegalArgumentException("Priority change point budget must be >= 0.")
        }
        _pcpBudget = k
        this
    }

    /**
     * Set the probability that a priority-change point fires at each PCT
     * scheduling decision while budget remains (default `0.05`).
     *
     * @param p fire probability in `[0.0, 1.0]`
     * @return this builder, for fluent chaining
     * @throws IllegalArgumentException if `p` is NaN or outside `[0.0, 1.0]`
     */
    internal func pcpFireProbability(p: Float64): ScenarioBuilder<S> {
        // NaN passes the range checks and would make every PCP fire.
        if (p.isNaN() || p < 0.0 || p > 1.0) {
            throw IllegalArgumentException("PCP fire probability must be within [0.0, 1.0].")
        }
        _pcpFireProb = p
        this
    }

    /**
     * Set the grid-starvation threshold (default 10000): after `n`
     * consecutive grid checks without reaching an operation boundary, the
     * iteration switches to fair scheduling (grid points become voluntary
     * yields). This rescues operations that wait for a frozen peer, which
     * would otherwise livelock once the switch budget is spent; raise it
     * for legitimately long atomic-heavy operations. The trigger is
     * event-based (no clocks), so replays reproduce it exactly.
     *
     * @param n consecutive grid-check threshold, must be `>= 1`
     * @return this builder, for fluent chaining
     * @throws IllegalArgumentException if `n < 1`
     */
    public func starvationThreshold(n: UInt64): ScenarioBuilder<S> {
        if (n < 1u64) {
            throw IllegalArgumentException("Starvation threshold must be >= 1.")
        }
        _starvationThreshold = n
        this
    }

    /**
     * Set the maximum number of *voluntary* token switches (preemptions
     * away from a willing holder) in one PCT or DPOR schedule; -1 (the
     * default) means unbounded. Ignored in `Stress` mode.
     *
     * - `PCT` bounds the preemptions at operation boundaries and grid
     *   points, not the priority-change fires (`priorityChangePoints`
     *   bounds those; one fire can cascade into several preemptions).
     *   `k = 0` gives fully serial schedules apart from blocking handoffs.
     *   Forced transfers (an actor parking, waiting or exiting) and
     *   fair-mode anti-starvation yields never count, so schedules stay
     *   live and replays reproduce verbatim.
     * - `DPOR` never plans a schedule with more guided switches than the
     *   bound and prunes the backtrack points that would exceed it (the
     *   depth-bound analogue of the schedule budget). A pruned exploration
     *   reports `DporReport.depthPruned == true` and is not `exhausted`;
     *   raise the bound (or pass -1) for completeness.
     *
     * @param k maximum voluntary switches per schedule, `>= 0`; -1 = unbounded
     * @return this builder, for fluent chaining
     * @throws IllegalArgumentException if `k < -1`
     */
    public func switchBound(k: Int64): ScenarioBuilder<S> {
        if (k < -1) {
            throw IllegalArgumentException("Switch bound must be >= 0 (or -1 for unbounded).")
        }
        _switchBound = k
        this
    }

    /**
     * Set the DPOR sleep-set characterization mode; ignored outside `DPOR`.
     * - `Char` (default) prunes read schedules that would revisit an
     *   already explored Mazurkiewicz class, assuming the scheduler's
     *   dependency model captures all outcome-carrying data flow (e.g.
     *   plain-memory traffic guarded by atomics is not captured and can
     *   conflate distinct outcomes).
     * - `Off` disables sleep-set pruning: complete and sound, at the cost
     *   of exploring the duplicate classes of compatible read schedules.
     *
     * @param m the sleep-set characterization mode
     * @return this builder, for fluent chaining
     */
    public func sleepCharMode(m: DporSleepCharMode): ScenarioBuilder<S> {
        _sleepCharMode = m
        this
    }

    /**
     * Set the DPOR starvation-recovery policy for an operation obstructed
     * by the guided ordering: waiting for a peer the guide never grants.
     * - `ThrowObstruction` (default): the operation ends with
     *   `ObstructionDetectedException`, which unwinds to the per-op capture
     *   and becomes its recorded result. No token moves and no event is
     *   logged, so the schedule stays a pure function of the guide (a fair
     *   yield is guide-foreign and would corrupt the sleep-set bookkeeping).
     * - `YieldFairly`: the iteration switches to fair scheduling (liveness
     *   over schedule purity).
     *
     * @param p the obstruction policy
     * @return this builder, for fluent chaining
     */
    public func obstructionPolicy(p: ObstructionPolicy): ScenarioBuilder<S> {
        _obstructionPolicy = p
        this
    }

    /**
     * Replay a previously recorded PCT schedule instead of exploring a
     * fresh one: the recorded interleaving is reproduced bit-for-bit given
     * the same binary. Forces exactly one iteration.
     *
     * PCT-only: a replay pins one schedule, which would silently cap
     * DPOR's schedule budget or Stress's repetition budget to one run.
     * Schedules containing deadlock-recovery (`Resume`) events are
     * rejected at replay load.
     *
     * @param s schedule recorded by a previous PCT-mode run
     * @return this builder, for fluent chaining
     * @throws IllegalArgumentException at `build()` time when the mode is
     *         not `PCT`
     */
    public func replaySchedule(s: PCTSchedule): ScenarioBuilder<S> {
        _replaySchedule = Some(s)
        _iterations = 1
        this
    }

    /**
     * Fix the PCT seed for the iteration instead of drawing one at random.
     * The seed fully determines the schedule for a given binary; the
     * recorded schedule still lands in `ScenarioResult.pctSchedule`. A
     * failed iteration prints its seed as a reproduction hint (see the
     * README's "Reproduce by seed"); `replaySchedule` is the guaranteed
     * mechanism. Forces one iteration, like `replaySchedule`. PCT-only.
     *
     * @param s the seed recorded in (and replayable from) `PCTSchedule.seed`
     * @return this builder, for fluent chaining
     * @throws IllegalArgumentException at `build()` time when the mode is
     *         not `PCT`
     */
    public func pctSeed(s: UInt64): ScenarioBuilder<S> {
        _pctSeed = Some(s)
        _iterations = 1
        this
    }

    /**
     * Transition this builder to a typed `ScenarioBuilder<S2>` with the
     * given per-iteration state factory; `S2` is inferred from `factory`.
     * After this call `actor`, `actorWithOps`, `verify` and `after` receive
     * the state `S2`. Each iteration and each validator restart calls
     * `factory` for a fresh, isolated SUT instance, so parallel iterations
     * are enabled by default.
     *
     * A `.reset { => ... }` block configured before `withState` carries
     * over (it re-initialises captured shared state and runs before
     * `factory`); everything that receives the state must come after it.
     *
     * @param S2 per-iteration state type, inferred from `factory`
     * @param factory closure producing a fresh `S2` instance per iteration
     * @return a new `ScenarioBuilder<S2>` with this builder's configuration
     * @throws IllegalArgumentException if `withState` was already called,
     *         actors were already added, or `after`, `verify` or
     *         `sequentialSpec` is configured: none can be retyped to `S2`
     */
    public func withState<S2>(factory: () -> S2): ScenarioBuilder<S2> {
        if (_stateFactoryExplicit) {
            throw IllegalArgumentException(
                "withState can only be called once on a scenario builder"
            )
        }
        if (_actors.size > 0) {
            throw IllegalArgumentException(
                "withState must be called before adding actors"
            )
        }
        if (_afterBlock.isSome() || _verifyBlock.isSome()) {
            throw IllegalArgumentException(
                "withState must be called before after/verify blocks are configured " +
                "(their closures receive the previous state type)"
            )
        }
        if (_explicitValidator.isSome()) {
            throw IllegalArgumentException(
                "withState must be called before sequentialSpec " +
                "(the spec's operations receive the previous state type)"
            )
        }
        let newBuilder = ScenarioBuilder<S2>(_name)
        newBuilder._iterations = _iterations
        newBuilder._consistencyModel = _consistencyModel
        newBuilder._stateFactory = Some(factory)
        newBuilder._stateFactoryExplicit = true
        newBuilder._parallelIterations = _parallelIterations
        newBuilder._testMode = _testMode
        newBuilder._pcpBudget = _pcpBudget
        newBuilder._pcpFireProb = _pcpFireProb
        newBuilder._starvationThreshold = _starvationThreshold
        newBuilder._switchBound = _switchBound
        newBuilder._sleepCharMode = _sleepCharMode
        newBuilder._obstructionPolicy = _obstructionPolicy
        newBuilder._replaySchedule = _replaySchedule
        newBuilder._pctSeed = _pctSeed
        // The reset block is state-type-agnostic (() -> Unit): it carries over.
        newBuilder._resetBlock = _resetBlock
        newBuilder
    }

    // Used by the scenario(...) factories: registers the { => () } factory
    // without the explicit flag (see _stateFactoryExplicit).
    func defaultStateFactory(factory: () -> S): ScenarioBuilder<S> {
        _stateFactory = Some(factory)
        this
    }

    /**
     * Select the consistency model for validating the recorded history
     * (default `SequentialConsistency`). `Linearizability` is stricter and
     * costlier per iteration but detects more bugs (e.g. store-buffer
     * effects); `Serializability` searches every permutation and suits
     * SUTs whose methods are intentionally not sequentially consistent.
     *
     * @param model consistency model to use
     * @return this builder, for fluent chaining
     */
    public func consistencyModel(model: ConsistencyModel): ScenarioBuilder<S> {
        _consistencyModel = model
        this
    }

    /**
     * Add a single-op actor named `"actor_<index>"` whose body receives
     * the per-iteration state `S`. Its result or thrown exception is
     * captured via `execResultOf` for comparison with the sequentially
     * re-executed result.
     *
     * @param T result type of the body
     * @param body closure `(S) -> T` performing the operation
     * @return this builder, for fluent chaining
     */
    public func actor<T>(body: (S) -> T): ScenarioBuilder<S> where T <: Equatable<T> {
        _actors.add(Actor<S>(
            id: _actors.size,
            operations: [{ state: S => execResultOf({ => body(state) }) }],
            operationNames: ["op_0"],
            name: "actor_${_actors.size}"
        ))
        this
    }

    /**
     * Same as `actor(body)` but named `name`, which is what mismatch
     * tables and reports show instead of `"actor_<index>"`.
     *
     * @param T result type of the body
     * @param name human-readable actor name
     * @param body closure `(S) -> T` performing the operation
     * @return this builder, for fluent chaining
     */
    public func actor<T>(name: String, body: (S) -> T): ScenarioBuilder<S> where T <: Equatable<T> {
        _actors.add(Actor<S>(
            id: _actors.size,
            operations: [{ state: S => execResultOf({ => body(state) }) }],
            operationNames: ["op_0"],
            name: name
        ))
        this
    }

    /**
     * Add `repeat` copies of a single-op actor named `"actor_<index>"`, all
     * running the same `body` (as in `actor(body)`, called `repeat` times).
     *
     * @param T result type of the body
     * @param repeat number of copies to add, must be `>= 1`
     * @param body closure `(S) -> T` performing the operation
     * @return this builder, for fluent chaining
     * @throws IllegalArgumentException if `repeat < 1`
     */
    public func actor<T>(repeat: Int64, body: (S) -> T): ScenarioBuilder<S> where T <: Equatable<T> {
        if (repeat < 1) {
            throw IllegalArgumentException("Repeat count must be at least 1.")
        }
        for (_ in 0..repeat) {
            this.actor(body)
        }
        this
    }

    /**
     * Add a multi-op actor named `"actor_<index>"` that runs `ops`
     * sequentially in one thread; mismatch tables show each operation's
     * own name.
     *
     * @param ops array of `Operation<S>` to execute in order within one thread
     * @return this builder, for fluent chaining
     */
    public func actorWithOps(ops: Array<Operation<S>>): ScenarioBuilder<S> {
        let wrappedOps = ops.map { op =>
            { state: S => op.executeWrapped(state) }
        }
        let names = ops.map { op => op.name }
        _actors.add(Actor<S>(
            id: _actors.size,
            operations: wrappedOps,
            operationNames: names,
            name: "actor_${_actors.size}"
        ))
        this
    }

    /**
     * Provide an explicit sequential reference implementation. By default
     * the framework re-executes the actors' own operation lambdas against a
     * fresh per-iteration state (auto-spec), which assumes that running
     * them sequentially is itself correct; use this when it is not.
     *
     * @param T reference state type
     * @param createFresh closure producing a fresh `T` per DFS restart
     * @param execute closure `(T, OperationInvocation) -> EquatableObj`
     *        re-executing one operation against the reference state; its
     *        result is compared with the observed one
     * @return this builder, for fluent chaining
     */
    public func sequentialSpec<T>(
        createFresh: () -> T,
        execute: (T, OperationInvocation) -> EquatableObj
    ): ScenarioBuilder<S> {
        let create: () -> Any = { => createFresh() }
        let executeAny: (Any, OperationInvocation) -> EquatableObj = { state, inv =>
            if (let Some(typedState) <- (state as T)) {
                execute(typedState, inv)
            } else {
                EqProxy<Unit>(())
            }
        }
        _explicitValidator = Some(ConsistencyValidator(
            consistencyModel: _consistencyModel,
            createFreshInstance: create,
            reExecuteOperation: executeAny
        ))
        this
    }

    /**
     * Register a post-block that runs once per iteration on the
     * orchestrator thread (T0), after all actor futures are joined and
     * before `verify` and the consistency validator.
     *
     * @param body closure `(S) -> Unit` to run after the parallel part
     * @return this builder, for fluent chaining
     */
    public func after(body: (S) -> Unit): ScenarioBuilder<S> {
        _afterBlock = Some(body)
        this
    }

    /**
     * Register a post-iteration predicate that runs on the orchestrator
     * thread after `after` and before the consistency validator. A
     * `false` return fails the iteration. `verify` is independent of
     * consistency validation: either or both may be used.
     *
     * @param body closure `(S) -> Bool` returning `true` iff the final state
     *        is acceptable
     * @return this builder, for fluent chaining
     */
    public func verify(body: (S) -> Bool): ScenarioBuilder<S> {
        _verifyBlock = Some(body)
        this
    }

    /**
     * Force-enable or force-disable parallel iteration execution. By
     * default it is enabled iff `.withState(factory)` was used (each
     * iteration then owns an isolated SUT instance) and disabled for
     * capture-based scenarios, which share mutable state across
     * iterations.
     *
     * Contract when enabled: reset/after/verify and the actor operation
     * lambdas must be safe to run concurrently across iterations (a fresh
     * isolated SUT per iteration, or an internally thread-safe SUT).
     *
     * @param enabled `true` to force-enable parallel iterations, `false` to
     *        force-disable
     * @return this builder, for fluent chaining
     */
    public func parallelIterations(enabled: Bool): ScenarioBuilder<S> {
        _parallelIterations = Some(enabled)
        this
    }

    /**
     * Finalise the scenario. The auto `ConsistencyValidator` is built only
     * when a fresh isolated state per validator restart exists (a
     * `withState` factory or a `.reset { => ... }` block).
     *
     * @return the built, immutable `ConcurrentScenario<S>`
     * @throws IllegalArgumentException if no actors were added, if no state
     *         factory is set (cannot happen for builders returned by
     *         `scenario(...)`, which pre-register `{ => () }`), or if
     *         `pctSeed`/`replaySchedule` is set outside `PCT` mode
     */
    public func build(): ConcurrentScenario<S> { // cjlint-ignore !G.FUN.01 single cohesive algorithm block; splitting it would scatter the invariant across helpers without simplifying any step
        if (_actors.size == 0) {
            throw IllegalArgumentException("At least one actor is required.")
        }
        if (_stateFactory.isNone()) {
            throw IllegalArgumentException(
                "ScenarioBuilder requires a state factory to be set " +
                "(call .withState(factory) before adding actors, or start " +
                "from scenario(name) and add .withState(factory) first)"
            )
        }

        // pctSeed/replaySchedule pin one schedule, hence one iteration: in
        // the other modes that would silently cap the whole budget.
        let modeIsPct = match (_testMode) {
            case PCT => true
            case _ => false
        }
        if ((_pctSeed.isSome() || _replaySchedule.isSome()) && !modeIsPct) {
            let modeName = match (_testMode) {
                case Stress => "Stress"
                case DPOR => "DPOR"
                case PCT => "PCT"
            }
            throw IllegalArgumentException(
                "pctSeed/replaySchedule configure PCT schedule exploration and are " +
                "rejected in ${modeName} mode (a fixed seed forces exactly one " +
                "iteration — in DPOR that would cap the whole exploration budget; " +
                "use mode(PCT))"
            )
        }

        let threadCount = _actors.size

        // Without a fresh-state source (withState factory or reset block),
        // the validator is skipped: re-execution against un-reset shared
        // state would report spurious failures. NoValidation wins over both.
        let shouldBuildAutoValidator = _stateFactoryExplicit || _resetBlock.isSome()
        let finalValidator: ?ConsistencyValidator = if (let NoValidation <- _consistencyModel) {
            None
        } else if (_explicitValidator.isSome()) {
            _explicitValidator
        } else if (shouldBuildAutoValidator) {
        // cjlint-ignore -start !G.VAR.02 the variables below thread state across loop/algorithm iterations (accumulators or framework context); narrowing their scopes would change semantics
            let actorsArray = _actors.toArray()
            let resetBlock = _resetBlock
            let stateFactoryOpt = _stateFactory
            let createFreshAny: () -> Any = { =>
        // cjlint-ignore -end
                if (let Some(reset) <- resetBlock) {
                    reset()
                }
                // stateFactory is guaranteed Some by the check above.
                match (stateFactoryOpt) {
                    case Some(factory) => factory()
                    case None => ()
                }
            }
            let executeAny: (Any, OperationInvocation) -> EquatableObj = { state, inv =>
                if (let Some(s) <- (state as S)) {
                    let actor = actorsArray[inv.actorId]
                    actor.operations[inv.operationIndex](s)
                } else {
                    EqProxy<Unit>(())
                }
            }
            Some(ConsistencyValidator(
                consistencyModel: _consistencyModel,
                createFreshInstance: createFreshAny,
                reExecuteOperation: executeAny
            ))
        } else {
            None
        }

        // Default: parallel iff withState was used (see parallelIterations).
        let parallelMode = _parallelIterations ?? _stateFactoryExplicit

        ConcurrentScenario<S>(
            name: _name,
            threadCount: threadCount,
            iterations: _iterations,
            resetBlock: _resetBlock,
            stateFactory: _stateFactory,
            actors: _actors.toArray(),
            afterBlock: _afterBlock,
            verifyBlock: _verifyBlock,
            consistencyValidator: finalValidator,
            consistencyModel: _consistencyModel,
            parallelIterations: parallelMode,
            testMode: _testMode,
            pcpBudget: _pcpBudget,
            pcpFireProb: _pcpFireProb,
            starvationThreshold: _starvationThreshold,
            switchBound: _switchBound,
            sleepCharMode: _sleepCharMode,
            obstructionPolicy: _obstructionPolicy,
            replaySchedule: _replaySchedule,
            pctSeed: _pctSeed
        )
    }
}

// Capture-based API for builders returned by scenario(...): the lambdas
// close over shared mutable state and ignore the `Unit` state placeholder.
extend ScenarioBuilder<Unit> {
    /**
     * Register a block that re-initialises the captured shared mutable
     * state. It runs on the orchestrator thread at the start of every
     * iteration and before each permutation-DFS restart, so setting it
     * enables the auto `ConsistencyValidator`.
     *
     * @param body closure `() -> Unit` re-initialising the captured state
     * @return this builder, for fluent chaining
     */
    public func reset(body: () -> Unit): ScenarioBuilder<Unit> {
        _resetBlock = Some(body)
        this
    }

    /**
     * `Unit` overload of `actor(body)`.
     *
     * @param T result type of the body
     * @param body closure `() -> T` performing the operation
     * @return this builder, for fluent chaining
     */
    public func actor<T>(body: () -> T): ScenarioBuilder<Unit> where T <: Equatable<T> {
        _actors.add(Actor<Unit>(
            id: _actors.size,
            operations: [{ _: Unit => execResultOf(body) }],
            operationNames: ["op_0"],
            name: "actor_${_actors.size}"
        ))
        this
    }

    /**
     * `Unit` overload of `actor(name, body)`.
     *
     * @param T result type of the body
     * @param name human-readable actor name
     * @param body closure `() -> T` performing the operation
     * @return this builder, for fluent chaining
     */
    public func actor<T>(name: String, body: () -> T): ScenarioBuilder<Unit> where T <: Equatable<T> {
        _actors.add(Actor<Unit>(
            id: _actors.size,
            operations: [{ _: Unit => execResultOf(body) }],
            operationNames: ["op_0"],
            name: name
        ))
        this
    }

    /**
     * `Unit` overload of `actor(repeat, body)`.
     *
     * @param T result type of the body
     * @param repeat number of copies to add, must be `>= 1`
     * @param body closure `() -> T` performing the operation
     * @return this builder, for fluent chaining
     * @throws IllegalArgumentException if `repeat < 1`
     */
    public func actor<T>(repeat: Int64, body: () -> T): ScenarioBuilder<Unit> where T <: Equatable<T> {
        if (repeat < 1) {
            throw IllegalArgumentException("Repeat count must be at least 1.")
        }
        for (_ in 0..repeat) {
            this.actor(body)
        }
        this
    }

    // actorWithOps is deliberately not redefined here: the generic class's
    // method already accepts the Operation<Unit> values that the simple
    // operation(name, body) factory returns, and a redefinition would be
    // an illegal shadow of it.
    /**
     * `Unit` overload of `after(body)`; the body takes no arguments.
     *
     * @param body closure `() -> Unit` to run after the parallel part
     * @return this builder, for fluent chaining
     */
    public func after(body: () -> Unit): ScenarioBuilder<Unit> {
        _afterBlock = Some({ _: Unit => body() })
        this
    }

    /**
     * `Unit` overload of `verify(body)`; the body takes no arguments.
     *
     * @param body closure `() -> Bool` returning `true` iff the final state
     *        is acceptable
     * @return this builder, for fluent chaining
     */
    public func verify(body: () -> Bool): ScenarioBuilder<Unit> {
        _verifyBlock = Some({ _: Unit => body() })
        this
    }
}
