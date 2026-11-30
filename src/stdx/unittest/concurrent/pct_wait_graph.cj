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
 * The wait-for graph of one PCT iteration — the deadlock DETECTION half
 * of the cycle abort (the abort itself is the coordinator's). An edge
 * X -> Y means "Y must act (release the key, complete the future) before
 * X can proceed" — a necessary condition, which makes a cycle a proof.
 * Edges run from a parked waiter's registration (key + edge kind) to the
 * tracked holders below or to a joined future's owner child; the walk
 * continues only through Waiting actors (anything else will act on its own).
 *
 * LOCK CONTRACT: this class is NOT thread-safe on its own. Every method
 * is called by the coordinator under its lock.
 */

/**
 * The edge semantics of a parked actor's wait, recorded at park time.
 *  - `NoEdge`: no tracked holder is necessary (a condition wait, or a
 *    semaphore acquire — any releaser suffices); the actor may still be
 *    the target of edges, since it can hold keys while parked.
 *  - `HoldExclusive`: one tracked holder blocks the wait (mutex/monitor
 *    acquire, the Mesa re-acquire); `HoldAll`: all of them (ReadWriteLock).
 *  - `JoinFuture`: a mediated join (a retained route with no producer
 *    today); the target is the future's owner child (its `childExit`).
 */
internal enum PctWaitEdgeKind <: Equatable<PctWaitEdgeKind> {
    | NoEdge
    | HoldExclusive
    | HoldAll
    | JoinFuture

    public override operator func ==(other: PctWaitEdgeKind): Bool { // cjlint-ignore !G.OPR.01 parameterless enum: the language requires this manual == to satisfy Equatable<T>; match-based constructor comparison is the only possible implementation

        match ((this, other)) {
            case (NoEdge, NoEdge) => true
            case (HoldExclusive, HoldExclusive) => true
            case (HoldAll, HoldAll) => true
            case (JoinFuture, JoinFuture) => true
            case _ => false
        }
    }
}

internal class PctWaitForGraph {
    // Tracked lock ownership, the holder side of the graph: parallel
    // lists of distinct keys (refEq) and, per key, flat [actor, count]
    // pairs. An acquire the coordinator sees adds a count, a release it
    // sees removes one (the condition wait drops one level), a non-actor
    // release zeroes the key. The tracked set is a subset of the real
    // holders (tryLock/timed acquires are invisible), so every edge is a
    // necessary condition and every detected cycle a true deadlock; the
    // gaps only cost false negatives.
    private let holderKeys = ArrayList<Object>()
    private let holderEntries = ArrayList<ArrayList<Int64>>()

    private let table: PctActorTable

    internal init(table!: PctActorTable) {
        this.table = table
    }

    /** Acquire semantics -> edge kind; a semaphore acquire admits no
     * necessary-condition edge (any releaser suffices). */
    internal func edgeKindFor(semantics: PctAcquireSemantics): PctWaitEdgeKind {
        match (semantics) {
            case Exclusive => HoldExclusive
            case AllHolders => HoldAll
            case AnyReleaser => NoEdge
        }
    }

    // --- Tracked ownership (the holder side) ---

    private func holderIndex(key: Object): Int64 {
        var i: Int64 = 0
        while (i < Int64(holderKeys.size)) {
            if (refEq(holderKeys[i], key)) {
                return i
            }
            i++
        }
        return -1
    }

    /** Record one (reentrant) hold of `key` by actor `me`. */
    internal func holderAdd(key: Object, me: Int64): Unit {
        var idx = holderIndex(key)
        if (idx < 0) {
            holderKeys.add(key)
            holderEntries.add(ArrayList<Int64>())
            idx = Int64(holderKeys.size) - 1
        }
        let entries = holderEntries[idx]
        var j: Int64 = 0
        while (j < Int64(entries.size)) {
            if (entries[j] == me) {
                entries[j + 1] += 1
                return
            }
            j += 2
        }
        entries.add(me)
        entries.add(1)
    }

    /** Drop one hold; zero counts stay in place (holderActors filters them). */
    internal func holderRemove(key: Object, me: Int64): Unit {
        let idx = holderIndex(key)
        if (idx < 0) {
            return
        }
        let entries = holderEntries[idx]
        var j: Int64 = 0
        while (j < Int64(entries.size)) {
            if (entries[j] == me) {
                if (entries[j + 1] > 0) {
                    entries[j + 1] -= 1
                }
                return
            }
            j += 2
        }
    }

    /** Forget every tracked holder of `key` (a non-actor release). */
    internal func holderClear(key: Object): Unit {
        let idx = holderIndex(key)
        if (idx < 0) {
            return
        }
        let entries = holderEntries[idx]
        var j: Int64 = 0
        while (j < Int64(entries.size)) {
            entries[j + 1] = 0
            j += 2
        }
    }

    /** The distinct actors currently tracked as holding `key`. */
    private func holderActors(key: Object): Array<Int64> {
        let res = ArrayList<Int64>()
        let idx = holderIndex(key)
        if (idx >= 0) {
            let entries = holderEntries[idx]
            var j: Int64 = 0
            while (j < Int64(entries.size)) {
                if (entries[j + 1] > 0) {
                    res.add(entries[j])
                }
                j += 2
            }
        }
        return res.toArray()
    }

    // --- The waiter side + the cycle search ---

    // Who must act before parked actor `a` can proceed; empty for NoEdge
    // waits and for untracked or ambiguous holders (the sound cases).
    private func edgeTargets(a: Int64): Array<Int64> {
        if (!table.isWaiting(a)) {
            return []
        }
        let kind = table.waitEdgeOf(a)
        if (kind == NoEdge) {
            return []
        }
        let key = table.waitKeyOf(a) ?? return []
        if (kind == JoinFuture) {
            if (let Some(owner) <- table.liveChildOwner(key)) {
                return [owner]
            }
            return []
        }
        let holders = holderActors(key)
        if (kind == HoldExclusive) {
            if (holders.size == 1) {
                return holders
            }
            return [] // 0 (untracked) or ambiguous: no sound edge
        }
        return holders // HoldAll: every tracked holder must release
    }

    /**
     * The cycle check at park time: does `me`'s fresh wait edge close a
     * cycle back to `me`? A cycle proves a deadlock: every member waits on
     * a necessary action of the next, the only legitimate breakers are the
     * parked members themselves, and timed parks elsewhere hold no key to
     * release — a rogue non-actor unlock is the one pathological exception.
     * Returns the cycle's actor path, starting and ending at `me`.
     */
    internal func detectCycle(me: Int64): ?Array<Int64> { // cjlint-ignore !G.FUN.01 single cohesive algorithm block; splitting it would scatter the invariant across helpers without simplifying any step
        // A self-edge (me waits on a key it holds) is a one-actor cycle;
        // checked before the gate below, which needs another Waiting actor:
        // a lone self-deadlock would else hang unreported.
        for (t in edgeTargets(me)) {
            if (t == me) {
                return Some([me, me])
            }
        }
        // Cheap gate: a cycle needs another Waiting actor with a live edge.
        var anyCandidate = false
        var i: Int64 = 0
        while (i < table.slotCount()) {
            if (i != me && table.isWaiting(i) && table.waitEdgeOf(i) != NoEdge) {
                anyCandidate = true
                break
            }
            i++
        }
        if (!anyCandidate) {
            return None
        }
        // BFS from me's targets; parent[t] is the actor whose edge reached t.
        let parent = Array<Int64>(table.slotCount(), { _ => -1 })
        let seen = Array<Bool>(table.slotCount(), { _ => false }) // cjlint-ignore !G.VAR.02 the variable threads state across loop/algorithm iterations (accumulator or framework context); narrowing its scope would change semantics
        let queue = ArrayList<Int64>()
        for (t in edgeTargets(me)) {
            if (parent[t] == -1) {
                parent[t] = me
                queue.add(t)
            }
        }
        var head: Int64 = 0
        while (head < Int64(queue.size)) {
            let t = queue[head]
            head += 1
            if (seen[t]) {
                continue
            }
            seen[t] = true
            if (!table.isWaiting(t)) {
                continue // Gated/Running/Blocked: it can act, the path is live
            }
            for (s in edgeTargets(t)) {
                if (s == me) {
                    parent[me] = t
                    // Walk t back through the parents to me, then reverse:
                    // the cycle reads me -> ... -> t -> me.
                    let chain = ArrayList<Int64>()
                    var cur = t
                    while (cur != me) {
                        chain.add(cur)
                        cur = parent[cur]
                    }
                    let cycle = ArrayList<Int64>()
                    cycle.add(me)
                    var c: Int64 = Int64(chain.size) - 1
                    while (c >= 0) {
                        cycle.add(chain[c])
                        c -= 1
                    }
                    cycle.add(me)
                    return Some(cycle.toArray())
                }
                if (!seen[s] && parent[s] == -1) {
                    parent[s] = t
                    queue.add(s)
                }
            }
        }
        return None
    }
}
