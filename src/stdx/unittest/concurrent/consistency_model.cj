/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.unittest.concurrent

/**
 * Consistency model used to validate the recorded concurrent history of a
 * scenario. It determines the partial order over operation invocations, and
 * with it which permutations the validator searches for a sequential
 * re-execution that reproduces every observed result. Stronger models
 * validate faster and detect more bugs, but reject more histories, even
 * valid ones from designs that are not sequentially consistent.
 *
 * Hierarchy: `lin.passed ⇒ sc.passed ⇒ ser.passed`, i.e. a history valid
 * under a stronger model is valid under every weaker one.
 */
public enum ConsistencyModel {
    /// Preserves per-actor program order only: operations overlapping in
    /// real time may be reordered in the linearization.
    | SequentialConsistency
    /// Strongest model: preserves per-actor program order *and* cross-thread
    /// real-time happens-before (captured via per-operation vector clocks).
    /// Needed to detect store-buffer and other real-time-ordering bugs.
    | Linearizability
    /// Weakest model: empty partial order, so the validator searches every
    /// permutation. For SUTs whose methods are intentionally not sequentially
    /// consistent (e.g. a `size` that may return a stale or future value).
    | Serializability
    /// Validation disabled: no consistency validator is built (neither the
    /// auto validator that `.reset`/`.withState` would trigger, nor one
    /// registered via `sequentialSpec`); the scenario still runs its
    /// per-iteration reset/state/after/verify cycle. For coverage-style
    /// harnesses on deliberately buggy SUTs, or when per-window re-execution
    /// is too costly.
    | NoValidation
}

protected func modelCapitalizedName(model: ConsistencyModel): String {
    match (model) {
        case SequentialConsistency => "Sequentially consistent"
        case Linearizability => "Linearizable"
        case Serializability => "Serializable"
        case NoValidation => "Not validated"
    }
}

protected func modelNotName(model: ConsistencyModel): String {
    match (model) {
        case SequentialConsistency => "NOT sequentially consistent"
        case Linearizability => "NOT linearizable"
        case Serializability => "NOT serializable"
        case NoValidation => "not validated"
    }
}