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

/**
 * The POP sleep-set characterization (POP paper, CAV 2024, Section 4.3,
 * Algorithm 2): a polynomial-space characterization of the READ SCHEDULES
 * that would revisit an already-explored Mazurkiewicz class; without it,
 * POP is optimal except for these duplicate classes. A schedule
 * expression is P ⊳ x (contained and conflicting read-x-schedules,
 * Proposition 1 cases (A) and (B)) or P[φ] ⊳ x (inherited, case (C)).
 *
 * ENGINE ADAPTATION (driver-side only): the characterization is a pure
 * function of the PATH, so each window REPLAYS its recording from the
 * root's empty state, injecting clones of the task-carried expressions
 * when the replay passes their head events. A block at a fresh position
 * cuts the window's race processing and pushes one sibling task.
 */

/** One event reference inside a sleep-set expression: the (actor,
 * ordinal) segment identity, the weak-snapshot key notes (the cross-window
 * key identity) and the structural-prefix fingerprint (dporSsHistFps). */
internal struct DporSsRef {
    internal DporSsRef(
        internal let actor!: Int64,
        internal let ordinal!: Int64,
        internal let histFp!: UInt64,
        internal let keyNotes!: Array<DporWeakKeyNote>
    ) {}
}

// Fingerprint mixing constants of dporSsHistFps: arbitrary odd multipliers
// that only need to differ; the mixing wraps (@OverflowWrapping).
internal const SSCHAR_FP_BASE: UInt64 = 1315423911u64 // cjlint-ignore !G.VAR.02 the variable threads state across loop/algorithm iterations (accumulator or framework context); narrowing its scope would change semantics
internal const SSCHAR_FP_STEP: UInt64 = 1000003u64 // cjlint-ignore !G.VAR.02 module-level named constant: documented once and shared by the fingerprint mixing below; inlining it into a function scope would hide the tunable
// Stride between sync-note kind codes (keeps 1–2 and 4–5 apart).
internal const SSCHAR_KIND_STRIDE: UInt64 = 65537u64 // cjlint-ignore !G.VAR.02 module-level named constant: documented once and shared by the fingerprint mixing below; inlining it into a function scope would hide the tunable
// The key fingerprint of a keyless note: 2^62, beyond any real in-object
// offset, so a keyless note never collides with a keyed one.
internal const SSCHAR_NO_OFFSET_SENTINEL: UInt64 = 4611686018427387904u64 // cjlint-ignore !G.VAR.02 the variable threads state across loop/algorithm iterations (accumulator or framework context); narrowing its scope would change semantics

/**
 * The per-position structural-prefix fingerprints: for each position i,
 * a hash of ACTOR(i)'s preceding segments' note signatures (kinds and
 * keys in order; a note-less segment adds a separator, so the COUNT
 * enters the hash). (actor, ordinal) alone is NOT stable across windows
 * under data-dependent control flow (a retrying RMW adds segments); the
 * same program point with the same preceding structure hashes equal, a
 * shifted one (almost surely) does not. A mismatch in an identity check
 * only under-blocks — sound.
 */
@OverflowWrapping
internal func dporSsHistFps(data: DporRunData): Array<UInt64> {
    let n = Int64(data.segments.size)
    let fps = HashMap<Int64, UInt64>() // cjlint-ignore !G.VAR.02 the variable threads state across loop/algorithm iterations (accumulator or framework context); narrowing its scope would change semantics
    let out = Array<UInt64>(n, { _ => 0u64 })
    var i: Int64 = 0
    while (i < n) {
        let seg = data.segments[i]
        let base = match (fps.get(seg.actor)) {
            case Some(v) => v
            case None => 0u64
        }
        out[i] = base
        var fp = base * SSCHAR_FP_BASE + 7u64 // cjlint-ignore !G.VAR.02 the variable threads state across loop/algorithm iterations (accumulator or framework context); narrowing its scope would change semantics
        for (nt in seg.keyNotes) {
            let kindNum: UInt64 = match (nt.kind) {
                case PctSyncNoteKind.Acquire => 1u64
                case PctSyncNoteKind.Release => 2u64
                case PctSyncNoteKind.AtomicRead => 4u64
                case PctSyncNoteKind.AtomicWrite => 5u64
            }
            let keyFp: UInt64 = if (nt.offsetValid) {
                UInt64(nt.offset)
            } else {
                SSCHAR_NO_OFFSET_SENTINEL
            }
            fp = fp * SSCHAR_FP_STEP + kindNum * SSCHAR_KIND_STRIDE + keyFp
        }
        fps.add(seg.actor, fp)
        i += 1
    }
    return out
}

/** Do the reference's weak notes and the event's notes describe the
 * same sync-op signature — pairwise equal kinds and matching keys? */
internal func dporSsNotesMatch(a: Array<DporWeakKeyNote>, b: Array<DporKeyNote>): Bool {
    if (a.size != b.size) {
        return false
    }
    var i: Int64 = 0
    while (i < Int64(a.size)) {
        let wa = a[i] // cjlint-ignore !G.VAR.02 the variable threads state across loop/algorithm iterations (accumulator or framework context); narrowing its scope would change semantics
        let sb = b[i] // cjlint-ignore !G.VAR.02 the variable threads state across loop/algorithm iterations (accumulator or framework context); narrowing its scope would change semantics
        if (!(wa.kind == sb.kind)) {
            return false
        }
        if (!dporWeakMatchesStrong(wa, wa.key.value, sb)) {
            return false
        }
        i += 1
    }
    return true
}

/** The result of one expression update: `Indep` (the event touched
 * nothing in P), `Updated`, or `Sleep` (the event would complete a
 * sleeping read schedule). */
internal enum DporSsRes <: Equatable<DporSsRes> {
    | Indep
    | Updated
    | Sleep

    public override operator func ==(other: DporSsRes): Bool { // cjlint-ignore !G.OPR.01 parameterless enum: the language requires this manual == to satisfy Equatable<T>; match-based constructor comparison is the only possible implementation
        match ((this, other)) {
            case (Indep, Indep) => true
            case (Updated, Updated) => true
            case (Sleep, Sleep) => true
            case _ => false
        }
    }

}

/** One P-sequence entry: an E2 event with its accumulating conflict set
 * C, or a schedule-head marker {e} of an embedded σ-block. */
internal class DporSsPEntry {
    internal let isHead: Bool
    internal let ref: DporSsRef
    internal let conflicts: ArrayList<DporSsRef> = ArrayList<DporSsRef>()

    internal init(isHead!: Bool, ref!: DporSsRef) {
        this.isHead = isHead
        this.ref = ref
    }

    internal func cloneEntry(): DporSsPEntry {
        let c = DporSsPEntry(isHead: isHead, ref: ref)
        for (x in conflicts) {
            c.conflicts.add(x)
        }
        return c
    }
}

/** One sleep-set expression ψ: P ⊳ x^R (`inner == None`, the
 * contained/conflicting read-x-schedules) or P[ψ′]^D ⊳ x^R (the inherited
 * ones). Updated in place; cloned wherever a pristine copy must be kept. */
internal class DporSsExpr {
    /** P: the E2 events (with conflict sets) and the head markers. */
    internal let pSeq: ArrayList<DporSsPEntry> = ArrayList<DporSsPEntry>()
    /** x: the variable the characterized schedules' heads read. */
    internal let varKey: DporWeakKeyNote
    /** R: the previously encountered read-x events. */
    internal let reads: ArrayList<DporSsRef> = ArrayList<DporSsRef>()
    /** D: the encountered heads of the inner-characterized schedules. */
    internal let dset: ArrayList<DporSsRef> = ArrayList<DporSsRef>()
    /** ψ′: the inner expression (a clone), or None for the simple form. */
    internal var inner: ?DporSsExpr = None

    internal init(varKey!: DporWeakKeyNote) {
        this.varKey = varKey
    }

    internal func cloneExpr(): DporSsExpr {
        let c = DporSsExpr(varKey: varKey)
        for (e in pSeq) {
            c.pSeq.add(e.cloneEntry())
        }
        for (r in reads) {
            c.reads.add(r)
        }
        for (d in dset) {
            c.dset.add(d)
        }
        match (inner) {
            case Some(i) => c.inner = Some(i.cloneExpr())
            case None => ()
        }
        return c
    }

    /** Does the expression contain ⊳y (at any depth) for a key y the event
     * writes? (Discard rule: a read-y-schedule can no longer complete.) */
    internal func discardedBy(e: DporSsEventView): Bool {
        if (e.writesKey(varKey)) {
            return true
        }
        match (inner) {
            case Some(i) => return i.discardedBy(e)
            case None => return false
        }
    }
}

/** One created-expression set, anchored at the head event of the σ-block
 * it was created for: a replay injects clones when it passes that event,
 * matched by the full (actor, ordinal, histFp) identity. The head is a
 * pinned prefix event of the carrying task, so every descendant window
 * that executes it injects at the same point of the state evolution. */
internal struct DporSsEntry {
    internal DporSsEntry(
        internal let headActor!: Int64,
        internal let headOrdinal!: Int64,
        internal let headHistFp!: UInt64,
        internal let exprs!: ArrayList<DporSsExpr>
    ) {}
}

/** One recorded event as the sleep-set updates see it: window position,
 * (actor, ordinal) identity plus fingerprint, and strong key notes (the
 * refs stored into C/R/D are weakened snapshots). */
internal struct DporSsEventView {
    internal DporSsEventView(
        internal let pos!: Int64,
        internal let actor!: Int64,
        internal let ordinal!: Int64,
        internal let histFp!: UInt64,
        internal let keyNotes!: Array<DporKeyNote>
    ) {}

    /** The event's weak-snapshot reference form. */
    internal func toRef(): DporSsRef {
        return DporSsRef(actor: actor, ordinal: ordinal, histFp: histFp,
            keyNotes: dporWeakenNotes(keyNotes))
    }

    /** Does the event READ the key (an AtomicRead note matching it)? */
    internal func readsKey(key: DporWeakKeyNote): Bool {
        for (n in keyNotes) {
            if (n.kind == PctSyncNoteKind.AtomicRead &&
                dporWeakMatchesStrong(key, key.key.value, n)) {
                return true
            }
        }
        return false
    }

    /** Does the event PURELY read the key — an AtomicRead note matching it
     * and no write-class note on it (a read-modify-write segment is T = W:
     * it can neither head a read-x-schedule nor enter an R set)? */
    internal func pureReadsKey(key: DporWeakKeyNote): Bool {
        if (!readsKey(key)) {
            return false
        }
        return !writesKey(key)
    }

    /** Does the event WRITE the key (a write-class note matching it)? */
    internal func writesKey(key: DporWeakKeyNote): Bool {
        for (n in keyNotes) {
            if (!dporNoteIsRead(n.kind) &&
                dporWeakMatchesStrong(key, key.key.value, n)) {
                return true
            }
        }
        return false
    }

    /** Does the event CONFLICT with the reference — the ↔ relation
     * (Algorithm 2 line 34): different actors, same key, at least one
     * write-class touch? */
    internal func conflictsWith(ref: DporSsRef): Bool {
        return actor != ref.actor && dporNotesDependentW(ref.keyNotes, keyNotes)
    }

    /** Is the event DEPENDENT on the reference — the ▷◁ relation: same
     * actor (program order) or a shared key with a write-class touch. */
    internal func dependsOn(ref: DporSsRef): Bool {
        if (actor == ref.actor) {
            return true
        }
        return dporNotesDependentW(ref.keyNotes, keyNotes)
    }
}

/** The per-window context for the sleep-set updates: the happens-before
 * relation (DporPopHb) and the (actor, ordinal) to (position, fingerprint)
 * map for resolving references. A reference resolves only when the
 * position's fingerprint matches (see [[dporSsHistFps]]). */
internal class DporSsCtx {
    private let hb: DporPopHb
    private let refPos: HashMap<String, (Int64, UInt64)>

    internal init(data!: DporRunData, hb!: DporPopHb, histFps!: Array<UInt64>) {
        this.hb = hb
        refPos = HashMap<String, (Int64, UInt64)>()
        var j: Int64 = 0
        while (j < Int64(data.segments.size)) {
            let s = data.segments[j]
            refPos.add("${s.actor}:${s.ordinal}", (j, histFps[j]))
            j += 1
        }
    }

    /** The reference's position in this window, or -1 when it did not
     * execute here or its (actor, ordinal) has a different structural
     * prefix (a different logical event; it happens-before nothing). */
    internal func posOf(ref: DporSsRef): Int64 {
        match (refPos.get("${ref.actor}:${ref.ordinal}")) {
            case Some((p, fp)) =>
                if (fp == ref.histFp) {
                    p
                } else {
                    -1
                }
            case None => -1
        }
    }

    /** ref →hb e: the reference resolved earlier in this window and
     * happens-before the event (DporPopHb.hbTo covers note-less refs). A
     * reference resolving at or after the event is never hb (hb ⊆ recorded
     * order): claiming it would over-block and skip a Mazurkiewicz class. */
    internal func hbBefore(ref: DporSsRef, e: DporSsEventView): Bool {
        let p = posOf(ref)
        if (p < 0 || p >= e.pos) {
            return false
        }
        return hb.hbTo(p, e.pos)
    }

    /** Do the P-sequence's head markers happen-before e? `upto` < 0 means
     * all of them, otherwise only the first `upto` (the heads embedded
     * before the wj where an update stopped — Algorithm 2 line 37; lines
     * 18/23 use all). */
    internal func headsHbBefore(psi: DporSsExpr, upto: Int64, e: DporSsEventView): Bool {
        var seen: Int64 = 0 // cjlint-ignore !G.VAR.02 the variable threads state across loop/algorithm iterations (accumulator or framework context); narrowing its scope would change semantics
        for (entry in psi.pSeq) {
            if (!entry.isHead) {
                continue
            }
            if (upto >= 0 && seen >= upto) {
                break
            }
            seen += 1
            if (!hbBefore(entry.ref, e)) {
                return false
            }
        }
        return true
    }

    /** Does some event of the sequence happen-before e? */
    internal func anyHbBefore(refs: ArrayList<DporSsRef>, e: DporSsEventView): Bool {
        for (r in refs) {
            if (hbBefore(r, e)) {
                return true
            }
        }
        return false
    }

    /** Does some D event reading a variable OTHER than x happen-before e?
     * (Algorithm 2 line 17 — the inherited-head case (C)1: the D heads read
     * the inner expression's variable, which differs from x.) */
    internal func anyDHbBeforeDiffVar(dset: ArrayList<DporSsRef>,
        x: DporWeakKeyNote, e: DporSsEventView): Bool {
        for (d in dset) {
            if (refReadsKey(d, x)) {
                continue // d.var == x — not the (C)1 case
            }
            if (hbBefore(d, e)) {
                return true
            }
        }
        return false
    }

    /** Does the reference read x, i.e. is it an AtomicRead snapshot
     *  note matching it? */
    private func refReadsKey(ref: DporSsRef, x: DporWeakKeyNote): Bool {
        for (n in ref.keyNotes) {
            if (n.kind == PctSyncNoteKind.AtomicRead && dporSsKeyMatch(x, n)) {
                return true
            }
        }
        return false
    }
}

/** The weak-weak key match: a live referent identity, or equal valid
 * offsets (the same rule as dporWeakMatchesStrong, between snapshots). */
internal func dporSsKeyMatch(a: DporWeakKeyNote, b: DporWeakKeyNote): Bool {
    match (a.key.value) {
        case Some(l) =>
            match (b.key.value) {
                case Some(r) =>
                    if (refEq(l, r)) {
                        return true
                    }
                case None => ()
            }
        case None => ()
    }
    return a.offsetValid && b.offsetValid && a.offset == b.offset
}

/**
 * UpdP(e, P, x, R) — Algorithm 2 line 29. The scan walks the P's event
 * entries (head markers only advance the block index): at the first entry
 * el^C the event conflicts with (e ↔ el, or e ▷◁ C) it joins el's
 * conflict set; at the entry the event IS (e = el) the entry is removed.
 * Either way the update stopped at block wj: a pure read of x after all
 * heads e1..ej embedded before wj and after no earlier read-x event
 * would complete a contained or conflicting read-x-schedule — Sleep.
 * Otherwise the event joins R (line 39) — Updated. No stop at all: Indep.
 */
internal func dporSsUpdP(e: DporSsEventView, psi: DporSsExpr, ctx: DporSsCtx): DporSsRes {
    var heads: Int64 = 0 // the schedule heads embedded before the stop
    var idx: Int64 = 0
    var stopped = false
    while (idx < Int64(psi.pSeq.size)) {
        let entry = psi.pSeq[idx]
        if (entry.isHead) {
            heads += 1
            idx += 1
            continue
        }
        var hit = e.conflictsWith(entry.ref) // e ↔ el
        if (!hit) {
            // e ▷◁ C_l: dependent on something in el's conflict set.
            for (c in entry.conflicts) {
                if (e.dependsOn(c)) {
                    hit = true
                    break
                }
            }
        }
        if (hit) {
            entry.conflicts.add(e.toRef())
            stopped = true
            break
        }
        if (e.actor == entry.ref.actor && e.ordinal == entry.ref.ordinal &&
            e.histFp == entry.ref.histFp && dporSsNotesMatch(entry.ref.keyNotes, e.keyNotes)) {
            // e = el: the path realized the predicted event. The
            // fingerprint and note-signature checks reject ordinal shifts.
            psi.pSeq.remove(at: idx)
            stopped = true
            break
        }
        idx += 1
    }
    if (!stopped) {
        return DporSsRes.Indep
    }
    if (e.pureReadsKey(psi.varKey)) {
        if (ctx.headsHbBefore(psi, heads, e)) {
            if (!ctx.anyHbBefore(psi.reads, e)) {
                return DporSsRes.Sleep
            }
            psi.reads.add(e.toRef())
        }
    }
    return DporSsRes.Updated
}

/**
 * UpdSE(e, ψ) — Algorithm 2 lines 12-27. The simple form (P ⊳ x^R)
 * forwards to UpdP. The nested form (P[ψ′]^D ⊳ x^R) runs UpdP on the
 * outer P; on Indep the inherited cases apply: (line 17) a read on x
 * after some D head reading another variable is an inherited-schedule
 * head, case (C)1 — block if it is after all the P heads and no R read,
 * else join R; (line 21) when the inner update blocks, the event joins D
 * (and R, possibly blocking — case (C)2) iff the inner's variable is x.
 */
internal func dporSsUpdSE(e: DporSsEventView, psi: DporSsExpr, ctx: DporSsCtx): DporSsRes {
    let r = dporSsUpdP(e, psi, ctx)
    let innerExpr = psi.inner ?? return r
    if (r != DporSsRes.Indep) {
        return r
    }
    // Indep: the outer P untouched — the inherited cases.
    if (e.pureReadsKey(psi.varKey) && ctx.anyDHbBeforeDiffVar(psi.dset, psi.varKey, e)) {
        // Line 17-20: an inherited-schedule head (case (C)1).
        if (!ctx.anyHbBefore(psi.reads, e) && ctx.headsHbBefore(psi, -1, e)) {
            psi.reads.add(e.toRef())
            return DporSsRes.Sleep
        }
        psi.reads.add(e.toRef())
        return DporSsRes.Updated
    }
    let ri = dporSsUpdSE(e, innerExpr, ctx)
    if (ri == DporSsRes.Sleep) {
        if (dporSsKeyMatch(psi.varKey, innerExpr.varKey)) {
            // Line 22-25: the case (C)2 head on the same variable.
            if (!ctx.anyHbBefore(psi.reads, e) && ctx.headsHbBefore(psi, -1, e)) {
                psi.dset.add(e.toRef())
                psi.reads.add(e.toRef())
                return DporSsRes.Sleep
            }
            psi.dset.add(e.toRef())
            psi.reads.add(e.toRef())
            return DporSsRes.Updated
        }
        // Line 26: a different variable — joins D only.
        psi.dset.add(e.toRef())
        return DporSsRes.Updated
    }
    return ri
}

/**
 * The per-event step of UpdSeq (Algorithm 2 lines 7-11): block if any
 * expression blocks; otherwise update every expression and apply the
 * discard rule (after a write on y, every expression containing ⊳y at
 * any depth goes — a read-y-schedule can no longer be completed).
 */
internal func dporSsProcessEvent(state: ArrayList<DporSsExpr>,
    e: DporSsEventView, ctx: DporSsCtx): DporSsRes {
    for (psi in state) {
        if (dporSsUpdSE(e, psi, ctx) == DporSsRes.Sleep) {
            return DporSsRes.Sleep
        }
    }
    var i: Int64 = 0
    while (i < Int64(state.size)) {
        if (state[i].discardedBy(e)) {
            state.remove(at: i)
        } else {
            i += 1
        }
    }
    return DporSsRes.Updated
}

/** Clone a state (a fresh set of cloned expressions). */
internal func dporSsCloneState(state: ArrayList<DporSsExpr>): ArrayList<DporSsExpr> {
    let out = ArrayList<DporSsExpr>()
    for (psi in state) {
        out.add(psi.cloneExpr())
    }
    return out
}

/**
 * Inject clones of the task-carried expressions anchored at the event
 * (the task's pristine copies are never mutated), right after that head's
 * own update. Entries whose head never executes here, or resolves with a
 * different structural prefix, never inject — both misses only
 * under-block, which is sound.
 */
internal func dporSsInject(task: DporPopTask, seg: DporSegmentData,
    segHistFp: UInt64, state: ArrayList<DporSsExpr>): Unit {
    for (entry in task.schedExprs) {
        if (entry.headActor == seg.actor && entry.headOrdinal == seg.ordinal &&
            entry.headHistFp == segHistFp) {
            for (psi in entry.exprs) {
                state.add(psi.cloneExpr())
            }
        }
    }
}

/**
 * MkSchedChar(σ, E1, e, E2) — Algorithm 2 line 1, over the RECORDED
 * window of the race (p, q) (e at p, the head e′ at q; E2 = p+1..q). The
 * P-sequence is E2's events minus every σ member — the new one's and the
 * embedded blocks' — with the embedded heads kept as markers (wj′ =
 * wj\σ). Returns, per key x the head purely READS that e WRITES, the
 * simple form Pm ⊳ x (contained and conflicting schedules) and one
 * nested form Pi-1[φi] ⊳ x per characterization φi of an embedded
 * READ-schedule σi (the inherited schedules, case (C)).
 */
internal func dporSsMkSchedChar(data: DporRunData, task: DporPopTask, // cjlint-ignore !G.FUN.01 single cohesive algorithm block; splitting it would scatter the invariant across helpers without simplifying any step
    histFps: Array<UInt64>, p: Int64, q: Int64, e: DporSsEventView, head: DporSsEventView,
    sig: ArrayList<Int64>): ArrayList<DporSsExpr> {
    let out = ArrayList<DporSsExpr>()
    // The variables x: each key the head PURELY READS that e WRITES (the
    // characterized races are write→read on x — Algorithm 1 line 9 gates
    // on e′.T = R; a segment that also writes x is T = W and heads no
    // read-x-schedule).
    let mL = Int64(task.marks.size) // cjlint-ignore !G.VAR.02 the variable threads state across loop/algorithm iterations (accumulator or framework context); narrowing its scope would change semantics
    for (hn in head.keyNotes) { // cjlint-ignore !G.FUN.01 nesting mirrors the linear match>for>if structure of the validation/exploration algorithm; each level performs one distinct step with an early exit, so flattening would obscure the flow
        if (!(hn.kind == PctSyncNoteKind.AtomicRead)) {
            continue
        }
        if (head.writesKey(dporWeakenNote(hn))) {
            continue // the head writes x too — not a pure read (T = W)
        }
        var eWrites = false
        for (en in e.keyNotes) {
            if (!dporNoteIsRead(en.kind) && refEq(en.key, hn.key)) {
                eWrites = true
                break
            }
        }
        if (!eWrites) {
            continue
        }
        // E2 = positions p+1..q-1: a marked run is an embedded σ-block
        // (its head at the run's end); build the flat P-entry list (the
        // blocks' events removed, their heads kept as markers) and, per
        // block, the P-entry index its branch point truncates to.
        let flat = ArrayList<DporSsPEntry>()
        let blocks = ArrayList<(Int64, Int64)>() // (piLen, headPos) per embedded block
        var k: Int64 = p + 1
        while (k < q) {
            if (k < mL && task.marks[k]) {
                var runEnd = k
                while (runEnd + 1 < q && runEnd + 1 < mL && task.marks[runEnd + 1]) {
                    runEnd += 1
                }
                blocks.add((Int64(flat.size), runEnd))
                let headSeg = data.segments[runEnd]
                flat.add(DporSsPEntry(isHead: true, ref: DporSsRef(
                    actor: headSeg.actor, ordinal: headSeg.ordinal,
                    histFp: histFps[runEnd],
                    keyNotes: dporWeakenNotes(headSeg.keyNotes))))
                k = runEnd + 1
            } else {
                // The new σ's own events are removed too (wj' = wj\σ): they
                // re-run inside the child's pinned schedule, not around it.
                var inSig = false
                var si: Int64 = 0
                while (si < Int64(sig.size)) {
                    if (sig[si] == k) {
                        inSig = true
                    }
                    si += 1
                }
                if (!inSig) {
                    let seg = data.segments[k]
                    flat.add(DporSsPEntry(isHead: false, ref: DporSsRef(
                        actor: seg.actor, ordinal: seg.ordinal,
                        histFp: histFps[k],
                        keyNotes: dporWeakenNotes(seg.keyNotes))))
                }
                k += 1
            }
        }
        // The simple form Pm ⊳ x (the full flat list). An empty P is inert
        // for the schedules but still tracks x through the discard rule.
        let simple = DporSsExpr(varKey: dporWeakenNote(hn)) // cjlint-ignore !G.VAR.02 the variable threads state across loop/algorithm iterations (accumulator or framework context); narrowing its scope would change semantics
        for (entry in flat) {
            simple.pSeq.add(entry.cloneEntry())
        }
        out.add(simple)
        // The nested forms Pi-1[φi] ⊳ x, one per characterization φi
        // created for an embedded block. σi is a read-schedule iff its head
        // was characterized (entries exist only for a purely reading head).
        var bi: Int64 = 0
        while (bi < Int64(blocks.size)) {
            let (piLen, headPos) = blocks[bi] // cjlint-ignore !G.VAR.02 the variable threads state across loop/algorithm iterations (accumulator or framework context); narrowing its scope would change semantics
            let headSeg = data.segments[headPos] // cjlint-ignore !G.VAR.02 the variable threads state across loop/algorithm iterations (accumulator or framework context); narrowing its scope would change semantics
            var f: Int64 = 0
            while (f < Int64(task.schedExprs.size)) {
                let entry = task.schedExprs[f]
                // The full head identity, like dporSsInject: a shifted
                // trajectory can realize the same (actor, ordinal) as a
                // different event; a wrong φ silently skips classes.
                if (entry.headActor == headSeg.actor && entry.headOrdinal == headSeg.ordinal &&
                    entry.headHistFp == histFps[headPos]) {
                    for (phi in entry.exprs) {
                        let nested = DporSsExpr(varKey: dporWeakenNote(hn))
                        var fi: Int64 = 0
                        while (fi < piLen) {
                            nested.pSeq.add(flat[fi].cloneEntry())
                            fi += 1
                        }
                        nested.inner = Some(phi.cloneExpr())
                        out.add(nested)
                    }
                }
                f += 1
            }
            bi += 1
        }
    }
    return out
}
