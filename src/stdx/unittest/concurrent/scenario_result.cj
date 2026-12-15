/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.unittest.concurrent

import std.collection.ArrayList
import std.collection.collectArrayList
import std.core.Duration
import std.time.DateTime
import std.unittest.common.PrettyText

protected class ActorResult {
    protected ActorResult(
        protected let actorId!: Int64,
        protected let actorName!: String,
        protected let exception!: ?Exception,
        protected let startTime!: DateTime,
        protected let endTime!: DateTime
    ) {}

    protected prop isSuccess: Bool {
        get() { this.exception.isNone() }
    }
    
    protected prop duration: Duration {
        get() {
            // A wall-clock rollback can make end precede start; clamp to a
            // zero span so avgDuration stays a sane calibration input.
            let span = endTime - startTime
            if (span < Duration.Zero) {
                return Duration.Zero
            }
            return span
        }
    }

    protected func getExceptionMessage(): String {
        match (exception) {
            case Some(e) => e.toString()
            case None => ""
        }
    }
}

protected class ScenarioIterationResult {
    protected ScenarioIterationResult(
        protected let iteration!: Int64,
        protected let failedAfter!: Bool,
        protected let actorResults!: Array<ActorResult>,
        protected let consistencyValidation!: ?ConsistencyValidationResult,
        protected let pctSchedule!: ?PCTSchedule = None,
        protected let dporReport!: ?DporReport = None
    ) {}

    /** Recorded PCT schedule of this iteration (PCT mode only). */
    protected prop pctScheduleOpt: ?PCTSchedule {
        get() {
            pctSchedule
        }
    }

    /** The DPOR exploration report (DPOR mode only). */
    protected prop dporReportOpt: ?DporReport {
        get() {
            dporReport
        }
    }

    /**
     * This iteration without its reproduction artifacts (the schedule and
     * the DPOR report). The outcome, the actor rows and the consistency
     * verdict are shared, not copied.
     */
    protected func withoutArtifacts(): ScenarioIterationResult {
        ScenarioIterationResult(
            iteration: iteration,
            failedAfter: failedAfter,
            actorResults: actorResults,
            consistencyValidation: consistencyValidation
        )
    }

    /**
     * This iteration with the DPOR exploration report attached; its
     * schedule, if it has one, is kept.
     */
    protected func withDporReport(report: DporReport): ScenarioIterationResult {
        ScenarioIterationResult(
            iteration: iteration,
            failedAfter: failedAfter,
            actorResults: actorResults,
            consistencyValidation: consistencyValidation,
            pctSchedule: pctSchedule,
            dporReport: Some(report)
        )
    }
    
    protected prop avgDuration: Duration {
        get() {
            var total: Duration = Duration.Zero
            for (r in actorResults) {
                total += r.duration
            }
            total / actorResults.size
        }
    }

    protected prop allSucceeded: Bool {
        get() {
            if (failedAfter) {
                return false
            }

            for (r in actorResults) {
                if (!r.isSuccess) {
                    return false
                }
            }
            
            if (let Some(consResult) <- consistencyValidation) {
                if (!consResult.isConsistent) {
                    return false
                }
            }
            
            true
        }
    }
    
    protected prop successCount: Int64 {
        get() {
            var count: Int64 = 0
            for (r in actorResults) {
                if (r.isSuccess) {
                    count++
                }
            }
            count
        }
    }
    
    protected prop failureCount: Int64 {
        get() {
            var count: Int64 = 0
            if (failedAfter) {
                count += 1
            }
            for (r in actorResults) {
                if (!r.isSuccess) {
                    count++
                }
            }
            count
        }
    }
}

/**
 * Top-level result of running a `ConcurrentScenario`, produced by
 * `ConcurrentScenario.run()`: the executed iterations' outcomes and
 * `passed` verdict, their consistency verdicts, the recorded PCT schedule
 * or DPOR report, and a printable `report()`.
 */
public class ScenarioResult {
    protected ScenarioResult(
        /** Scenario name (from the `scenario(name)` entry point). */
        private let scenarioName!: String,
        /** Iterations actually executed; early exit can make this fewer. */
        public let iterationsExecuted!: Int64,
        protected let iterationResults!: ArrayList<ScenarioIterationResult>,
        /** Total wall-clock duration of the `ConcurrentScenario.run()` call. */
        private let totalDuration!: Duration
    ) {}
    
    /**
     * `true` iff every executed iteration succeeded: all actors ran without
     * throwing, the `verify` predicate (if any) returned `true` and the
     * consistency validator (if any) found the history consistent. This
     * does *not* prove the absence of races.
     */
    public prop passed: Bool {
        get() {
            for (iter in iterationResults) {
                if (!iter.allSucceeded) {
                    return false
                }
            }
            true
        }
    }

    /**
     * Per-iteration consistency verdicts, in execution order (sequential
     * mode) or completion order (parallel mode). Iterations without a
     * validator are absent; the others appear whether they passed or failed.
     */
    public prop consistencyValidations: ArrayList<ConsistencyValidationResult> {
        get() {
            iterationResults
                .iterator()
                .filterMap({ iter => iter.consistencyValidation })
                |> collectArrayList
        }
    }

    private prop totalSuccessCount: Int64 {
        get() {
            var count: Int64 = 0
            for (iter in iterationResults) {
                count += iter.successCount
            }
            count
        }
    }
    
    private prop totalFailureCount: Int64 {
        get() {
            var count: Int64 = 0
            for (iter in iterationResults) {
                count += iter.failureCount
            }
            count
        }
    }

    /**
     * The recorded PCT schedule of this run (`None` in stress mode): the
     * first failed iteration's schedule (the reproduction artifact), or the
     * first iteration's if every one passed. In DPOR mode a failed
     * iteration carries its schedule, and so does the last one when every
     * one passed.
     */
    public prop pctSchedule: ?PCTSchedule {
        get() {
            var first: ?PCTSchedule = None
            for (iter in iterationResults) {
                if (let Some(s) <- iter.pctScheduleOpt) {
                    if (first.isNone()) {
                        first = Some(s)
                    }
                    if (!iter.allSucceeded) {
                        return Some(s)
                    }
                }
            }
            first
        }
    }

    /**
     * The DPOR exploration report (`None` in the other modes): schedules
     * explored, exhaustion, deadlock verdict and the last executed schedule.
     */
    public prop dporReport: ?DporReport {
        get() {
            for (iter in iterationResults) {
                if (let Some(r) <- iter.dporReportOpt) {
                    return Some(r)
                }
            }
            None
        }
    }
    
    /**
     * Render a human-readable report: a summary (scenario name, iteration
     * count, total duration, status, aggregate actor success/failure
     * counts) plus, for each failed iteration, the one-line consistency
     * verdict and the mismatch table from
     * `ConsistencyValidationResult.getMismatchDetails()`.
     *
     * @return a `PrettyText` for any `PrettyPrinter`; `.toString()` gives
     *         a plain `String`
     */
    public func report(): PrettyText {
        let pt = PrettyText()
        pt.appendLine("Concurrent Scenario: ${scenarioName}")
          .appendLine("Iterations: ${iterationsExecuted}")
          .appendLine("Total Duration: ${totalDuration}")
          .appendLine("Status: ${if (passed) { "PASSED" } else { "FAILED" }}")
          .appendLine("Actor Results Summary:")
          .appendLine("  Total successes: ${totalSuccessCount}")
          .appendLine("  Total failures: ${totalFailureCount}")

        for (iter in iterationResults) {
            if (!iter.allSucceeded) {
                appendFailureDetails(pt, iter)
            }
        }

        pt
    }

    /**
     * Append one failed iteration's details to `pt`: the consistency
     * verdict and its mismatch table, the failed actors, and the
     * reproduction artifacts (the PCT schedule and DPOR exploration
     * summaries).
     */
    private func appendFailureDetails(pt: PrettyText, iter: ScenarioIterationResult): Unit {
        if (let Some(consResult) <- iter.consistencyValidation) {
            if (!consResult.isConsistent) {
                pt.appendLine("")
                  .appendLine("Iteration ${iter.iteration} failures:")
                  .append("  Consistency validation failed:")
                  .newLine()
                if (let Some(mismatch) <- consResult.getMismatchDetails()) {
                    pt.append(mismatch)
                } else {
                    // No mismatch table (validation could not run):
                    // the one-line verdict names the error instead.
                    pt.append("  ")
                    pt.append(consResult.report())
                    pt.newLine()
                }
                pt.newLine()
            }
        }
        for (r in iter.actorResults) {
            if (!r.isSuccess) {
                pt.appendLine("  Actor ${r.actorName}: ${r.getExceptionMessage()}")
            }
        }
        if (let Some(s) <- iter.pctScheduleOpt) {
            pt.appendLine("  PCT schedule: ${s.report()}")
            if (s.gridPoints == 0 && s.events.size > 0) {
                pt.appendLine("  PCT grid: 0 grid points — compile the test with --cj-pct " +
                    "to also switch right after atomic operations")
            }
        }
        if (let Some(dpor) <- iter.dporReportOpt) {
            pt.appendLine("  DPOR exploration: ${dpor.stats}" +
                (if (dpor.exhausted) { "" } else { " (stopped early)" }))
            if (dpor.depthPruned) {
                pt.appendLine("  DPOR note: exploration depth-pruned by the switch bound — " +
                    "raise switchBound(...) for completeness")
            }
            if (dpor.deadlocked) {
                pt.appendLine("  DPOR deadlock: a proven wait-for cycle aborted a schedule")
            }
        }
    }
}