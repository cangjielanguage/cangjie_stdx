/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2026. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.unittest.concurrent


import std.sync.AtomicInt64
import std.time.DateTime

/**
 * Happens-before counter used as the actors' simultaneous start signal:
 * `wait`/`waitSpin` block until the counter reaches `id`, then advance it.
 */
class HBClockCounter {
    let counter: AtomicInt64 = AtomicInt64(0)

    /**
     * @throws TimeoutException if `id` is not reached within `timeout`.
     */
    public func wait(id: Int64, timeout!: Duration = Duration.second): Unit {
        let startTime = DateTime.now() // cjlint-ignore !G.VAR.02 the variable threads state across loop/algorithm iterations (accumulator or framework context); narrowing its scope would change semantics

        while (counter.load() < id) {
            if (DateTime.now() - startTime > timeout) {
                throw TimeoutException("Timeout while waiting for ${id} to be reached. Current value: ${counter.load()}.")
            }
            sleep(Duration.millisecond * 10) // Sleep briefly to avoid busy waiting
        }
        counter.compareAndSwap(id, id + 1)
    }

    public func waitSpin(id: Int64): Unit {
        while (counter.load() < id) {
        }
        counter.compareAndSwap(id, id + 1)
    }
}
