/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.unittest.concurrent

/**
 * A named operation a scenario actor runs against the shared per-iteration
 * state `S`. Its `body` returns a type-erased `EquatableObj` (the result
 * or the thrown exception, captured via `execResultOf`) that is compared
 * with the sequentially re-executed result. Build instances with the
 * `operation(...)` factories, which let `body` return `T <: Equatable<T>`;
 * pass them to `ScenarioBuilder.actorWithOps`.
 */
public class Operation<S> {
    Operation(
        let name!: String,
        let body!: (S) -> EquatableObj,
    ) {}

    func executeWrapped(state: S): EquatableObj {
        body(state)
    }
}

/**
 * Construct a stateless `Operation<Unit>` for capture-based scenarios:
 * `body` ignores the `Unit` state placeholder and typically closes over
 * shared mutable state.
 *
 * @param T result type of the body, `T <: Equatable<T>`
 * @param name human-readable name shown in mismatch tables and reports
 * @param body closure that performs the operation, ignoring the `Unit` state
 * @return a named `Operation<Unit>` ready to be added to a scenario actor
 */
public func operation<T>(name: String, body: () -> T): Operation<Unit> where T <: Equatable<T> {
    Operation<Unit>(name: name) { _: Unit => execResultOf(body) }
}

/**
 * Construct a state-aware `Operation<S>`: `body` receives the
 * per-iteration state `S` (produced fresh by `ScenarioBuilder.withState`).
 *
 * @param T result type of the body, `T <: Equatable<T>`
 * @param S per-iteration state type
 * @param name human-readable name shown in mismatch tables and reports
 * @param body closure that performs the operation, receiving the state `S`
 * @return a named `Operation<S>` ready to be added to a scenario actor
 */
public func operation<T, S>(name: String, body: (S) -> T): Operation<S> where T <: Equatable<T> {
    Operation<S>(name: name) { state: S => execResultOf({ => body(state) }) }
}


/**
 * Stride of the `operationId` encoding: each actor's operation indices
 * occupy their own 2^32-wide id band, so ids stay unique unless an actor
 * has 2^32 operations, and the actor/index split decodes by division and
 * modulo.
 */
internal const OPERATION_ID_STRIDE: Int64 = 4294967296

/**
 * The unique, decodable id of one operation invocation: the actor's band
 * plus the operation's index. Overflow must fail loudly, because an id
 * collision corrupts consistency validation silently.
 *
 * @throws IllegalArgumentException if the id is outside the encodable
 *         range (a negative actor or index, or a band past `Int64`)
 */
internal func encodeOperationId(actorId: Int64, operationIndex: Int64): Int64 {
    if (actorId < 0 || actorId > Int64.Max / OPERATION_ID_STRIDE ||
        operationIndex < 0 || operationIndex >= OPERATION_ID_STRIDE) {
        throw IllegalArgumentException("operation id out of encodable range: " +
            "actor ${actorId}, operation ${operationIndex}.")
    }
    return actorId * OPERATION_ID_STRIDE + operationIndex
}

internal func operationActorOf(operationId: Int64): Int64 {
    return operationId / OPERATION_ID_STRIDE
}

internal func operationIndexOf(operationId: Int64): Int64 {
    return operationId % OPERATION_ID_STRIDE
}

/**
 * Recorded form of one operation execution, captured by the framework as
 * actors run: what ran (actor, operation index, name), what it returned
 * (type-erased, so exceptions and arbitrary equatable values compare) and,
 * for `Linearizability`, the vector-clock snapshots at invocation and
 * response, which derive cross-thread happens-before edges.
 *
 * Normally constructed by `ScenarioRunner`. To validate a hand-built
 * history, use `newOperationInvocation` from the test-helper package
 * `stdx.concurrent_test_util` in the cangjie_test repo.
 */
public class OperationInvocation {
    protected OperationInvocation(
        /** Actor that executed this operation (zero-based, in actor order). */
        public let actorId!: Int64,
        /** Index within the actor's operation list (zero-based). */
        public let operationIndex!: Int64,
        /** Name of the operation, taken from `Operation.name`. */
        public let operationName!: String,
        /** Type-erased result: the value or the captured exception. */
        public let result!: EquatableObj,
        let invocationVC!: ?Array<Int64> = None,
        let responseVC!: ?Array<Int64> = None
    ) {}

    prop operationId: Int64 {
        get() { encodeOperationId(actorId, operationIndex) }
    }
}
