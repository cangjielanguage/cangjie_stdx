/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 *  * This source file is part of the Cangjie project, licensed under Apache-2.0
 *  * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.unittest.concurrent

import std.collection.ArrayList
import std.collection.HashSet
import std.collection.HashMap
import std.unittest.common.PrettyText

protected class MismatchInfo {
    protected MismatchInfo(
        protected let operation!: OperationInvocation,
        protected let expectedResult!: EquatableObj
    ) {}
}

/**
 * Per-iteration verdict of the consistency validator: was the recorded
 * concurrent history consistent under the chosen `ConsistencyModel`, and
 * if not, why. Produced by `ConsistencyValidator.validate`; the verdict
 * inputs and mismatch internals are private and surface only through
 * `isConsistent`, `report()` and `getMismatchDetails()`.
 */
public class ConsistencyValidationResult {
    protected ConsistencyValidationResult(
        /** Consistency model under which validation was performed. */
        private let consistencyModel!: ConsistencyModel,
        /**
         * The linearization (as a list of operation ids) that reproduced every
         * observed result, if one was found; `None` otherwise.
         */
        private let matchingPermutation!: ?ArrayList<Int64>,
        protected let operationChecks!: Int64,
        protected let prunedBranches!: Int64,
        protected let cacheHits!: Int64,
        protected let history!: ConcurrentHistory,
        protected let partialOrder!: PartialOrder,
        /**
         * Exception that prevented validation from running (e.g. the
         * `Serializability` `n > 10` guard); returned, not thrown, so that a
         * misconfigured scenario does not abort the test runner. Else `None`.
         */
        private let exception!: ?Exception = None, // cjlint-ignore !G.FUN.01 config-carrier primary constructor: named result-fields carried verbatim from the validator; reducing them would fragment the report API
        protected let deadEndPrefix!: Array<Int64> = Array<Int64>(), // cjlint-ignore !G.FUN.01 config-carrier primary constructor: named result-fields carried verbatim from the validator; reducing them would fragment the report API
        protected let deadEndMismatches!: Array<MismatchInfo> = Array<MismatchInfo>() // cjlint-ignore !G.FUN.01 config-carrier primary constructor: named result-fields carried verbatim from the validator; reducing them would fragment the report API
    ) {}
    
    /**
     * `true` iff a sequential re-execution reproducing every observed result
     * was found under the chosen consistency model. `false` is a genuine
     * violation, never a false positive: every legal linearization was tried.
     */
    public prop isConsistent: Bool {
        get() { matchingPermutation.isSome() }
    }
    
    /**
     * Render the one-line verdict for this iteration as a `PrettyText`:
     * `<Model> validation error: <message>` if `exception` is set; otherwise
     * `<Model> - found matching ordering` if `isConsistent`, else
     * `NOT <model> - no valid ordering found`, each followed by `after N
     * operation checks (P branches pruned, C cache hits)`. The statistics
     * let users profile validation cost and spot expensive iterations.
     *
     * @return a `PrettyText` rendering of the one-line verdict
     */
    public func report(): PrettyText {
        if (let Some(e) <- exception) {
            PrettyText("${modelCapitalizedName(consistencyModel)} validation error: ${e.message}")
        } else if (isConsistent) {
            PrettyText("${modelCapitalizedName(consistencyModel)} - found matching ordering after ${operationChecks} operation checks (${prunedBranches} branches pruned, ${cacheHits} cache hits)")
        } else {
            PrettyText("${modelNotName(consistencyModel)} - no valid ordering found after ${operationChecks} operation checks (${prunedBranches} branches pruned, ${cacheHits} cache hits)")
        }
    }

    /**
     * Render the per-actor mismatch table for the deepest dead-end reached
     * during the validation DFS, or `None` when there is nothing to report:
     * the iteration was consistent, `exception` is set, or no dead-end was
     * recorded. The `PrettyText` contains a header with the model's
     * partial-order constraints (e.g. `Ordering: no constraints (all
     * interleavings valid)`) and a `PrettyTable` with one column per actor
     * and one sub-row per level of the partial order. Each cell shows
     * `<opName>: <observed-result>` followed by `✓` (placed at this depth),
     * `≠ <expected> ✗` (no equivalent in any sequential re-execution at
     * this depth), or nothing when the operation is not yet reachable
     * (`-------` barrier or `...` placeholder).
     *
     * @return the mismatch table, or `None` if there is no dead-end to report
     */
    public func getMismatchDetails(): ?PrettyText {
        getMismatchTable()
    }

    protected func getMismatchTable(): ?PrettyText { // cjlint-ignore !G.FUN.01 single cohesive algorithm block (validation/clique construction); splitting it would scatter the invariant across helpers without simplifying any step
        if (deadEndMismatches.isEmpty()) {
            return None
        }

        let prefixSet = HashSet<Int64>()
        for (opId in deadEndPrefix) {
            prefixSet.add(opId)
        }
        let mismatchMap = HashMap<Int64, MismatchInfo>()
        for (m in deadEndMismatches) {
            mismatchMap[m.operation.operationId] = m
        }

        let actorIds = ArrayList<Int64>()
        for (actorId in history.groupByActor().keys()) {
            actorIds.add(actorId)
        }
        actorIds.sort()

        let topoOrder = topologicalSort()

        let cliques = buildCliques(topoOrder)

        let pt = PrettyTable(sep: " ", separateColumnsNames: false, leftAligneAll: true, minColumnWidth: 1)
        for (actorId in actorIds) {
            pt.addColumn("Actor ${actorId}")
        }

        let nextUnshownOpIndex = HashMap<Int64, Int64>()
        for (actorId in actorIds) {
            nextUnshownOpIndex[actorId] = 0
        }

        for (clique in cliques) { // cjlint-ignore !G.FUN.01 nesting mirrors the linear match>for>if structure of the validation/exploration algorithm; each level performs one distinct step with an early exit, so flattening would obscure the flow
            // Group this clique's operations by actor, in per-actor order.
            // A clique (mutually-concurrent operations) may hold several
            // operations of one actor, hence one sub-row per "level" below.
            let opsByActor = HashMap<Int64, ArrayList<OperationInvocation>>()
            for (opId in clique) {
                let actorId = operationActorOf(opId)
                match (history.getInvocation(actorId, operationIndexOf(opId))) {
                    case Some(inv) =>
                        if (!opsByActor.contains(actorId)) {
                            opsByActor[actorId] = ArrayList<OperationInvocation>()
                        }
                        opsByActor[actorId].add(inv)
                    case None => ()
                }
            }

            var maxOps: Int64 = 0
            for (actorId in actorIds) {
                match (opsByActor.get(actorId)) {
                    case Some(list) => if (list.size > maxOps) { maxOps = list.size }
                    case None => ()
                }
            }
            if (maxOps == 0) {
                maxOps = 1
            }

            for (k in 0..maxOps) {
                pt.nextRow()
                for (actorId in actorIds) {
                    let opsForActor = opsByActor.get(actorId) ?? ArrayList<OperationInvocation>()
                    if (k < opsForActor.size) {
                        let inv = opsForActor[k]
                        pt.addCell(formatCell(inv, prefixSet, mismatchMap))
                        nextUnshownOpIndex[actorId] = inv.operationIndex + 1
                    } else {
                        let nextIdx = nextUnshownOpIndex.get(actorId) ?? 0
                        if (nextIdx == 0) {
                            pt.addCell("-------")
                        } else {
                            match (history.getInvocation(actorId, nextIdx)) {
                                case Some(nextInv) =>
                                    var allPred = true
                                    for (opId in clique) {
                                        if (!partialOrder.isPredecessorOf(opId, nextInv.operationId)) {
                                            allPred = false
                                            break
                                        }
                                    }
                                    if (allPred) {
                                        pt.addCell("-------")
                                    } else {
                                        pt.addCell("...")
                                    }
                                case None =>
                                    pt.addCell("-------")
                            }
                        }
                    }
                }
            }
        }

        let result = PrettyText()
        result.append(partialOrder.formatConstraints(consistencyModel))
              .newLine()
              .append(PrettyText.of(pt))
        Some(result)
    }

    private func formatCell(
        inv: OperationInvocation,
        prefixSet: HashSet<Int64>,
        mismatchMap: HashMap<Int64, MismatchInfo>
    ): String {
        let opId = inv.operationId
        if (prefixSet.contains(opId)) {
            "${inv.operationName}: ${inv.result} \u{2713}"
        } else if (let Some(m) <- mismatchMap.get(opId)) {
            "${inv.operationName}: ${inv.result} \u{2260} ${m.expectedResult} \u{2717}"
        } else {
            "${inv.operationName}: ${inv.result}"
        }
    }

    private func topologicalSort(): ArrayList<Int64> {
        let result = ArrayList<Int64>()
        let placed = HashSet<Int64>() // cjlint-ignore !G.VAR.02 the variable threads state across loop/algorithm iterations (accumulator or framework context); narrowing its scope would change semantics
        while (result.size < partialOrder.size) {
            let available = partialOrder.getAvailableOperations(placed)
            if (available.size == 0) {
                break
            }
            for (opId in available) {
                result.add(opId)
                placed.add(opId)
            }
        }
        result
    }

    private func buildCliques(topoOrder: ArrayList<Int64>): ArrayList<ArrayList<Int64>> { // cjlint-ignore !G.FUN.01 single cohesive algorithm block (validation/clique construction); splitting it would scatter the invariant across helpers without simplifying any step
        let heights = computeHeights(topoOrder)
        var maxHeight: Int64 = 0
        for (opId in topoOrder) {
            match (heights.get(opId)) {
                case Some(h) => if (maxHeight < h) { maxHeight = h }
                case None => ()
            }
        }
        if (maxHeight == 0) {
            maxHeight = 1
        }

        let depths = computeDepths(topoOrder) // cjlint-ignore !G.VAR.02 the variable threads state across loop/algorithm iterations (accumulator or framework context); narrowing its scope would change semantics

        let numSlots = maxHeight
        let slots = ArrayList<ArrayList<Int64>>(Array<ArrayList<Int64>>(numSlots, { _ => ArrayList<Int64>() }))

        let actorOps = HashMap<Int64, ArrayList<Int64>>()
        for (opId in topoOrder) {
            let actorId = operationActorOf(opId)
            if (!actorOps.contains(actorId)) {
                actorOps[actorId] = ArrayList<Int64>()
            }
            actorOps[actorId].add(opId)
        }

        for (opId in topoOrder) { // cjlint-ignore !G.FUN.01 nesting mirrors the linear match>for>if structure of the validation/exploration algorithm; each level performs one distinct step with an early exit, so flattening would obscure the flow
            let h = heights.get(opId) ?? 1
            let d = depths.get(opId) ?? 1
            let earliest = h
            var latest = numSlots - d + 1
            if (latest < earliest) {
                latest = earliest
            }

            let actorId = operationActorOf(opId)
            let opsForActor = actorOps.get(actorId) ?? ArrayList<Int64>()
            let isLastOp = opsForActor.size > 0 && opId == opsForActor[opsForActor.size - 1]
            let isOnlyOp = opsForActor.size == 1

            let targetSlot = if (isLastOp && !isOnlyOp) {
                latest
            } else {
                earliest
            }

            var slotIdx = targetSlot
            while (slotIdx >= earliest && slotIdx >= 1) {
                let slot = slots[slotIdx - 1]
                var allConcurrent = true
                for (memberId in slot) {
                    if (!partialOrder.areConcurrent(memberId, opId)) {
                        allConcurrent = false
                        break
                    }
                }
                if (allConcurrent) {
                    slot.add(opId)
                    break
                }
                slotIdx--
            }
            if (slotIdx < earliest || slotIdx < 1) {
                slotIdx = targetSlot
                while (slotIdx <= latest && slotIdx <= numSlots) {
                    let slot = slots[slotIdx - 1]
                    var allConcurrent = true
                    for (memberId in slot) {
                        if (!partialOrder.areConcurrent(memberId, opId)) {
                            allConcurrent = false
                            break
                        }
                    }
                    if (allConcurrent) {
                        slot.add(opId)
                        break
                    }
                    slotIdx++
                }
                if (slotIdx > latest || slotIdx > numSlots) {
                    slots[earliest - 1].add(opId)
                }
            }
        }

        slots
    }

    private func computeHeights(topoOrder: ArrayList<Int64>): HashMap<Int64, Int64> { // cjlint-ignore !G.FUN.01 nesting mirrors the linear match>for>if structure of the validation algorithm; each level performs one distinct step with an early exit, so flattening would obscure the flow
        let heights = HashMap<Int64, Int64>()
        for (opId in topoOrder) { // cjlint-ignore !G.FUN.01 nesting mirrors the linear match>for>if structure of the validation/exploration algorithm; each level performs one distinct step with an early exit, so flattening would obscure the flow
            var maxH: Int64 = 0
            match (partialOrder.getPredecessors(opId)) {
                case Some(preds) =>
                    for (predId in preds) {
                        match (heights.get(predId)) {
                            case Some(h) => if (maxH < h) { maxH = h }
                            case None => ()
                        }
                    }
                case None => ()
            }
            heights[opId] = maxH + 1
        }
        heights
    }

    private func computeDepths(topoOrder: ArrayList<Int64>): HashMap<Int64, Int64> { // cjlint-ignore !G.FUN.01 nesting mirrors the linear match>for>if structure of the validation algorithm; each level performs one distinct step with an early exit, so flattening would obscure the flow
        let depths = HashMap<Int64, Int64>()
        let allOps = partialOrder.operations // cjlint-ignore !G.VAR.02 the variable threads state across loop/algorithm iterations (accumulator or framework context); narrowing its scope would change semantics
        for (i in 0..topoOrder.size) { // cjlint-ignore !G.FUN.01 nesting mirrors the linear match>for>if structure of the validation/exploration algorithm; each level performs one distinct step with an early exit, so flattening would obscure the flow
            let opId = topoOrder[topoOrder.size - 1 - i]
            var maxD: Int64 = 0
            for (otherId in allOps) {
                if (partialOrder.isPredecessorOf(opId, otherId)) {
                    match (depths.get(otherId)) {
                        case Some(d) => if (maxD < d) { maxD = d }
                        case None => ()
                    }
                }
            }
            depths[opId] = maxD + 1
        }
        depths
    }
}
