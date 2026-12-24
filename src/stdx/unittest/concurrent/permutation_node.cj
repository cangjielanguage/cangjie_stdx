/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 *  * This source file is part of the Cangjie project, licensed under Apache-2.0
 *  * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.unittest.concurrent

import std.sync.AtomicOptionReference

// Immutable snapshot of a node's children, published by copy-on-write in
// PermutationNode.ensureChild. It is a class, not an Array, because
// AtomicOptionReference requires T <: Object.
class ChildSnapshot {
    let items: Array<PermutationNode>
    init(items: Array<PermutationNode>) { this.items = items }
}

// Node of the cross-iteration memoisation tree shared by ConsistencyValidator:
// it caches, across (possibly concurrent) validate() calls, the sequential
// re-execution result of an operation applied to a given prefix. Children
// use a copy-on-write snapshot, not a ConcurrentHashMap: nodes have 1-8
// children, the tree only grows (reads dominate) and empty nodes cost nothing.
protected class PermutationNode {
    public PermutationNode(
        public let operation!: ?Int64,
        public let depth!: Int64
    ) {}

    private let children: AtomicOptionReference<ChildSnapshot> = AtomicOptionReference<ChildSnapshot>()

    protected let cachedResult: AtomicOptionReference<EquatableObj> = AtomicOptionReference<EquatableObj>()

    /**
     * Return the child node for `opId`, creating it (and publishing the
     * grown snapshot) if absent. Readers scan a snapshot that is never
     * mutated after publication, writers build the new one fully before
     * the CAS, and the CAS loser retries — no duplicates, no gaps.
     *
     * @throws Exception on an internal invariant break (unreachable in
     *         correct usage).
     */
    public func ensureChild(opId: Int64): PermutationNode {
        while (true) {
            let currentOpt = children.load()
            if (let Some(snapshot) <- currentOpt) {
                let child = snapshot.items.iterator().filter{ it => it.operation == Some(opId) }.next()
                if (let Some(child) <- child) {
                    return child
                }
            }
            let candidate = PermutationNode(operation: Some(opId), depth: depth + 1)
            let newSnapshot = match (currentOpt) { // cjlint-ignore !G.VAR.02 the variable threads state across loop/algorithm iterations (accumulator or framework context); narrowing its scope would change semantics
                case Some(snapshot) =>
                    let oldItems = snapshot.items
                    let newArr = Array<PermutationNode>(oldItems.size + 1, repeat: candidate)
                    for (i in 0..oldItems.size) {
                        newArr[i] = oldItems[i]
                    }
                    ChildSnapshot(newArr)
                case None =>
                    ChildSnapshot(Array<PermutationNode>(1, repeat: candidate))
            }
            // Lost CAS: another writer published first; the retry rescans.
            if (children.compareAndSwap(currentOpt, Some(newSnapshot))) {
                return candidate
            }
        }
        throw Exception("unreachable: while(true) never exits")
    }
}
