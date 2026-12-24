/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.unittest.concurrent

import std.sync.Mutex

/**
 * One lock for the whole PCT/DPOR engine (coordinator state, actor table,
 * scheduler, spawn registrar, schedule snapshot): everything under it is
 * single-threaded by construction. Global equals per-coordinator: only one
 * window is ever active (pctInstallCurrentIteration) and a finished
 * window's stragglers absorb by tid.
 *
 * [[pctOnLocked]] regions nest by pass-through: a per-thread marker is
 * consulted before `lock()`, so a thread holds the lock 0 or 1 times.
 * Blocking waits run in [[pctWithTemporarilyUnlocked]] drain sections,
 * owned by the waits themselves (PctGate.park, the drain monitor, the
 * spawn-registrar notify), so no region body parks holding the lock.
 */

/** The engine lock (see the file doc). Touched only by the two functions
 * below — never directly. */
internal let pctEngineLock = Mutex()

/** True exactly while the owning thread is inside a pctOnLocked region
 * (and therefore holds pctEngineLock; a drain section drops the marker
 * with the lock). */
internal let pctEngineInRegion = ThreadLocal<Bool>()

/**
 * Run `f` in one engine region (the engine lock held). A call from a
 * thread already inside a region is a pass-through: the outermost region
 * owns the single hold, so the marker is a Bool, not a depth counter, and
 * an exception path has nothing to balance. The finally owns the release:
 * no exception (a framework-internal failure, an engine abort, a user
 * closure's throw) can leak the lock and strand every later entry.
 * Reserved for the unittest infrastructure; not a general-purpose API.
 */
internal func pctOnLocked<T>(f: () -> T): T {
    if (pctEngineInRegion.get() ?? false) {
        return f()
    }
    pctEngineLock.lock()
    pctEngineInRegion.set(Some(true))
    try {
        return f()
    } finally {
        pctEngineInRegion.set(Some(false))
        pctEngineLock.unlock()
    }
}

/**
 * Run `f` with the engine lock fully released: a blocking wait (a gate
 * park's monitor wait, the drain monitor) or a cross-monitor notify that
 * must not happen under the engine lock. The caller must be inside a
 * region; the guard enforces it before any unlock (releasing a lock this
 * thread does not hold is undefined behavior, not a loud failure). The
 * marker drops with the lock and both are restored, also when `f` throws;
 * a parked thread must never keep a stale marker, or an entry would take
 * itself for nested and run unlocked. Reserved for the unittest
 * infrastructure; not a general-purpose API.
 */
internal func pctWithTemporarilyUnlocked(f: () -> Unit): Unit {
    if (!(pctEngineInRegion.get() ?? false)) {
        throw Exception("pctWithTemporarilyUnlocked called outside an engine region.")
    }
    pctEngineInRegion.set(Some(false))
    pctEngineLock.unlock()
    try {
        f()
    } finally {
        pctEngineLock.lock()
        pctEngineInRegion.set(Some(true))
    }
}
