/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.unittest.concurrent

import std.collection.ArrayList
import std.collection.HashMap
import std.collection.HashSet

/**
 * The POP exploration core: a sequence-based OPTIMAL dynamic partial
 * order reduction with polynomial bookkeeping (Abdulla, Atig, Das,
 * Jonsson, Sagonas, "Parsimonious Optimal Dynamic Partial Order
 * Reduction", CAV 2024) — one explored window per Mazurkiewicz class of
 * the sync-key partial order, up to the duplicate classes the post-hoc
 * block-detection windows still explore.
 *
 * In engine terms one closed segment is one POP event; a RACE is a
 * dependent, different-actor, happens-before-ADJACENT segment pair (Def
 * 5); reversing a race (e, e′) of a recorded window E = E1·e·E2 re-executes
 * E1, then the SCHEDULE σ = e′↓E2 (the events of E2 that happen-before
 * e′, in recorded order, with e′ as the head — Def 4), then continues
 * with the default policy. The parsimony conditions (Defs 6-7) drop
 * reversals that would revisit an explored execution: e must not be
 * inside an embedded schedule, and e′ must be FRESH (a schedule head
 * that every head between e and e′ hb-precedes).
 *
 * POP's recursive Explore(E) is iterative here, over a task stack. One
 * window materializes a whole continuation chain: the pinned prefix (the
 * task's guide) realizes the node E1·σ, the fresh tail is the node's
 * line-13 continuation chain, and races are detected BATCHED, post-run,
 * from the node's last event (the σ head) through the window's end. The
 * batch constructs exactly the σ's the eager recursion would.
 * Decision 0 is the initial release and decision k ≥ 1 closes segment
 * k-1, so a guide has one entry per node segment: entry k pins decision k.
 *
 * The sleep-set characterization (dpor_pop_sschar.cj) is on by default:
 * the line-7 check skips reversal children whose σ would complete a
 * sleeping read schedule, and a fresh-position block (Algorithm 1 line
 * 13, detected post-hoc by the driver's replay) cuts the duplicate tail's
 * race processing and pushes one sibling per blocked candidate (which
 * still runs to completion: complete-and-discard, one wasted window each).
 * ScenarioBuilder.sleepCharMode = Off disables it (complete and sound,
 * exploring the duplicate classes of compatible read schedules).
 */

/**
 * One task of the DFS stack: a POP node E1·σ realized as a pinned
 * decision prefix (`guide`), with the schedule markings of its prefix
 * positions (`marks`: inside an embedded schedule; `heads`: a schedule
 * head — the parsimony conditions are lookups over these), the path's
 * sleep-set expressions (`schedExprs`, kept pristine) and the chain state.
 *
 * `guide` has exactly `guide.size` entries: its length IS the node's
 * event count (E1's segments plus σ's); the fresh tail starts at decision
 * `guide.size`, which closes the schedule head; past the prefix, unmarked.
 *
 * `checkFrom` is the first prefix position the sleep-set block check
 * applies to: a reversal child's prefix is pre-vetted (E1 by the
 * ancestor windows, σ by the line-7 check), so it checks from
 * `guide.size`; a BLOCKED-CONTINUATION sibling pins an unvetted candidate
 * segment, so it checks from the blocked position.
 *
 * `excluded` lists the tried-and-blocked continuation candidates at the
 * chain decision `excludedAt`: each blocked sibling excludes its own
 * actor and inherits the list, so the chain monotonically exhausts the
 * enabled set (the termination argument: POP's line-13 "try the next
 * unblocked enabled event", post-hoc). The list applies ONLY at exactly
 * that decision: an actor never tried at another one must stay a candidate.
 */
internal class DporPopTask {
    internal let guide: Array<DporGuideEntry>
    internal let marks: Array<Bool>
    internal let heads: Array<Bool>
    internal let schedExprs: ArrayList<DporSsEntry> = ArrayList<DporSsEntry>()
    internal let checkFrom: Int64
    internal let excluded: ArrayList<Int64> = ArrayList<Int64>()
    /** The chain decision the exclusions were established at (the
     * blocked segment's start decision); -1 when the list is empty. */
    internal let excludedAt: Int64

    internal init(guide!: Array<DporGuideEntry>, marks!: Array<Bool>, heads!: Array<Bool>,
        checkFrom!: Int64 = -1, excludedAt!: Int64 = -1) {
        this.guide = guide
        this.marks = marks
        this.heads = heads
        if (checkFrom >= 0) {
            this.checkFrom = checkFrom
        } else {
            this.checkFrom = Int64(guide.size)
        }
        this.excludedAt = excludedAt
    }

    /** The exploration root: node ⟨⟩ — an all-fresh default run. */
    internal static func root(): DporPopTask {
        return DporPopTask(
            guide: [],
            marks: [],
            heads: [])
    }
}

/** One collected parsimonious race (the earlier and the second event
 * positions of the recorded window). */
internal struct DporPopRace {
    internal DporPopRace(
        internal let p!: Int64,
        internal let q!: Int64
    ) {}
}

/**
 * The per-window analysis context: the happens-before relation over the
 * window's segments, restricted to NOTABLE segments (those carrying a
 * sync-key note or a spawn-edge endpoint — the only segments that can
 * bound, witness or be bounded by an hb edge; note-less ones never do).
 *
 * hb edges: same-actor pairs (program order), DEPENDENT note pairs
 * (`dporNotesDependent`, POP's same-variable/at-least-one-write rule) and
 * spawn edges. All point forward in recorded order, so hb ⊆ recorded
 * order and the transitive closure stays triangular.
 */
internal class DporPopHb {
    private let n: Int64
    private let segs: ArrayList<DporSegmentData>
    private let notableArr: Array<Bool>
    private let nidx: Array<Int64>
    private let nposArr: ArrayList<Int64>
    // The hb closure over the notable segments as BITSET rows (row tp: bit
    // tq set iff tp →hb tq) and transposed columns. Descending propagation
    // computes the closure in one pass; a bitset AND answers adjacency.
    // The bitset form keeps fair-mode spin-storm windows (~10k notable spin
    // segments) at O(m²/64) words and near-linear time.
    private let hbRows: Array<Array<UInt64>>
    private let hbCols: Array<Array<UInt64>>
    private let words: Int64
    private let nextNotableArr: Array<Int64>

    internal init(data: DporRunData) { // cjlint-ignore !G.FUN.01 single cohesive algorithm block; splitting it would scatter the invariant across helpers without simplifying any step
        n = Int64(data.segments.size)
        segs = data.segments
        notableArr = Array<Bool>(n, { _ => false })
        var j: Int64 = 0
        while (j < n) {
            if (data.segments[j].keyNotes.size > 0) {
                notableArr[j] = true
            }
            j += 1
        }
        // Spawn endpoints are notable even when note-less: the child's
        // first segment sits in hb between the spawner and its later ones.
        let lastSeen = HashMap<Int64, Int64>() // cjlint-ignore !G.VAR.02 the variable threads state across loop/algorithm iterations (accumulator or framework context); narrowing its scope would change semantics
        nextNotableArr = Array<Int64>(n, { _ => -1 })
        var e: Int64 = 0
        while (e < Int64(data.spawnEdges.size)) {
            let edge = data.spawnEdges[e]
            let ps = dporFindSegmentPos(data, edge.spawner, edge.spawnerOrdinal)
            let pc = dporFindSegmentPos(data, edge.child, 0)
            if (ps >= 0) {
                notableArr[ps] = true
            }
            if (pc >= 0) {
                notableArr[pc] = true
            }
            e += 1
        }
        // For note-less x: the next notable segment of its actor — x's
        // only hb exit (backward scan, done before the closure loops).
        j = n - 1
        while (j >= 0) {
            if (notableArr[j]) {
                nextNotableArr[j] = j
                lastSeen.add(segs[j].actor, j)
            } else if (let Some(p) <- lastSeen.get(segs[j].actor)) {
                nextNotableArr[j] = p
            }
            j -= 1
        }
        nidx = Array<Int64>(n, { _ => -1 })
        nposArr = ArrayList<Int64>()
        j = 0
        while (j < n) {
            if (notableArr[j]) {
                nidx[j] = Int64(nposArr.size)
                nposArr.add(j)
            }
            j += 1
        }
        let m = Int64(nposArr.size)
        let wordCount = (m + 63) / 64
        words = wordCount
        hbRows = Array<Array<UInt64>>(m, { _ => Array<UInt64>(wordCount, { _ => 0u64 }) })
        hbCols = Array<Array<UInt64>>(m, { _ => Array<UInt64>(wordCount, { _ => 0u64 }) })
        // Direct edges as bit sets plus out-lists (for the closure pass).
        let outEdges = ArrayList<ArrayList<Int64>>(m, { _ => ArrayList<Int64>() })
        let addEdge = { tp: Int64, tq: Int64 =>
            hbRows[tp][tq / 64] = hbRows[tp][tq / 64] | (1u64 << (tq % 64))
            outEdges[tp].add(tq)
        }
        // Program order: consecutive notable segments of one actor.
        let lastOf = HashMap<Int64, Int64>() // actor -> notable index // cjlint-ignore !G.VAR.02 the variable threads state across loop/algorithm iterations (accumulator or framework context); narrowing its scope would change semantics
        var t: Int64 = 0
        while (t < m) {
            let a = segs[nposArr[t]].actor
            match (lastOf.get(a)) {
                case Some(prev) => addEdge(prev, t)
                case None => ()
            }
            lastOf.add(a, t)
            t += 1
        }
        // Dependence: dependent note pairs in recorded order (same-actor
        // pairs are covered by program order), enumerated per ordered
        // actor pair: a fair-mode spin-storm window's ~10k same-actor
        // spin segments would make an all-pairs scan mostly skips.
        var actorCount: Int64 = 0
        for (seg in segs) {
            if (seg.actor + 1 > actorCount) {
                actorCount = seg.actor + 1
            }
        }
        let byActorIdx = ArrayList<ArrayList<Int64>>(actorCount, { _ => ArrayList<Int64>() })
        t = 0
        while (t < m) {
            byActorIdx[segs[nposArr[t]].actor].add(t)
            t += 1
        }
        var aa: Int64 = 0
        while (aa < actorCount) { // cjlint-ignore !G.FUN.01 nesting mirrors the linear match>for>if structure of the validation/exploration algorithm; each level performs one distinct step with an early exit, so flattening would obscure the flow
            var bb: Int64 = 0
            while (bb < actorCount) {
                if (aa != bb) {
                    for (ta in byActorIdx[aa]) {
                        for (tb in byActorIdx[bb]) {
                            if (ta < tb && dporNotesDependent(
                                    segs[nposArr[ta]].keyNotes, segs[nposArr[tb]].keyNotes)) {
                                addEdge(ta, tb)
                            }
                        }
                    }
                }
                bb += 1
            }
            aa += 1
        }
        e = 0
        while (e < Int64(data.spawnEdges.size)) {
            let edge = data.spawnEdges[e]
            let ps = dporFindSegmentPos(data, edge.spawner, edge.spawnerOrdinal)
            let pc = dporFindSegmentPos(data, edge.child, 0)
            if (ps >= 0 && pc >= 0) {
                addEdge(nidx[ps], nidx[pc])
            }
            e += 1
        }
        // The transitive closure: process notable indices in DESCENDING
        // order — every edge points to a higher index, so each
        // out-neighbor's row is already final; OR it in.
        var tp: Int64 = m - 1
        while (tp >= 0) {
            for (b in outEdges[tp]) {
                var w: Int64 = 0
                while (w < words) {
                    if (hbRows[b][w] != 0u64) {
                        hbRows[tp][w] = hbRows[tp][w] | hbRows[b][w]
                    }
                    w += 1
                }
            }
            tp -= 1
        }
        tp = 0
        while (tp < m) {
            var w: Int64 = 0
            while (w < words) {
                var bits = hbRows[tp][w]
                var base: Int64 = w * 64 // cjlint-ignore !G.VAR.02 the variable threads state across loop/algorithm iterations (accumulator or framework context); narrowing its scope would change semantics
                while (bits != 0u64) {
                    if ((bits & 1u64) == 1u64) {
                        let tq = base
                        hbCols[tq][tp / 64] = hbCols[tq][tp / 64] | (1u64 << (tp % 64))
                    }
                    bits = bits >> 1u64
                    base += 1
                }
                w += 1
            }
            tp += 1
        }
    }

    internal func notable(pos: Int64): Bool {
        return notableArr[pos]
    }

    /** The notable positions in ascending order. */
    internal func notablePositions(): ArrayList<Int64> {
        return nposArr
    }

    /** hb between two notable positions (bitset lookup). */
    internal func hbEdge(a: Int64, b: Int64): Bool {
        let ta = nidx[a]
        let tb = nidx[b]
        return ((hbRows[ta][tb / 64] >> (tb % 64)) & 1u64) == 1u64
    }

    /** hb from any position x (note-less included) to a notable position
     * q, for x < q: a note-less x reaches anything only through its
     * actor's next notable segment; same-actor is program order. Since
     * hb ⊆ recorded order, x ≥ q is never hb; the guard keeps a
     * mis-resolved reference from creating a false happens-before. */
    internal func hbTo(x: Int64, q: Int64): Bool {
        if (notableArr[x]) {
            let ta = nidx[x]
            let tq = nidx[q]
            return ((hbRows[ta][tq / 64] >> (tq % 64)) & 1u64) == 1u64
        }
        if (segs[x].actor == segs[q].actor) {
            if (x >= q) {
                return false // not program order: hb ⊆ recorded order
            }
            return true // program order: x < q
        }
        let nn = nextNotableArr[x]
        if (nn < 0) {
            return false
        }
        let ta = nidx[nn]
        let tq = nidx[q]
        return ((hbRows[ta][tq / 64] >> (tq % 64)) & 1u64) == 1u64
    }

    /** Are notable p and q hb-ADJACENT (no notable r with p →hb r →hb q
     * strictly between)? Every edge points forward in recorded order, so
     * row p's set bits are all > p and column q's all < q: their AND is
     * exactly the set of intermediate witnesses (all-zero iff adjacent).
     * A note-less r never witnesses (spawn endpoints are notable). */
    internal func adjacent(p: Int64, q: Int64): Bool {
        let tp = nidx[p] // cjlint-ignore !G.VAR.02 the variable threads state across loop/algorithm iterations (accumulator or framework context); narrowing its scope would change semantics
        let tq = nidx[q] // cjlint-ignore !G.VAR.02 the variable threads state across loop/algorithm iterations (accumulator or framework context); narrowing its scope would change semantics
        var w: Int64 = 0
        while (w < words) {
            if ((hbRows[tp][w] & hbCols[tq][w]) != 0u64) {
                return false
            }
            w += 1
        }
        return true
    }
}

/** The position of actor's ordinal-th segment in the window, or -1 when
 * absent (an aborted spawner's open segment, for instance). */
internal func dporFindSegmentPos(data: DporRunData, actor: Int64, ordinal: Int64): Int64 {
    var j: Int64 = 0
    while (j < Int64(data.segments.size)) {
        let s = data.segments[j]
        if (s.actor == actor && s.ordinal == ordinal) {
            return j
        }
        j += 1
    }
    return -1
}

/** Does the guide entry faithfully realize the recorded decision? The
 * prefix-replay verification: a mismatch means the window diverged. */
internal func dporGuideMatchesDecision(e: DporGuideEntry, d: DporDecisionData): Bool {
    match (e) {
        case Keep => d.chosen < 0 && d.kind == Switch
        case Strand => d.chosen < 0 && d.kind != Switch
        case Grant(t) => d.chosen == t
    }
}

/** One guide entry rendered for a task signature (see dporTaskSig). */
internal func dporGuideEntryDebugString(e: DporGuideEntry): String {
    match (e) {
        case Keep => "K"
        case Strand => "S"
        case Grant(t) => "G${t}"
    }
}

internal func dporGuideDebugString(entries: Array<DporGuideEntry>): String {
    var s = ""
    for (e in entries) {
        s += dporGuideEntryDebugString(e)
        s += ","
    }
    return s
}

/** The pushed-task signature (S3 duplicate suppression, see
 * DporPopDriver.pushedSigs): the pinned replay, the parsimony markings,
 * the vetting point and the sibling exclusions with their chain anchor —
 * everything that shapes the task's window but the sleep-set expressions. */
internal func dporTaskSig(t: DporPopTask): String {
    var s = dporGuideDebugString(t.guide)
    s += "|"
    for (b in t.marks) {
        if (b) {
            s += "1"
        } else {
            s += "0"
        }
    }
    s += "|"
    for (b in t.heads) {
        if (b) {
            s += "1"
        } else {
            s += "0"
        }
    }
    s += "|"
    s += "${t.checkFrom}"
    s += "|"
    for (x in t.excluded) {
        s += "${x},"
    }
    s += "|"
    s += "${t.excludedAt}"
    return s
}

/**
 * The guide entry that starts a schedule event, given the kind of the
 * decision closing the previous schedule event (or E1's last segment)
 * and that decider's actor:
 *  - an op-boundary close (Switch): same actor → Keep, other → Grant;
 *  - a release close (Unlock/Release/Notify/NotifyAll) leaves the
 *    releaser Gated and competing: Grant either way;
 *  - a fair-yield close: Strand when the next event is the holder's own
 *    (the ordered -1), Grant otherwise;
 *  - a park/exit close (Block/Wait/Done/Complete) leaves the decider
 *    ungrantable, so the entry repeats the PARENT's recorded start
 *    mechanism for the target (see the park/exit branch below).
 */
internal func dporSigmaEntry(prevCloseKind: PctEventKind, prevActor: Int64,
    targetActor: Int64, parentStart: ?DporDecisionData): DporGuideEntry {
    if (prevCloseKind == Switch) {
        if (prevActor == targetActor) {
            return Keep
        }
        return Grant(targetActor)
    }
    if (prevCloseKind == Unlock || prevCloseKind == PctEventKind.Release ||
        prevCloseKind == Notify || prevCloseKind == NotifyAll) {
        return Grant(targetActor)
    }
    if (prevCloseKind == FairYield) {
        if (prevActor == targetActor) {
            return Strand // the holder keeps running
        }
        return Grant(targetActor)
    }
    // A park or exit close: the decider is not grantable, so repeat the
    // PARENT's recorded start mechanism. The same-actor case is NOT
    // special: the waker of a resumed park can be the race's own earlier
    // event e (dropped by σ — an unrealizable branch under the park
    // model); Grant then fails the runtime's isGated validation and
    // abandons the guide cleanly, not hanging on a Strand with gated
    // actors (the park analogue of POP's spin-read alternatives).
    match (parentStart) {
        case Some(d) =>
            if (d.chosen >= 0) {
                // The parent's start granted the target, and replays; the
                // runtime's isGated check is the realizability filter.
                return Grant(targetActor)
            }
            if (d.kind == Switch) {
                // Proven unreachable here; Grant is safe either way.
                return Grant(targetActor)
            }
        case None => ()
    }
    // The parent's start stranded: the quiescence wake produced the target.
    return Strand
}

/**
 * The POP driver: the task-stack DFS over windows. `nextTask` pops the
 * deepest-pending branch; the caller (the DporEngine.run loop) runs the
 * window and returns its `DporRunData`, which `recordWindow` reduces
 * (divergence handling, hb analysis, race scan, one child per reversal).
 * A switch-bound-pruned child is counted: `prunedCount() > 0` reports
 * depthPruned, and exhaustion is reported only when nothing was pruned.
 */
internal class DporPopDriver {
    private let stack = ArrayList<DporPopTask>()
    private let switchBound: Int64
    // Sleep-set characterization kill switch
    // (ScenarioBuilder.sleepCharMode).
    private let sleepChar: Bool
    private var windows: Int64 = 0
    private var racesSeen: Int64 = 0
    private var parsimonious: Int64 = 0
    private var pushed: Int64 = 0
    private var pruned: Int64 = 0
    private var diverged: Int64 = 0
    // Windows salvaged in recordWindow (guide abandoned mid-run).
    private var salvaged: Int64 = 0
    // S3 duplicate suppression: a salvaged window can re-derive tasks the
    // tree already ran (its actual execution may be the parent's order), so
    // every push registers its task signature (dporTaskSig) and a SALVAGED
    // window's duplicate push is skipped — a faithful window's never is.
    private let pushedSigs = HashSet<String>()
    private var dupSkipped: Int64 = 0
    private var maxStack: Int64 = 0
    // Sleep-characterization diagnostics: children skipped by the line-7
    // check, and windows whose fresh tail completed a sleeping schedule.
    private var sleepSkipped: Int64 = 0
    private var sleepBlocked: Int64 = 0
    // Obstruction rescue branches pushed.
    private var rescuePushes: Int64 = 0

    internal init(switchBound!: Int64 = -1, sleepChar!: Bool = true) {
        this.switchBound = switchBound
        this.sleepChar = sleepChar
        stack.add(DporPopTask.root())
    }

    /** Children pruned by the switch bound (never run). */
    internal func prunedCount(): Int64 {
        return pruned
    }

    /** Windows dropped as diverged (determinism-contract violations and
     * structural failures): non-zero means the exploration is incomplete,
     * so it gates the report's `exhausted`. */
    internal func divergedCount(): Int64 {
        return diverged
    }

    /** Child reversals skipped by the line-7 sleep check (sound). */
    internal func sleepSkippedCount(): Int64 {
        return sleepSkipped
    }

    /** A short human-readable state line for reports. */
    internal func statsLine(): String {
        return "schedules=${windows} races=${racesSeen} parsimonious=${parsimonious} " +
            "pushes=${pushed} pruned=${pruned} diverged=${diverged} salvaged=${salvaged} " +
            "dupSkipped=${dupSkipped} maxStack=${maxStack} " +
            "sleepSkipped=${sleepSkipped} sleepBlocked=${sleepBlocked} rescues=${rescuePushes}"
    }

    /** The next task to run, or None when the exploration is exhausted. */
    internal func nextTask(): ?DporPopTask {
        if (Int64(stack.size) == 0) {
            return None
        }
        let t = stack.remove(at: stack.size - 1)
        return Some(t)
    }

    /**
     * Reduce one completed window: verify that the pinned prefix replayed,
     * then scan the parsimonious races of the node and its continuation
     * chain, pushing one child task per reversal.
     *
     * Divergence handling: a window whose guide derailed is SALVAGED, not
     * dropped — the node's data becomes the actual execution: the pinned
     * prefix is everything up to the divergence point (verified against
     * the recorded picks), the rest is fresh tail, and the normal
     * scan/push machinery runs over the recorded data. A misaligned
     * decision log, a failed verification or a run that ended before the
     * pinned prefix did is dropped and counted in `diverged`.
     *
     * The scan starts at the node's last event (the schedule head) or at
     * the divergence point of a salvaged window: races with the second
     * event below it were already processed in the ancestor windows.
     *
     * Phases: collect the races; replay the sleep-set characterization;
     * push the reversal children (Algorithm 1 line 7 skips a reversal
     * whose σ would complete a sleeping read schedule); on a fresh-position
     * block (line 13, post-hoc) push one sibling; push the rescue branches.
     */
    internal func recordWindow(task: DporPopTask, data: DporRunData): Unit { // cjlint-ignore !G.FUN.01 single cohesive algorithm block; splitting it would scatter the invariant across helpers without simplifying any step
        windows += 1
        let L = Int64(task.guide.size)
        let n = Int64(data.segments.size)
        // Data-integrity guard: the decision log must cover every segment.
        // A misaligned log is a recording bug — never salvaged.
        if (Int64(data.decisions.size) < n) {
            diverged += 1
            return
        }
        // The effective task and prefix length: the task itself (faithful
        // window) or the task clamped to the matched prefix (salvaged).
        var effTask = task
        var effL = L
        var salvagedNow = false
        // The divergence point: the first position whose recorded event
        // the guide did not produce ([0, at) matched, [at, n) fresh tail).
        var at: Int64 = -1
        if (data.guideAbandoned) { // cjlint-ignore !G.FUN.01 nesting mirrors the linear match>for>if structure of the validation/exploration algorithm; each level performs one distinct step with an early exit, so flattening would obscure the flow
            // Shape 1 — an entry failed to apply and the guide died: the
            // failed entry's index (guidePos - 1, written by abandonGuide).
            at = data.guideAbandonedAt
            if (at < 0) {
                at = 0
            }
            if (at > L) {
                at = L
            }
            // The applied prefix must still match its entries (the claim
            // the scan and markings rest on) — else a real divergence.
            var k: Int64 = 0
            while (k < at) {
                if (!dporGuideMatchesDecision(task.guide[k], data.decisions[k])) {
                    diverged += 1
                    return
                }
                k += 1
            }
        } else {
            // Faithful-shape window: the run must cover the pinned prefix,
            // else it is a structural failure — dropped, never salvaged.
            if (n < L) {
                diverged += 1
                return
            }
            var k: Int64 = 0
            while (k < L) {
                if (!dporGuideMatchesDecision(task.guide[k], data.decisions[k])) {
                    break
                }
                k += 1
            }
            if (k < L) {
                // Shape 2 — a σ derailed WITHOUT abandonment: an entry was
                // consumed at a differently-shaped decision (a Strand
                // planned for a fair-yield, applied at an op boundary). The
                // first mismatch IS the divergence point: salvage like 1.
                at = k
            }
        }
        if (at >= 0) {
            // The salvage: the node's data becomes the ACTUAL execution.
            // Clamp the task to the matched prefix: past `at` the events
            // are unmarked, unvetted fresh tail. The sleep-set expressions
            // ride along unchanged — their anchors either match the same
            // logical event in the actual trajectory or never inject.
            salvagedNow = true
            salvaged += 1
            let effGuide = Array<DporGuideEntry>(at, { i => task.guide[i] })
            let effMarks = Array<Bool>(at, { i => task.marks[i] })
            let effHeads = Array<Bool>(at, { i => task.heads[i] })
            // The exclusion anchor survives only when the chain decision
            // is inside the matched prefix (at > excludedAt): past the
            // divergence point the decisions are a fresh execution.
            var effExcludedAt: Int64 = -1
            if (at > task.excludedAt) {
                effExcludedAt = task.excludedAt
            }
            let eff = DporPopTask(guide: effGuide, marks: effMarks, heads: effHeads,
                checkFrom: min(task.checkFrom, at), excludedAt: effExcludedAt)
            for (entry in task.schedExprs) {
                eff.schedExprs.add(entry)
            }
            for (x in task.excluded) {
                eff.excluded.add(x)
            }
            effTask = eff
            effL = at
        }
        if (n == 0) {
            return // nothing happened (the degenerate initial-strand window)
        }
        let ctx = DporPopHb(data)
        var qStart: Int64 = 0
        if (salvagedNow) {
            // The fresh tail starts at the divergence point: scan from it.
            qStart = effL
            if (qStart > n - 1) {
                qStart = n - 1
            }
        } else if (effL > 0) {
            qStart = effL - 1 // the node's last event: the schedule head
        }
        // Phase 1: collect the parsimonious races (q descending, p
        // ascending — the push order; per-actor lists merged by cursor).
        let races = ArrayList<DporPopRace>()
        var actorCount: Int64 = 0
        for (seg in data.segments) {
            if (seg.actor + 1 > actorCount) {
                actorCount = seg.actor + 1
            }
        }
        let byActor = ArrayList<ArrayList<Int64>>(actorCount, { _ => ArrayList<Int64>() })
        for (pos in ctx.notablePositions()) {
            byActor[data.segments[pos].actor].add(pos)
        }
        var q: Int64 = n - 1
        while (q >= qStart) { // cjlint-ignore !G.FUN.01 nesting mirrors the linear match>for>if structure of the validation/exploration algorithm; each level performs one distinct step with an early exit, so flattening would obscure the flow
            if (ctx.notable(q)) {
                let qa = data.segments[q].actor // cjlint-ignore !G.VAR.02 the variable threads state across loop/algorithm iterations (accumulator or framework context); narrowing its scope would change semantics
                let cursors = Array<Int64>(actorCount, { _ => 0 }) // cjlint-ignore !G.VAR.02 the variable threads state across loop/algorithm iterations (accumulator or framework context); narrowing its scope would change semantics
                while (true) {
                    var best: Int64 = -1
                    var bestPos: Int64 = -1
                    var c: Int64 = 0
                    while (c < actorCount) {
                        if (c != qa) {
                            let list = byActor[c]
                            let cur = cursors[c]
                            if (cur < Int64(list.size)) {
                                let cand = list[cur]
                                if (q > cand && (best < 0 || bestPos > cand)) {
                                    best = c
                                    bestPos = cand
                                }
                            }
                        }
                        c += 1
                    }
                    if (best < 0) {
                        break
                    }
                    cursors[best] += 1
                    let p = bestPos // cjlint-ignore !G.VAR.02 the variable threads state across loop/algorithm iterations (accumulator or framework context); narrowing its scope would change semantics
                    if (ctx.hbEdge(p, q)) {
                        // Def 5: the adjacent hb edge must be a DEPENDENCE
                        // edge, not only a SPAWN edge — a spawn-only pair
                        // is not a race (its reversal revisits an explored
                        // class through a wasted salvaged window). Same
                        // oracle as the closure, so a pair joined by both
                        // still races.
                        if (ctx.adjacent(p, q) && dporNotesDependent(
                                data.segments[p].keyNotes, data.segments[q].keyNotes)) {
                            racesSeen += 1
                            if (parsimonyOk(effTask, ctx, p, q, effL)) {
                                parsimonious += 1
                                races.add(DporPopRace(p: p, q: q))
                            }
                        }
                    }
                }
            }
            q -= 1
        }
        // Phase 2: replay the sleep-set characterization over the window,
        // snapshotting the state at the races' E1 positions.
        var blockPos: Int64 = -1
        let snaps = HashMap<Int64, ArrayList<DporSsExpr>>()
        // Window-constant characterization inputs, threaded into every push.
        var histFps: Array<UInt64> = []
        var ssCtx: ?DporSsCtx = None
        if (sleepChar) {
            histFps = dporSsHistFps(data)
            let sctx = DporSsCtx(data: data, hb: ctx, histFps: histFps)
            ssCtx = Some(sctx)
            let need = HashMap<Int64, Bool>()
            for (r in races) {
                need.add(r.p, true)
            }
            let state = ArrayList<DporSsExpr>() // cjlint-ignore !G.VAR.02 the variable threads state across loop/algorithm iterations (accumulator or framework context); narrowing its scope would change semantics
            snaps.add(0, dporSsCloneState(state)) // SSChar[⟨⟩] = ∅
            var i: Int64 = 0
            while (i < n) {
                let seg = data.segments[i]
                let ev = DporSsEventView(pos: i, actor: seg.actor, // cjlint-ignore !G.VAR.02 single-use binding whose two-line constructor would make the consuming if-condition unreadable if inlined; the live range is already minimal
                    ordinal: seg.ordinal, histFp: histFps[i], keyNotes: seg.keyNotes)
                // Update before inject (as in pushChild's line-7 check): the
                // head's discard pass must not reach the expressions anchored
                // at this event.
                let res = dporSsProcessEvent(state, ev, sctx) // cjlint-ignore !G.VAR.02 consumed after the injection, which must stay between the update and the check
                dporSsInject(effTask, seg, histFps[i], state)
                if (res == DporSsRes.Sleep && i >= effTask.checkFrom) {
                    blockPos = i
                    break
                }
                if (need.contains(i + 1)) {
                    snaps.add(i + 1, dporSsCloneState(state))
                }
                i += 1
            }
        }
        // Phase 3: the reversal children (the line-7 check first).
        for (r in races) {
            if (blockPos >= 0 && blockPos <= r.q) {
                continue // the duplicate tail's races are not processed
            }
            pushChild(effTask, ctx, data, r.p, r.q, snaps, salvagedNow,
                histFps: histFps, ssCtx: ssCtx)
        }
        // Phase 4: the blocked continuation's sibling.
        if (blockPos >= 0) {
            sleepBlocked += 1
            pushSibling(effTask, data, blockPos, salvagedNow)
        }
        // Phase 5: the obstruction rescue branches — one child per
        // recorded obstruction × gated peer (fair windows record none).
        for (ob in data.obstructions) {
            for (peer in ob.peers) {
                pushRescue(effTask, data, ob.decisionIndex, peer, salvagedNow)
            }
        }
    }

    /**
     * The parsimony conditions (POP Defs 6-7) as lookups over the task's
     * schedule markings and the window's hb: (ii) e (the earlier event)
     * is not inside any embedded schedule; (iii) e′ is fresh — a marked
     * e′ must be a schedule HEAD, and every schedule head between e and
     * e′ must hb-precede e′.
     */
    private func parsimonyOk(task: DporPopTask, ctx: DporPopHb, p: Int64, q: Int64,
        L: Int64): Bool {
        if (p < L && task.marks[p]) {
            return false
        }
        if (q < L && !task.heads[q]) {
            return false
        }
        var r: Int64 = p + 1
        while (r < q) {
            if (r < L && task.heads[r] && !ctx.hbEdge(r, q)) {
                return false
            }
            r += 1
        }
        return true
    }

    /** The E1 guide-prefix synthesis shared by every push: `size` entries
     * (default Keep) whose first `upto` positions replay the recorded
     * decisions — Grant where one granted, Keep at a Switch, else Strand. */
    private func dporGuidePrefix(data: DporRunData, size: Int64,
        upto: Int64): Array<DporGuideEntry> {
        let entries = Array<DporGuideEntry>(size, { _ => Keep })
        var kk: Int64 = 0
        while (kk < upto) {
            let d = data.decisions[kk]
            if (d.chosen >= 0) {
                entries[kk] = Grant(d.chosen)
            } else if (d.kind == Switch) {
                entries[kk] = Keep
            } else {
                entries[kk] = Strand
            }
            kk += 1
        }
        return entries
    }

    /** The switch bound (see ScenarioBuilder.switchBound; per schedule,
     * -1 disables it): a guide whose Grant count exceeds it is pruned. */
    private func exceedsSwitchBound(entries: Array<DporGuideEntry>): Bool {
        if (switchBound < 0) {
            return false
        }
        var grants: Int64 = 0
        for (e in entries) {
            match (e) {
                case Grant(_) => grants += 1
                case _ => ()
            }
        }
        return grants > switchBound
    }

    /** The shared push tail (S3, see pushedSigs): register the signature
     * and push. With `dedup` (a salvaged window) an already-pushed task is
     * skipped. Returns false when skipped (nothing pushed), true when the
     * task is on the stack and `pushed`/`maxStack` were updated. */
    private func pushTask(child: DporPopTask, dedup: Bool): Bool {
        let tsig = dporTaskSig(child)
        if (pushedSigs.contains(tsig)) {
            if (dedup) {
                dupSkipped += 1
                return false
            }
        } else {
            pushedSigs.add(tsig)
        }
        stack.add(child)
        pushed += 1
        if (Int64(stack.size) > maxStack) {
            maxStack = Int64(stack.size)
        }
        return true
    }

    /**
     * Reverse one parsimonious race (e, e′) = (p, q): build σ = e′↓E2 (the
     * hb-predecessors of e′ after e, plus e′), synthesize the child's
     * pinned guide (E1's recorded picks, then one entry per σ event), run
     * the line-7 check (UpdSeq(σ, SSChar[E1]) — a reversal whose σ would
     * complete a sleeping read schedule is skipped: the child never runs),
     * create σ's schedule expressions (MkSchedChar), mark the prefix (E1
     * inherits; the σ block is in-schedule with e′ its head) and push it —
     * unless the guide exceeds the switch bound (pruned).
     */
    private func pushChild(task: DporPopTask, ctx: DporPopHb, data: DporRunData, // cjlint-ignore !G.FUN.01 single cohesive algorithm block; splitting it would scatter the invariant across helpers without simplifying any step
        p: Int64, q: Int64, snaps: HashMap<Int64, ArrayList<DporSsExpr>>,
        dedup: Bool, histFps!: ?Array<UInt64> = None, // cjlint-ignore !G.FUN.01 config-carrier signature: the named parameters are the structured configuration/context of this framework step; bundling them into a struct would only move the count
        ssCtx!: ?DporSsCtx = None): Unit { // cjlint-ignore !G.FUN.01 config-carrier signature: the named parameters are the structured configuration/context of this framework step; bundling them into a struct would only move the count
        // σ = the hb-predecessors of e′ within E2, in order, then e′.
        let sig = ArrayList<Int64>()
        var x: Int64 = p + 1
        while (x < q) {
            if (ctx.hbTo(x, q)) {
                sig.add(x)
            }
            x += 1
        }
        sig.add(q)
        let m = Int64(sig.size)
        let lc = p + m
        // The line-7 check: UpdSeq(σ, SSChar[E1]).
        let newEntries = ArrayList<DporSsEntry>()
        if (sleepChar) {
            var work = ArrayList<DporSsExpr>()
            match (snaps.get(p)) {
                case Some(base) => work = dporSsCloneState(base)
                case None => ()
            }
            // The window-constant inputs from recordWindow (Phase 2); both
            // are Some here exactly when sleepChar is on.
            let hf = histFps.getOrThrow() // cjlint-ignore !G.ERR.03 invariant-guarded extraction: Some is guaranteed here by construction (see the preceding gate); None would be a framework bug where throwing is the intended behavior
        // cjlint-ignore -start !G.VAR.02 the variables below thread state across loop/algorithm iterations (accumulators or framework context); narrowing their scopes would change semantics
            let sctx = ssCtx.getOrThrow() // cjlint-ignore !G.ERR.03 invariant-guarded extraction: Some is guaranteed here by construction (see the preceding gate); None would be a framework bug where throwing is the intended behavior
        // cjlint-ignore -end
            var blocked = false
            var si: Int64 = 0
            while (si < m) {
                let pos = sig[si]
                let seg = data.segments[pos]
                let ev = DporSsEventView(pos: pos, actor: seg.actor, // cjlint-ignore !G.VAR.02 the variable threads state across loop/algorithm iterations (accumulator or framework context); narrowing its scope would change semantics
                    ordinal: seg.ordinal, histFp: hf[pos], keyNotes: seg.keyNotes)
                if (dporSsProcessEvent(work, ev, sctx) == DporSsRes.Sleep) {
                    blocked = true
                    break
                }
                dporSsInject(task, seg, hf[pos], work)
                si += 1
            }
            if (blocked) {
                sleepSkipped += 1
                return
            }
            // MkSchedChar: σ's schedule expressions ride with the child.
            let eSeg = data.segments[p]
            let headSeg = data.segments[q]
            let eEv = DporSsEventView(pos: p, actor: eSeg.actor,
                ordinal: eSeg.ordinal, histFp: hf[p], keyNotes: eSeg.keyNotes)
            let headEv = DporSsEventView(pos: q, actor: headSeg.actor,
                ordinal: headSeg.ordinal, histFp: hf[q], keyNotes: headSeg.keyNotes)
            let newExprs = dporSsMkSchedChar(data, task, hf, p, q, eEv, headEv, sig)
            if (Int64(newExprs.size) > 0) {
                newEntries.add(DporSsEntry(headActor: headSeg.actor,
                    headOrdinal: headSeg.ordinal, headHistFp: hf[q], exprs: newExprs))
            }
        }
        // E1: the recorded picks up to decision p (the one that started e).
        let entries = dporGuidePrefix(data, lc, p)
        // The σ block: entry p + i starts schedule event i.
        var i: Int64 = 0
        while (i < m) {
            let target = data.segments[sig[i]].actor
            if (p + i == 0) {
                entries[0] = Grant(target) // the initial release
            } else {
                var prevSegPos: Int64 = p - 1
                var prevCloseDec = data.decisions[p] // cjlint-ignore !G.VAR.02 the variable threads state across loop/algorithm iterations (accumulator or framework context); narrowing its scope would change semantics
                if (i > 0) {
                    prevSegPos = sig[i - 1]
                    prevCloseDec = data.decisions[sig[i - 1] + 1]
                }
                let prevActor = data.segments[prevSegPos].actor
                var startDec: ?DporDecisionData = None // cjlint-ignore !G.VAR.02 the variable threads state across loop/algorithm iterations (accumulator or framework context); narrowing its scope would change semantics
                if (sig[i] < Int64(data.decisions.size)) {
                    startDec = Some(data.decisions[sig[i]])
                }
                entries[p + i] = dporSigmaEntry(prevCloseDec.kind, prevActor, target, startDec)
            }
            i += 1
        }
        // The guide's Grant count is the pinned prefix's switch count.
        if (exceedsSwitchBound(entries)) {
            pruned += 1
            return
        }
        // E1 inherits the markings; σ is in-schedule with e′ as its head.
        let marks = Array<Bool>(lc, { _ => false })
        let heads = Array<Bool>(lc, { _ => false })
        var j: Int64 = 0
        while (j < p) {
            if (j < Int64(task.marks.size)) {
                marks[j] = task.marks[j]
                heads[j] = task.heads[j]
            }
            j += 1
        }
        var w: Int64 = p
        while (w < lc) {
            marks[w] = true
            w += 1
        }
        heads[lc - 1] = true
        let child = DporPopTask(guide: entries, marks: marks, heads: heads)
        // The child carries the task's expressions plus σ's own.
        for (entry in task.schedExprs) {
            child.schedExprs.add(entry)
        }
        for (entry in newEntries) {
            child.schedExprs.add(entry)
        }
        if (!pushTask(child, dedup)) {
            return
        }
    }

    /**
     * The obstruction rescue branch: the throw at the starvation point
     * marks the DEAD-END branch of the node; this pushes its sibling —
     * the peer grant at the exact grid check, PLANNED like any child
     * (guide-pinned, switch-bounded, deduped), never a fair-mode foreign
     * event. One child per recorded obstruction × gated peer: the
     * recorded picks before the obstruction decision, then Grant(peer),
     * modeling the wall-resolved completion (a peer making the spinner's
     * wait succeed) that the race machinery cannot derive on its own. No
     * line-7 check: it costs at most redundancy, never completeness.
     */
    private func pushRescue(task: DporPopTask, data: DporRunData,
        decisionIndex: Int64, peer: Int64, dedup: Bool): Unit {
        let lc = decisionIndex + 1
        let entries = dporGuidePrefix(data, lc, decisionIndex)
        entries[decisionIndex] = Grant(peer)
        if (exceedsSwitchBound(entries)) {
            pruned += 1
            return
        }
        // The prefix's markings are inherited. The rescue position is
        // marked (a backtrack point: races with p there are skipped,
        // condition (ii)) but NOT a head — heads feed parsimonyOk's
        // hbEdge lookup, which needs a notable position (nidx), and the
        // rescue segment may be note-less. Races with q there are lost.
        let marks = Array<Bool>(lc, { _ => false })
        let heads = Array<Bool>(lc, { _ => false })
        var j: Int64 = 0
        while (j < decisionIndex) {
            if (j < Int64(task.marks.size)) {
                marks[j] = task.marks[j]
                heads[j] = task.heads[j]
            }
            j += 1
        }
        marks[decisionIndex] = true
        let child = DporPopTask(guide: entries, marks: marks, heads: heads) // cjlint-ignore !G.VAR.02 the variable threads state across loop/algorithm iterations (accumulator or framework context); narrowing its scope would change semantics
        for (entry in task.schedExprs) {
            child.schedExprs.add(entry)
        }
        if (!pushTask(child, dedup)) {
            return
        }
        rescuePushes += 1
    }

    /**
     * The blocked continuation's sibling (Algorithm 1 line 13, post-hoc):
     * the default continuation's segment at `blockPos` would complete a
     * sleeping read schedule, so pin the recorded prefix up to the blocked
     * decision (segment j starts at decision j) and grant the next
     * candidate actor from the enabled set, in slot order, skipping the
     * tried-and-blocked ones. The sibling's pinned candidate segment was
     * never vetted: its checkFrom is the blocked position, so its own
     * replay re-checks it. No candidate left — the node is complete
     * (POP's line-13 "∃e ..." fails; the reversal children cover its
     * classes). The exclusions anchor at the blocked decision: inherited
     * only when the block lands at the SAME decision (see DporPopTask).
     */
    private func pushSibling(task: DporPopTask, data: DporRunData, blockPos: Int64, // cjlint-ignore !G.FUN.01 single cohesive algorithm block; splitting it would scatter the invariant across helpers without simplifying any step
        dedup: Bool): Unit {
        let d = blockPos // the blocked segment's start decision
        let dec = data.decisions[d]
        // The blocked segment's start must be redirectable: a recorded
        // grant (chosen ≥ 0) or a holder continue (Switch/FairYield with
        // chosen < 0). A park/exit close with chosen < 0 is the
        // quiescence strand: the virtual-timer wake is not pinnable, so no
        // alternative continuation exists (skip — only optimality is lost).
        if (dec.chosen < 0 && !(dec.kind == PctEventKind.Switch) &&
            !(dec.kind == PctEventKind.FairYield)) {
            return
        }
        let blockedActor = data.segments[blockPos].actor // cjlint-ignore !G.VAR.02 the variable threads state across loop/algorithm iterations (accumulator or framework context); narrowing its scope would change semantics
        // The decision's own actor is grantable only where the runtime can
        // grant it: at its own op boundary (Switch) or after a release;
        // not at a fair yield or park/exit close (not Gated — the runtime's
        // isGated check would abandon the guide).
        let meGrantable = dec.kind == PctEventKind.Switch || // cjlint-ignore !G.VAR.02 the variable threads state across loop/algorithm iterations (accumulator or framework context); narrowing its scope would change semantics
            dec.kind == PctEventKind.Unlock || dec.kind == PctEventKind.Release ||
            dec.kind == PctEventKind.Notify || dec.kind == PctEventKind.NotifyAll
        let enabled = dec.enabled
        // Inherited exclusions apply only at their own chain decision.
        let inheritExclusions = task.excludedAt == d
        var cand: Int64 = -1
        var ei: Int64 = 0
        while (ei < Int64(enabled.size)) {
            let a = enabled[ei]
            var tried = false
            if (a == blockedActor) {
                tried = true
            }
            if (a == dec.from && !meGrantable) {
                tried = true
            }
            if (inheritExclusions) {
                tried ||= task.excluded.contains(a)
            }
            if (a >= 0 && !tried) {
                cand = a
                break
            }
            ei += 1
        }
        if (cand < 0) {
            return // every candidate completes a sleeping schedule
        }
        let entries = dporGuidePrefix(data, d + 1, d)
        // The candidate's start entry: the same synthesis the σ-blocks use
        // (a quiescence close is excluded above).
        if (d == 0) {
            entries[0] = Grant(cand) // the initial release must grant
        } else {
            entries[d] = dporSigmaEntry(dec.kind, data.segments[d - 1].actor, cand, Some(dec))
        }
        if (exceedsSwitchBound(entries)) {
            pruned += 1
            return
        }
        let L = Int64(task.guide.size) // cjlint-ignore !G.VAR.02 the variable threads state across loop/algorithm iterations (accumulator or framework context); narrowing its scope would change semantics
        let marks = Array<Bool>(d + 1, { _ => false })
        let heads = Array<Bool>(d + 1, { _ => false })
        var j: Int64 = 0
        while (j < d + 1) {
            if (j < L) {
                marks[j] = task.marks[j]
                heads[j] = task.heads[j]
            }
            j += 1
        }
        let sib = DporPopTask(guide: entries, marks: marks, heads: heads, checkFrom: d,
            excludedAt: d)
        for (entry in task.schedExprs) {
            sib.schedExprs.add(entry)
        }
        if (inheritExclusions) {
            for (x in task.excluded) {
                sib.excluded.add(x)
            }
        }
        sib.excluded.add(blockedActor)
        if (!pushTask(sib, dedup)) {
            return
        }
    }
}
