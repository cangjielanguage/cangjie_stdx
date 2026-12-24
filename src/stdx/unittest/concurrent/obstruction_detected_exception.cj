/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.unittest.concurrent

/**
 * Thrown by the scheduler (DPOR windows with
 * `ObstructionPolicy.ThrowObstruction`) when an operation is obstructed:
 * its actor made `threshold` consecutive scheduling checks waiting for a
 * gated peer the scheduler never grants.
 *
 * At the starvation recovery point (`PctBaseScheduler.noteGridContinue`)
 * this is thrown instead of fair-yielding: it transfers no token and adds
 * no schedule event, so the schedule stays a pure function of the guide
 * (replay re-derives the throw) and the obstruction is kept as an outcome
 * rather than resolved by a forced interleaving. The scenario-level
 * `execResultOf` records it as the operation's result and the actor moves
 * on to its next operation: a bounded per-operation wait. PCT windows never
 * throw it (their scheduler is always built with `YieldFairly`), and the
 * package-internal DPOR driver (`DporEngine`), lacking per-op capture,
 * lets it abort the actor. Catchable by user code; the message depends
 * only on schedule-stable inputs (actor id, streak counter), so equal
 * obstruction outcomes compare equal through `execResultOf`.
 */
public class ObstructionDetectedException <: Exception {
    /** The actor (slot index) whose operation was obstructed. */
    public let actorId: Int64
    /** The consecutive scheduling checks the operation accumulated. */
    public let polls: UInt64
    /** The configured starvation threshold (the bounded-wait budget). */
    public let threshold: UInt64

    public init(actorId!: Int64, polls!: UInt64, threshold!: UInt64) {
        super("obstruction detected: actor ${actorId} made ${polls} consecutive " +
            "scheduling checks (threshold ${threshold}) waiting for a gated peer; " +
            "the scheduled ordering obstructs this operation")
        this.actorId = actorId
        this.polls = polls
        this.threshold = threshold
    }
}

/**
 * What the scheduler does at the starvation recovery point, where the
 * running operation keeps polling for a peer the scheduler never grants:
 * - `YieldFairly` — switch the iteration to fair scheduling and yield at
 *   the grid point (a guide-foreign token transfer exploring past the
 *   wall). Always used by the PCT scheduler, optional for DPOR windows.
 * - `ThrowObstruction` — throw `ObstructionDetectedException` instead;
 *   the default for DPOR windows (see `ScenarioBuilder.obstructionPolicy`).
 */
public enum ObstructionPolicy <: Equatable<ObstructionPolicy> & ToString {
    | YieldFairly
    | ThrowObstruction

    public override operator func ==(other: ObstructionPolicy): Bool { // cjlint-ignore !G.OPR.01 parameterless enum: the language requires this manual == to satisfy Equatable<T>; match-based constructor comparison is the only possible implementation
        match ((this, other)) {
            case (YieldFairly, YieldFairly) => true
            case (ThrowObstruction, ThrowObstruction) => true
            case _ => false
        }
    }

    public func toString(): String {
        match (this) {
            case YieldFairly => "fair-yield"
            case ThrowObstruction => "throw-obstruction"
        }
    }
}
