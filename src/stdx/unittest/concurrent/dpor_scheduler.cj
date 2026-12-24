/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.unittest.concurrent

import std.collection.ArrayList
import std.ref.CleanupPolicy
import std.ref.WeakRef

/**
 * One guide entry: the driver's forced decision at a decision index (the
 * POP driver, dpor_pop.cj, builds guides from recorded windows). `Keep`
 * orders the holder to keep the token (valid only at op-boundary/grid
 * decisions); `Grant` moves the token to the actor; `Strand` orders the
 * -1 pick — the token releases, nobody is granted, and the coordinator's
 * quiescence path reproduces the recorded wake (valid only at transfer
 * decisions). An entry naming a target that is not enabled at its site is
 * a structural divergence after a modified prefix: the rest of the guide
 * is abandoned and the fresh policy takes over.
 */
internal enum DporGuideEntry {
    | Keep
    | Grant(Int64)
    | Strand
}

/**
 * One recorded decision of a DPOR window run: the global decision index
 * (the guide key), the PCT event kind, the deciding actor, the pick's
 * outcome (-1 = keep/strand/park-handoff-to-nobody) and the enabled
 * snapshot ({from} ∪ gated — the grant targets that existed; the race
 * scan reads it to tell whether a racing actor could have run earlier).
 * `chosen` is the PICK's return: a quiescence virtual-timer fire (after
 * a -1 pick at a park/exit) grants its waiter without a pick, and the
 * recorded schedule's event stream carries that true grant.
 */
internal struct DporDecisionData {
    internal DporDecisionData(
        internal let index!: Int64,
        internal let kind!: PctEventKind,
        internal let from!: Int64,
        internal let chosen!: Int64,
        internal let enabled!: Array<Int64>
    ) {}
}

/**
 * One noted sync touch: the key plus HOW the segment touched it (the kind
 * feeds the dependence oracle and the race reporter — PctSyncNoteKind).
 *
 * `offsetValid` marks a STATE-PHASE key: its sync-key ID ([[PctSyncKey]])
 * was drawn between the window's base (before the state factory) and its
 * state boundary (after the ops composition), so `offset` (`id - base`)
 * is window-relative. The k-th state-phase key is the same logical object
 * in every schedule (the stateless integration contract), so the snapshot
 * layer matches such keys by offset equality; all other keys by identity.
 */
internal struct DporKeyNote {
    internal DporKeyNote(
        internal let key!: Object,
        internal let kind!: PctSyncNoteKind,
        internal let offsetValid!: Bool,
        internal let offset!: Int64
    ) {}
}

/**
 * The snapshot form of a key note (retained by the sleep-characterization
 * references — dpor_pop_sschar.cj). The key is held through a `WeakRef`
 * (EAGER cleanup), so the driver never strongly retains a window's sync
 * objects: a decayed referent can no longer identity-match, while the
 * logical offset (see [[DporKeyNote]]) survives and keeps matching.
 */
internal struct DporWeakKeyNote {
    internal DporWeakKeyNote(
        internal let key!: WeakRef<Object>,
        internal let offsetValid!: Bool,
        internal let offset!: Int64,
        internal let kind!: PctSyncNoteKind
    ) {}
}

/**
 * One recorded segment: an actor's execution between consecutive decision
 * points, closing at `decisionIndex` (started by decision decisionIndex -
 * 1: a grant to the actor or its own keep). `keyNotes` are the keys the
 * coordinator noted, with their kinds (see PctBaseScheduler.noteSync);
 * two segments of different actors are DEPENDENT iff they share a key
 * that at least one side touched with a non-read note
 * (`dporNotesDependent`). `accesses` is the segment's mtrace memory
 * traffic (canonical addresses; empty without an mtrace runtime).
 */
internal struct DporSegmentData {
    internal DporSegmentData(
        internal let actor!: Int64,
        internal let ordinal!: Int64,
        internal let keyNotes!: Array<DporKeyNote>,
        internal let decisionIndex!: Int64,
        internal let accesses!: Array<MtraceEvent>
    ) {}
}

/** A spawn happens-before edge: the spawner's in-progress segment (the
 * one containing the spawn site) into the child's first segment. */
internal struct DporSpawnEdge {
    internal DporSpawnEdge(
        internal let spawner!: Int64,
        internal let spawnerOrdinal!: Int64,
        internal let child!: Int64
    ) {}
}

/**
 * One recorded obstruction (the ThrowObstruction branch of the starvation
 * recovery): the obstructed actor, the completed decision whose keep
 * triggered the streak (the rescue child replaces its guide entry with a
 * Grant), and the gated peers (the rescue candidates, one child each).
 */
internal struct DporObstructionData {
    internal DporObstructionData(
        internal let actor!: Int64,
        internal let decisionIndex!: Int64,
        internal let peers!: Array<Int64>
    ) {}
}

/** The collected exploration data of one DPOR window run; the driver
 * consumes it after the window closes. */
internal class DporRunData {
    internal let decisions = ArrayList<DporDecisionData>()
    internal let segments = ArrayList<DporSegmentData>()
    internal let spawnEdges = ArrayList<DporSpawnEdge>()
    internal let obstructions = ArrayList<DporObstructionData>()
    internal var guideAbandoned: Bool = false
    internal var guideAbandonedAt: Int64 = -1
}

/**
 * The DPOR scheduling policy (sibling of PctScheduler behind
 * PctBaseScheduler): guide-driven decisions with deterministic defaults,
 * plus the segment/decision bookkeeping the driver reduces over.
 *
 * Decision policy: a guide entry at the current decision index is
 * consumed and applied, validated against the live gated set. Past the
 * guide or after abandonment the DEFAULT policy is obstruction-free solo
 * execution: keep the token at op boundaries and grid points, and at a
 * token release (park/unlock/exit) grant the LOWEST-SLOT gated actor.
 * Every interesting preemption comes from a guide entry — the default
 * never preempts. LOCK CONTRACT: like the base — every method runs under
 * the coordinator's lock.
 */
internal class DporScheduler <: PctBaseScheduler {
    private let guide: Array<DporGuideEntry>
    private var guidePos: Int64 = 0
    private let data = DporRunData()
    // The exploration-wide mtrace collector (translation map persists
    // across windows; collectSegment drains the closing segment's events).
    private let collector: ?DporTraceCollector
    // The window's sync-key ID bracket (see DporKeyNote): IDs in
    // [keyBase, keyBoundary) are state-phase and carry the offset.
    private let keyBase: Int64
    private let keyBoundary: Int64
    // Per-actor bookkeeping (lazily grown to the live slot count): the
    // closing segment's sync notes and the segment ordinal counter.
    private let pendingNotes: ArrayList<ArrayList<DporKeyNote>> = ArrayList<ArrayList<DporKeyNote>>()
    private let segmentOrdinals: ArrayList<Int64> = ArrayList<Int64>()
    // The decision record being completed (opened by onDecisionEnter).
    private var pendingDecision: ?DporDecisionData = None

    internal init(guide!: Array<DporGuideEntry>,
        collector!: ?DporTraceCollector, starvationThreshold!: UInt64,
        obstructionPolicy!: ObstructionPolicy, keyBase!: Int64,
        keyBoundary!: Int64, table!: PctActorTable) {
        super(starvationThreshold: starvationThreshold, obstructionPolicy: obstructionPolicy, table: table)
        this.guide = guide
        this.collector = collector
        this.keyBase = keyBase
        this.keyBoundary = keyBoundary
    }

    /** The run's collected data (the driver reads it after the window). */
    internal func runData(): DporRunData {
        return data
    }

    /** Record the obstruction for the driver's rescue branches: the last
     * completed decision is the grid keep whose streak fired. */
    protected override func onObstructionDetected(me: Int64, gatedPeers: Array<Int64>): Unit {
        data.obstructions.add(DporObstructionData(
            actor: me,
            decisionIndex: Int64(data.decisions.size) - 1,
            peers: gatedPeers))
    }

    // Policy hooks.

    protected override func onSyncKey(me: Int64, key: Object, kind: PctSyncNoteKind): Unit {
        ensureActorState(me)
        pendingNotes[me].add(dporClassifyKeyNote(key, kind))
    }

    /** Classify a noted key into the snapshot layer's identity model (see
     * [[DporKeyNote]]): an ID drawn in [keyBase, keyBoundary) is STATE-PHASE
     * and carries its offset; everything else keeps the object-identity
     * semantics. The token protocol serializes wrapper creation, so with a
     * single active window the classification is a deterministic function
     * of the schedule.
     */
    private func dporClassifyKeyNote(key: Object, kind: PctSyncNoteKind): DporKeyNote {
        var offsetValid = false
        var offset = Int64(0)
        if (let Some(sk) <- (key as PctSyncKey)) {
            let id = sk.syncKeyId
            if (id >= keyBase && id < keyBoundary) {
                offsetValid = true
                offset = id - keyBase
            }
        }
        return DporKeyNote(key: key, kind: kind, offsetValid: offsetValid, offset: offset)
    }

    /** The spawn happens-before edge: the spawner's in-progress segment
     * (its next ordinal) into the child's first segment. Initial actors
     * (spawner -1) have no edge: nothing recorded precedes their spawn. */
    protected override func onChildRegistered(child: Int64, spawner: Int64): Unit {
        if (spawner >= 0) {
            ensureActorState(spawner)
            data.spawnEdges.add(DporSpawnEdge(
                spawner: spawner,
                spawnerOrdinal: segmentOrdinals[spawner],
                child: child))
        }
    }

    /** A decision is being made for `me` (possibly -1: the runner's
     * initial release). Records unconditionally: a loaded PCTSchedule
     * replay drives its decisions through the log, so a diverged replay's
     * fresh picks still find their records. */
    protected override func onDecisionEnter(me: Int64, kind: PctEventKind, fromGrid: Bool): Unit {
        var accesses = Array<MtraceEvent>() // cjlint-ignore !G.VAR.02 the variable threads state across loop/algorithm iterations (accumulator or framework context); narrowing its scope would change semantics
        if (me >= 0) {
            if (let Some(c) <- collector) {
                accesses = c.collectSegment()
            }
            closeSegment(me, accesses)
        }
        pendingDecision = Some(DporDecisionData(
            index: Int64(data.decisions.size),
            kind: kind,
            from: me,
            chosen: Int64(-1),
            enabled: enabledSnapshot(me)
        ))
    }

    protected override func pickInitial(): Int64 {
        var to: Int64 = -1
        var stranded = false
        match (consumeGuide()) {
            case Some(Keep) =>
                // Must grant somebody, or strand when nobody is gated.
                abandonGuide()
            case Some(Grant(t)) =>
                if (table.isGated(t)) {
                    to = t
                } else {
                    abandonGuide()
                }
            case Some(Strand) =>
                // The ordered -1 (see pickTransferAny): valid only while
                // nobody is grantable.
                if (anyActorGated()) {
                    abandonGuide()
                } else {
                    stranded = true
                }
            case None => ()
        }
        if (to < 0 && !stranded) {
            to = pickLowestGated()
        }
        completeDecision(to)
        return to
    }

    protected override func pickOpBoundary(me: Int64): Int64 {
        var to: Int64 = -1
        match (consumeGuide()) {
            case Some(Keep) => () // the ordered keep
            case Some(Grant(t)) =>
                if (t != me) {
                    // A grant to the holder itself is a keep.
                    if (table.isGated(t)) {
                        to = t
                    } else {
                        abandonGuide()
                    }
                }
            case Some(Strand) => () // the ordered keep (never planned here: -1 is the default)
            case None => ()
        }
        completeDecision(to)
        return to
    }

    protected override func pickTransferAny(me: Int64, kind: PctEventKind): Int64 {
        var to: Int64 = -1
        var stranded = false
        match (consumeGuide()) {
            case Some(Keep) =>
                // A release must move the token (or strand); a Keep here
                // is a structural mismatch.
                abandonGuide()
            case Some(Grant(t)) =>
                // For unlock/notify kinds the releaser is Gated and a
                // valid target (it may win its own yield); for parks and
                // exits it is not Gated, so the same check rejects it.
                if (table.isGated(t)) {
                    to = t
                } else {
                    abandonGuide()
                }
            case Some(Strand) =>
                // The ordered -1: the token releases and nobody is
                // granted; the coordinator's quiescence path (virtual
                // timer fire, then drain push) reproduces the recorded
                // wake. VALID ONLY while nobody is grantable — with a
                // gated actor present the prefix diverged: abandon.
                if (anyActorGated()) {
                    abandonGuide()
                } else {
                    stranded = true
                }
            case None => ()
        }
        if (to < 0 && !stranded) {
            to = pickLowestGated()
        }
        completeDecision(to)
        return to
    }

    protected override func pickFairYield(me: Int64): Int64 {
        var to: Int64 = -1
        match (consumeGuide()) {
            case Some(Keep) => abandonGuide()
            case Some(Grant(t)) =>
                if (t != me && table.isGated(t)) {
                    to = t
                } else {
                    abandonGuide()
                }
            case Some(Strand) =>
                // A recorded -1 is valid only while nobody ELSE is
                // grantable (the transfer pick's rule; the holder itself
                // is Gated here, hence the gated-PEER check). With a
                // gated peer the recording is stale: honoring it keeps
                // the holder spinning and the storm replays into future
                // guides — abandon. Without a peer the guide stays ALIVE.
                if (table.hasGatedPeer(me)) {
                    abandonGuide()
                }
            case None => ()
        }
        if (to < 0) {
            // Oldest-gated-first (the base's pickOldestGatedOther), NOT
            // the lowest-slot rule: with >= 2 waiters spinning against a
            // parked producer, slot order grants the lowest waiter forever
            // (the multi-waiter livelock); park order reaches the producer.
            to = pickOldestGatedOther(me)
        }
        completeDecision(to)
        return to
    }

    // Internals.

    private func consumeGuide(): ?DporGuideEntry {
        if (data.guideAbandoned || guidePos >= Int64(guide.size)) {
            return None
        }
        let e = guide[guidePos]
        guidePos += 1
        return Some(e)
    }

    /** Is ANY actor grantable right now? (The Strand entry's validity
     * condition: a recorded -1 transfer pick means nobody was.) */
    private func anyActorGated(): Bool {
        var i: Int64 = 0
        while (i < table.slotCount()) {
            if (table.isGated(i)) {
                return true
            }
            i += 1
        }
        return false
    }

    private func abandonGuide(): Unit {
        if (!data.guideAbandoned) {
            data.guideAbandoned = true
            data.guideAbandonedAt = guidePos - 1 // the entry that failed to apply
        }
    }

    private func completeDecision(chosen: Int64): Unit {
        if (let Some(d) <- pendingDecision) {
            data.decisions.add(DporDecisionData(
                index: d.index, kind: d.kind, from: d.from, chosen: chosen,
                enabled: d.enabled))
            pendingDecision = None
            return
        }
        // Defensive: a pick without a matching enter (cannot happen while
        // the templates open-then-pick in one invocation; kept total).
        data.decisions.add(DporDecisionData(
            index: Int64(data.decisions.size), kind: Switch, from: Int64(-1),
            chosen: chosen, enabled: Array<Int64>()))
    }

    /** Close `me`'s segment with its pending notes and next ordinal. */
    private func closeSegment(me: Int64, accesses: Array<MtraceEvent>): Unit {
        ensureActorState(me)
        let keyNotes = takePendingNotes(me)
        let ordinal = segmentOrdinals[me]
        segmentOrdinals[me] = ordinal + 1
        data.segments.add(DporSegmentData(
            actor: me, ordinal: ordinal, keyNotes: keyNotes,
            decisionIndex: Int64(data.decisions.size), accesses: accesses))
    }

    private func ensureActorState(me: Int64): Unit {
        while (Int64(pendingNotes.size) <= me) {
            pendingNotes.add(ArrayList<DporKeyNote>())
            segmentOrdinals.add(0)
        }
    }

    private func takePendingNotes(me: Int64): Array<DporKeyNote> {
        let notes = pendingNotes[me]
        let keyNotes = notes.toArray()
        notes.clear()
        return keyNotes
    }

    /** {me} ∪ gated at the decision (the actors that could run next). */
    private func enabledSnapshot(me: Int64): Array<Int64> {
        let out = ArrayList<Int64>()
        if (me >= 0) {
            out.add(me)
        }
        var i: Int64 = 0
        while (i < table.slotCount()) {
            if (i != me && table.isGated(i)) {
                out.add(i)
            }
            i += 1
        }
        return out.toArray()
    }

    /** The lowest-slot gated actor (the fresh default pick at a release). */
    private func pickLowestGated(): Int64 {
        var i: Int64 = 0
        while (i < table.slotCount()) {
            if (table.isGated(i)) {
                return i
            }
            i += 1
        }
        return -1
    }
}

/** Is the note class a pure read (commutes with other reads of the key)?
 * Only `AtomicRead` (a load or a FAILED compare-and-swap) commutes; the
 * Acquire/Release lock notes are dependent in both directions. */
internal func dporNoteIsRead(kind: PctSyncNoteKind): Bool {
    return kind == PctSyncNoteKind.AtomicRead
}

/** Wrap a current run's note into its weak snapshot form. */
internal func dporWeakenNote(y: DporKeyNote): DporWeakKeyNote {
    return DporWeakKeyNote(
        key: WeakRef<Object>(y.key, CleanupPolicy.EAGER),
        offsetValid: y.offsetValid,
        offset: y.offset,
        kind: y.kind)
}

/** A whole segment's notes in weak snapshot form (dpor_pop_sschar.cj). */
internal func dporWeakenNotes(notes: Array<DporKeyNote>): Array<DporWeakKeyNote> {
    let out = ArrayList<DporWeakKeyNote>()
    for (y in notes) {
        out.add(dporWeakenNote(y))
    }
    return out.toArray()
}

/** The cross-window key-match rule (the snapshot layer): a weak snapshot
 * note `x` (`xLive` = its referent, if alive) matches a current run's note
 * `y` iff the referent IS the current key (identity — scenarios reusing
 * sync objects), or both carry valid logical offsets that are EQUAL
 * (fresh state — the stateless integration contract, see PctSyncKey).
 * The halves never disagree: a reused object predates every later window
 * and carries no offset; an offset match is between fresh objects. */
internal func dporWeakMatchesStrong(x: DporWeakKeyNote, xLive: ?Object, y: DporKeyNote): Bool {
    if (let Some(l) <- xLive) {
        if (refEq(l, y.key)) {
            return true
        }
    }
    return x.offsetValid && y.offsetValid && x.offset == y.offset
}

/**
 * The DPOR dependence oracle over note lists: two segments of different
 * actors are dependent iff they share a key that at least one side
 * touched with a WRITE-CLASS note (a read-read pair commutes). Keys are
 * compared by identity (refEq) throughout, like everywhere else.
 */
internal func dporNotesDependent(a: Array<DporKeyNote>, b: Array<DporKeyNote>): Bool {
    for (x in a) {
        for (y in b) {
            if (!refEq(x.key, y.key)) {
                continue
            }
            if (dporNoteIsRead(x.kind) && dporNoteIsRead(y.kind)) {
                continue // two reads of the same key commute
            }
            return true
        }
    }
    return false
}

/** The dependence oracle against a weak SNAPSHOT (dpor_pop_sschar.cj):
 * same read/write-class rule as [[dporNotesDependent]] with the
 * cross-window match rule (`dporWeakMatchesStrong`). Notes that are both
 * decayed and offset-less can never match and are skipped. */
internal func dporNotesDependentW(a: Array<DporWeakKeyNote>, b: Array<DporKeyNote>): Bool {
    for (x in a) {
        let xLive = x.key.value
        if (xLive.isNone() && !x.offsetValid) {
            continue // decayed and offset-less: can never match
        }
        for (y in b) {
            if (!dporWeakMatchesStrong(x, xLive, y)) {
                continue
            }
            if (dporNoteIsRead(x.kind) && dporNoteIsRead(y.kind)) {
                continue // two reads of the same key commute
            }
            return true
        }
    }
    return false
}
