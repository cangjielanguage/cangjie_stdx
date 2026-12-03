/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.net.http

import std.time.MonoTime

interface WebSocketConn {
    func readRaw(byteArray: Array<UInt8>): Int64
    func writeRaw(byteArray: Array<UInt8>): Unit
    func close(): Unit
    /*
     * drain bytes received but not yet read before the connection is torn
     * down: closing a TCP connection with unread data pending in the receive
     * buffer makes the kernel send a RST, which discards the Close frame
     * that has just been written to the wire, so the peer can no longer
     * read it. RFC 6455 7.1.1.
     */
    func drainForClose(): Unit
}

class WebSocketConn1 <: WebSocketConn {
    WebSocketConn1(let conn: BufferedConn) {}
    public func readRaw(byteArray: Array<UInt8>): Int64 {
        conn.readFull(byteArray)
    }

    public func writeRaw(byteArray: Array<UInt8>): Unit {
        conn.write(byteArray)
    }

    public func close(): Unit {
        conn.close()
    }

    /*
     * wait a short grace period for bytes still in flight, then drain the
     * receive buffer with a short read timeout until it stays empty, so
     * that closing the socket does not send a RST with unread data pending
     * and the Close frame written before can be read by the peer.
     * RFC 6455 7.1.1.
     */
    public func drainForClose(): Unit {
        // the grace period given to the peer to read the Close frame before
        // the receive buffer is drained and the connection is torn down.
        let gracePeriod = Duration.millisecond * 100
        // the read timeout used while draining the receive buffer before close.
        let drainTimeout = Duration.millisecond * 100
        sleep(gracePeriod)
        let savedTimeout = conn.readTimeout
        try {
            conn.readTimeout = Some(drainTimeout)
            let trash = Array<Byte>(4096, repeat: 0)
            // the total wall-clock budget for draining, so that a peer dribbling
            // bytes cannot hold the connection open for an unbounded time.
            let drainBudget = Duration.millisecond * 200
            let deadline = MonoTime.now() + drainBudget
            // the maximum number of bytes drained before closing.
            let maxDrainBytes: Int64 = 65536
            var drained: Int64 = 0
            while (drained < maxDrainBytes && MonoTime.now() < deadline) {
                let n = try {
                    conn.read(trash)
                } catch (_: Exception) {
                    break
                }
                if (n <= 0) {
                    break
                }
                drained += n
            }
        } finally {
            conn.readTimeout = savedTimeout
        }
    }
}
