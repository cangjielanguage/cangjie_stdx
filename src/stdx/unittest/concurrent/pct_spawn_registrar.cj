/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.unittest.concurrent

import std.sync.Monitor

/**
 * The dynamic-spawn registrar of one PCT iteration (owned by
 * pct_coordinator.cj): the registered-actor count and the bounded
 * registration waits. The runner waits on the count after each initial
 * spawn, keeping registration order equal to its sequential spawn order.
 * The expectation API (setExpectation/expectation/clearExpectation,
 * awaitRegistration) is the retained half of the spawn-site handshake: no
 * producer today, because the compiler emits no spawn interception.
 *
 * LOCK STRUCTURE: the expectation is written under the engine lock; the
 * bounded waits hold `spawnMonitor` and check their predicate under the
 * engine lock (spawnMonitor -> engine lock), and the child's notify happens
 * under `spawnMonitor` in a drained section (the engine lock released), so no
 * wake can be lost and the order is never inverted.
 */
internal class PctSpawnRegistrar {
    // The outstanding spawn expectation: the future object the spawner
    // records and the child presents at registration (strays never match).
    // Retained handshake state; written under the engine lock.
    private var pendingSpawn: ?Object = None
    // The spawner's bounded wait. Precompiled std.sync, like everything in
    // this package: it never re-enters the PCT dispatch.
    private let spawnMonitor = Monitor()
    // Every actor registers dynamically, the runner's initial actors
    // included, so this counts ALL actors.
    private var spawnedActors: UInt64 = 0

    // Bound for the registration waits (thread-start latency; the runner's
    // PCT_REGISTER_TIMEOUT_MS peer).
    internal static let REGISTRATION_TIMEOUT_MS: Int64 = 10000

    /** Record the spawn expectation; engine lock held. */
    internal func setExpectation(ident: Object): Unit {
        pendingSpawn = Some(ident)
    }

    /** The outstanding expectation, for the child's identity match. */
    internal func expectation(): ?Object {
        return pendingSpawn
    }

    /** Consume the expectation (the child registered); engine lock held. */
    internal func clearExpectation(): Unit {
        pendingSpawn = None
    }

    /**
     * The spawner's bounded wait for the child's registration (the
     * spawn-site bracket exit), until the expectation is consumed. The park
     * needs no token, so it cannot deadlock; the bound covers thread-start
     * failures, which the caller surfaces as a protocol failure. Returns
     * false on timeout.
     */
    internal func awaitRegistration(): Bool {
        spawnMonitor.lock()
        var consumed = pctOnLocked { => pendingSpawn.isNone() }
        if (!consumed) {
            let notified = spawnMonitor.wait(timeout: Duration.millisecond * REGISTRATION_TIMEOUT_MS)
            if (!notified) {
                consumed = pctOnLocked { => pendingSpawn.isNone() }
                if (!consumed) {
                    spawnMonitor.unlock()
                    return false
                }
            }
        }
        spawnMonitor.unlock()
        return true
    }

    /**
     * The runner's bounded wait until the registered-actor count reaches
     * `count`; it waits after each initial spawn, so only that child can
     * move the count. Returns false on timeout (a protocol failure).
     */
    internal func awaitSpawnCount(count: Int64): Bool {
        spawnMonitor.lock()
        var ok = pctOnLocked { => Int64(spawnedActors) >= count }
        while (!ok) {
            let notified = spawnMonitor.wait(timeout: Duration.millisecond * REGISTRATION_TIMEOUT_MS)
            ok = pctOnLocked { => Int64(spawnedActors) >= count }
            if (!notified && !ok) {
                spawnMonitor.unlock()
                return false
            }
        }
        spawnMonitor.unlock()
        return true
    }

    /**
     * Release the waiting spawner, from the child's registration path in a
     * drained section (the engine lock released — see the lock structure).
     */
    internal func notifyRegistered(): Unit {
        spawnMonitor.lock()
        spawnMonitor.notify()
        spawnMonitor.unlock()
    }

    /** One more registered actor. */
    internal func noteRegistered(): Unit {
        spawnedActors += 1u64
    }

    /** How many actors registered. */
    internal func spawnCount(): UInt64 {
        return spawnedActors
    }
}
