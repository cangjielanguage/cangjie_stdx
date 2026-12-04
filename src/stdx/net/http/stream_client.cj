/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.net.http

import std.net.*
import std.io.*
import std.collection.*
import std.sync.{Monitor, AtomicInt64, AtomicUInt32}
import std.convert.Parsable
import stdx.log.Logger

enum ClientInitialHeadersState {
    | InitialHeadersPending
    | InitialHeadersWriting
    | InitialHeadersSent
    | InitialHeadersRejected
    | InitialHeadersRejectedAfterClaim
    | InitialHeadersPeerReset
    | InitialHeadersFailed
    | InitialHeadersLocallyAborted
    | InitialHeadersBodyStarted
}

enum ClientRequestBodyAction {
    | ClientRequestBodyWrite
    | ClientRequestBodySkip
    | ClientRequestBodyRetry
    | ClientRequestBodyFail
}


class ClientStream {
    let streamId: UInt32
    let engine: HttpClientEngine2
    // initialed when we use it
    var engineConn: ?Http2ClientEngineConn = None
    var streamEnd: Bool = false
    var status: Status = Idle
    // queues
    // outputQueue for request, inputQueue for response
    let inputQueue: ClosableBlockingQueue<Frame> = ClosableBlockingQueue<Frame>(Int64.Max)
    let outputQueue: SPMCLevelQueue<Frame>

    // for 100-continue
    var continueResponse: ?HttpResponse = None
    // for server push
    let pushStreams: ArrayList<Object> = ArrayList<Object>()
    var request: ?HttpRequest = None
    var response: ?HttpResponse = None
    // set true if request contains "expect: 100-continue" & request have body
    var expectContinuation: Bool = false
    var requestHasTrailer: Bool = false
    var requestBodySize: Int64 = -1
    // sync for 100-continue
    let continueMonitor: Monitor = Monitor()
    var respHasTrailer = false
    let logger: Logger
    let decoder: Decoder

    // flow control
    var localWindow: AtomicUInt32
    var remoteWindow: AtomicInt64
    let remoteWindowMonitor: Monitor = Monitor()

    // store header blocks, clear when read header end
    let headerfields = HeaderBlock()

    var readTimer = HttpTimer.empty
    var writeTimer = HttpTimer.empty
    var timeout: ?HttpTimeoutException = None
    var requestWriteFinished: Bool = false
    // error code of the RST_STREAM that terminated this stream, surfaced to
    // whoever is blocked reading the response instead of a bare "closed".
    // resetCode keeps the peer's numeric code: known codes map onto resetError,
    // while extension codes fall back to InternalError and would otherwise be
    // reported as code 2 in the message.
    var resetError: ?H2Error = None
    var resetCode: ?UInt32 = None
    var initialHeadersState: ClientInitialHeadersState = InitialHeadersPending

    init(streamId: UInt32, engine: HttpClientEngine2) {
        this.streamId = streamId
        this.engine = engine
        this.outputQueue = engine.outputQueue
        this.decoder = engine.decoder
        this.logger = engine.logger
        this.localWindow = AtomicUInt32(engine.localSettings[SettingsInitialWindowSize.code])
        this.remoteWindow = AtomicInt64(Int64(engine.remoteSettings[SettingsInitialWindowSize.code]))
        // initial status of push stream is ReservedRemote
        if (isPushStream(streamId)) {
            status = ReservedRemote
        }
    }

    func claimInitialHeaders(): ClientInitialHeadersState {
        remoteWindowMonitor.lock()
        match (initialHeadersState) {
            case InitialHeadersPending => initialHeadersState = InitialHeadersWriting
            case _ => ()
        }
        let state = initialHeadersState
        remoteWindowMonitor.unlock()
        return state
    }

    func completeInitialHeaders(): ClientInitialHeadersState {
        remoteWindowMonitor.lock()
        match (initialHeadersState) {
            case InitialHeadersWriting => initialHeadersState = InitialHeadersSent
            case _ => ()
        }
        let state = initialHeadersState
        remoteWindowMonitor.notifyAll()
        remoteWindowMonitor.unlock()
        return state
    }


    func waitForInitialHeaders(): Bool {
        remoteWindowMonitor.lock()
        while (true) {
            match (initialHeadersState) {
                case InitialHeadersPending => remoteWindowMonitor.wait()
                case InitialHeadersWriting => remoteWindowMonitor.wait()
                case _ => break
            }
        }
        let state = initialHeadersState
        let writeTimeout = timeout
        remoteWindowMonitor.unlock()
        match (state) {
            case InitialHeadersSent | InitialHeadersPeerReset => return true
            case InitialHeadersRejected | InitialHeadersRejectedAfterClaim => return false
            case _ =>
                if (let Some(t) <- writeTimeout) {
                    throw t
                }
                throw HttpException(
                    "HTTP/2 request stream '${streamId}' failed before the request body was sent.")
        }
    }


    func rejectInitialHeadersOnGoaway(): (ClientInitialHeadersState, Bool) {
        remoteWindowMonitor.lock()
        var closeStream = false
        match (initialHeadersState) {
            case InitialHeadersPending =>
                initialHeadersState = InitialHeadersRejected
            case InitialHeadersWriting | InitialHeadersSent | InitialHeadersBodyStarted |
                InitialHeadersPeerReset =>
                initialHeadersState = InitialHeadersRejectedAfterClaim
                closeStream = true
            case _ => ()
        }
        let state = initialHeadersState
        remoteWindowMonitor.notifyAll()
        remoteWindowMonitor.unlock()
        return (state, closeStream)
    }


    func failInitialHeaders(localAbort!: Bool): Unit {
        remoteWindowMonitor.lock()
        match (initialHeadersState) {
            case InitialHeadersRejected | InitialHeadersRejectedAfterClaim |
                InitialHeadersPeerReset | InitialHeadersLocallyAborted => ()
            case _ =>
                if (localAbort) {
                    initialHeadersState = InitialHeadersLocallyAborted
                } else {
                    initialHeadersState = InitialHeadersFailed
                }
        }
        remoteWindowMonitor.notifyAll()
        remoteWindowMonitor.unlock()
    }

    func handlePeerReset(errorCode: UInt32): Unit {
        remoteWindowMonitor.lock()
        resetCode = errorCode
        resetError = codeOf(errorCode)
        match (initialHeadersState) {
            case InitialHeadersWriting | InitialHeadersSent | InitialHeadersBodyStarted |
                InitialHeadersPeerReset =>
                initialHeadersState = InitialHeadersPeerReset
            case InitialHeadersFailed =>
                if (errorCode == NoError.code && timeout.isNone()) {
                    initialHeadersState = InitialHeadersPeerReset
                }
            case InitialHeadersRejected | InitialHeadersRejectedAfterClaim |
                InitialHeadersLocallyAborted => ()
            case _ => initialHeadersState = InitialHeadersFailed
        }
        remoteWindowMonitor.notifyAll()
        remoteWindowMonitor.unlock()
    }

    func markRequestBodyStarted(): ClientRequestBodyAction {
        remoteWindowMonitor.lock()
        let action = match (initialHeadersState) {
            case InitialHeadersSent =>
                initialHeadersState = InitialHeadersBodyStarted
                ClientRequestBodyWrite
            case InitialHeadersPeerReset => ClientRequestBodySkip
            case InitialHeadersRejected | InitialHeadersRejectedAfterClaim => ClientRequestBodyRetry
            case _ => ClientRequestBodyFail
        }
        remoteWindowMonitor.unlock()
        return action
    }

    func isGoawayRejected(): Bool {
        remoteWindowMonitor.lock()
        let rejected = match (initialHeadersState) {
            case InitialHeadersRejected | InitialHeadersRejectedAfterClaim => true
            case _ => false
        }
        remoteWindowMonitor.unlock()
        return rejected
    }

    func isPeerReset(): Bool {
        remoteWindowMonitor.lock()
        let peerReset = match (initialHeadersState) {
            case InitialHeadersPeerReset => true
            case _ => false
        }
        remoteWindowMonitor.unlock()
        return peerReset
    }

    func expireWriteTimeout(error: HttpTimeoutException): Bool {
        remoteWindowMonitor.lock()
        var shouldTimeout = false
        if (!requestWriteFinished) {
            shouldTimeout = match (initialHeadersState) {
                case InitialHeadersRejected | InitialHeadersRejectedAfterClaim |
                    InitialHeadersPeerReset | InitialHeadersFailed |
                    InitialHeadersLocallyAborted => false
                case _ =>
                    timeout = Some(error)
                    initialHeadersState = InitialHeadersLocallyAborted
                    true
            }
        }
        remoteWindowMonitor.notifyAll()
        remoteWindowMonitor.unlock()
        return shouldTimeout
    }

    func completeRequestWrite(): ?HttpTimeoutException {
        remoteWindowMonitor.lock()
        requestWriteFinished = true
        let writeTimeout = timeout
        remoteWindowMonitor.unlock()
        return writeTimeout
    }

    private func cleanupFailedRequestWrite(): Unit {
        if (isGoawayRejected()) {
            discardRequestStream()
        } else if (isPeerReset()) {
            discardBufferedResponseData()
        } else {
            close(Cancel)
        }
    }

    func shouldStopRequestBody(): Bool {
        remoteWindowMonitor.lock()
        let shouldStop = match (initialHeadersState) {
            case InitialHeadersRejected | InitialHeadersRejectedAfterClaim |
                InitialHeadersPeerReset | InitialHeadersFailed |
                InitialHeadersLocallyAborted => true
            case _ => false
        }
        remoteWindowMonitor.unlock()
        return shouldStop
    }


    func discardRequestStream(): Unit {
        status = Closed
        writeTimer.cancel()
        readTimer.cancel()
        closeConn()
        engine.purgeStream(streamId)
    }


    /**************************************** encode request & decode response ****************************************/
    /* this func should be called only once in a stream */
    func sendHeaders(req: HttpRequest): Unit {
        request = req
        requestHasTrailer = !req.trailers.isEmpty()
        requestBodySize = req.bodySize ?? -1
        match (request?.headers.getFirst("expect") ?? None) {
            case Some(v) =>
                let isContinue = v == "100-continue"
                expectContinuation = isContinue && !(req.body is HttpEmptyBody)
            case None => ()
        }
        engineConn = Http2ClientEngineConn(this)
        // start timer before write request
        writeTimer = HttpTimer(
            start: req.writeTimeout ?? engine.writeTimeout,
            task: {
                =>
                    let error = HttpTimeoutException("Write request timeout.")
                    if (expireWriteTimeout(error)) {
                        close(Cancel)
                    } else if (isGoawayRejected()) {
                        discardRequestStream()
                    }
            }
        )
        try {
            writeRequestHeaders()
        } catch (e: Exception) {
            if (let Some(t) <- timeout) {
                writeTimer.cancel()
                throw t
            }
            // Avoid sending RST_STREAM for peer-closed or GOAWAY-excluded streams.
            cleanupFailedRequestWrite()
            writeTimer.cancel()
            throw e
        }
    }

    func sendBody(): Bool {
        try {
            match (engine.beginRequestBody(this)) {
                case ClientRequestBodyWrite => writeRequestBody()
                case ClientRequestBodySkip => ()
                case ClientRequestBodyRetry => return false
                case ClientRequestBodyFail =>
                    throw HttpException(
                        "HTTP/2 request stream '${streamId}' is no longer accepted.")
            }
            if (let Some(t) <- completeRequestWrite()) {
                throw t
            }
            return !isGoawayRejected()
        } catch (e: Exception) {
            if (let Some(t) <- timeout) {
                throw t
            }
            cleanupFailedRequestWrite()
            throw e
        } finally {
            // stop timer after write request
            writeTimer.cancel()
        }
    }


    private func writeRequestHeaders(): Unit {
        httpLogDebug(logger, "[ClientStream#writeRequest] start write request of stream: ${streamId}")
        let req = request ?? throw HttpException("Internal error: request of stream '${streamId}' is None.")
        writeHeaders(requestBodySize == 0 && !requestHasTrailer && req.method != "CONNECT")
    }

    private func writeRequestBody(): Unit {
        let req = request ?? throw HttpException("Internal error: request of stream '${streamId}' is None.")
        if (expectContinuation) {
            waitContinue()
            match (continueResponse) {
                case Some(v) =>
                    if (v.status != 100) {
                        return
                    }
                case None => () // no 100-continue after timeout
            }
        }
        if (status == Closed || (engineConn?.quit ?? false)) {
            return
        }

        httpLogDebug(logger, "[ClientStream#writeRequest] start write body of stream: ${streamId}")
        if (requestBodySize != 0) {
            match (req.body) {
                case rb: HttpRawBody => writeRawBody(rb, requestHasTrailer)
                case body: InputStream => writeNormalBody(body, requestHasTrailer)
            }
        }
        httpLogDebug(logger, "[ClientStream#writeRequest] finish write body of stream: ${streamId}")
        if (requestHasTrailer) {
            let headers = FieldsList()
            for ((k, v) in req.trailers.map) {
                headers.add((k.toString(), v.toString()))
            }
            engineConn?.writeHeaders(headers, streamEnd: true)
            httpLogDebug(logger, "[ClientStream#writeRequest] finish write trailer of stream: ${streamId}")
        }
    }

    private func writeRawBody(rb: HttpRawBody, hasTrailer: Bool): Unit {
        var remaining = rb.length
        httpLogDebug(logger, "[ClientStream#writeRequest] writing body size = ${remaining}")
        var index = 0
        var maxFrameSize = min(Int64(engine.remoteSettings[SettingsMaxFrameSize.code]), remoteWindow.load())
        while (remaining > maxFrameSize) {
            if (status == Closed || (engineConn?.quit ?? false)) {
                return
            }
            if (maxFrameSize <= 0) {
                maxFrameSize = blockForWindowUpdate()
                continue
            }
            httpLogDebug(
                logger,
                "[ClientStream#writeRequest] maxFrameSize=${maxFrameSize} index=${index} remoteWindow=${remoteWindow.load()}"
            )
            engineConn?.writeBody(rb.rawBody[index..maxFrameSize + index], false)
            remaining -= maxFrameSize
            index += maxFrameSize
            maxFrameSize = min(Int64(engine.remoteSettings[SettingsMaxFrameSize.code]), remoteWindow.load())
        }
        httpLogDebug(
            logger,
            "[ClientStream#writeRequest] maxFrameSize=${maxFrameSize} index=${index} remoteWindow=${remoteWindow.load()}"
        )
        engineConn?.writeBody(rb.rawBody[index..], !hasTrailer)
    }

    private func writeNormalBody(body: InputStream, hasTrailer: Bool): Unit {
        // A previous send attempt on the same request (a transparent retry on
        // a fresh engine after the pooled connection died) may have consumed
        // part of the stream. HttpBufferedBody caches every chunk read so far:
        // replay the cached bytes before consuming the remaining stream,
        // mirroring the H1 writeBodyByCT/writeBodyByChunk behavior, so the
        // retried request carries the complete body instead of a truncated one.
        replayBufferedBody(body)
        // RFC 9113 section 6.9.1: a peer may advertise SETTINGS_INITIAL_WINDOW_SIZE of 0,
        // and until it grants credit no body byte can be sent. Probe the body with a
        // one-byte read (the probe buffer is never empty: an empty-buffer read has
        // implementation-defined behavior - custom streams may return 0 or throw, and
        // filling streams such as BufferedInputStream would block on a zero-size read).
        // On EOF the body is empty: no DATA frame is needed at all (a zero-length DATA
        // frame consumes no flow-control credit) - finish here with an empty DATA frame
        // carrying END_STREAM when there is no trailer; with a trailer the caller writes
        // it carrying the END_STREAM flag. Otherwise keep the first byte, block until the
        // peer opens the window, and merge it into the first full-size frame so a
        // zero-window start does not emit a standalone 1-byte DATA frame. The loop keeps
        // the original window-following read size, so producers which only supply
        // window-worth of data per round and then wait for it to be consumed still make
        // progress; frames are views of freshly allocated per-read buffers and are queued
        // by reference, so they never alias a buffer that is written again.
        // The probe also covers the replay above: the replayed cache may end
        // exactly on a stream window boundary (e.g. cache size == the server's
        // initial window), leaving remoteWindow at 0 here, and a zero-length
        // read below would otherwise make body.read return 0 and silently
        // truncate the remaining body.
        var maxFrameSize = min(Int64(engine.remoteSettings[SettingsMaxFrameSize.code]), remoteWindow.load())
        var firstByteToWrite: ?UInt8 = None
        if (maxFrameSize == 0) {
            if (status == Closed || (engineConn?.quit ?? false)) {
                return
            }
            let probe = Array<UInt8>(1, repeat: 0)
            let len = body.read(probe)
            if (len <= 0) {
                if (!hasTrailer) {
                    engineConn?.writeBody("".toArray(), true)
                }
                return
            }
            firstByteToWrite = probe[0]
            maxFrameSize = blockForWindowUpdate()
        }
        writeBodyFrames(body, hasTrailer, maxFrameSize, firstByte: firstByteToWrite)
    }

    private func replayBufferedBody(body: InputStream): Unit {
        if (let Some(bb) <- (body as HttpBufferedBody)) {
            let cached = bb.bytes
            var index = 0
            while (index < cached.size) {
                if (status == Closed || (engineConn?.quit ?? false)) {
                    return
                }
                var chunkCap = min(Int64(engine.remoteSettings[SettingsMaxFrameSize.code]),
                    remoteWindow.load())
                if (chunkCap <= 0) {
                    chunkCap = min(blockForWindowUpdate(),
                        Int64(engine.remoteSettings[SettingsMaxFrameSize.code]))
                    if (chunkCap <= 0) {
                        continue
                    }
                }
                let chunkLen = min(chunkCap, Int64(cached.size) - index)
                engineConn?.writeBody(cached[index..index + chunkLen], false)
                index += chunkLen
            }
        }
    }

    private func writeBodyFrames(body: InputStream, hasTrailer: Bool, frameSize: Int64,
        firstByte!: ?UInt8 = None): Unit {
        var maxFrameSize = frameSize
        var firstByteToWrite = firstByte
        while (true) {
            if (status == Closed || (engineConn?.quit ?? false)) {
                return
            }
            let buf = Array<UInt8>(maxFrameSize, repeat: 0)
            let len = match (firstByteToWrite) {
                case Some(v) =>
                    buf[0] = v
                    firstByteToWrite = None
                    // a 1-byte window credit makes buf[1..] empty; the stored byte is
                    // then the whole frame and merging would read into an empty buffer
                    if (maxFrameSize > 1) {
                        body.read(buf[1..]) + 1
                    } else {
                        1
                    }
                case None => body.read(buf)
            }
            if (len <= 0) {
                break
            }
            engineConn?.writeBody(buf[0..len], false)
            maxFrameSize = min(Int64(engine.remoteSettings[SettingsMaxFrameSize.code]), remoteWindow.load())
            if (maxFrameSize == 0) {
                maxFrameSize = blockForWindowUpdate()
            }
        }
        if (!hasTrailer) {
            engineConn?.writeBody("".toArray(), true)
        }
    }

    /* block when remote window is zero, and return new max frame size */
    private func blockForWindowUpdate(): Int64 {
        while (remoteWindow.load() <= 0 && status != Closed && !(engineConn?.quit ?? false)) {
            remoteWindowMonitor.lock()
            httpLogDebug(
                logger,
                "[ClientStream#blockForWindowUpdate] stream wait for window update, current window:${remoteWindow.load()}, stream.status: ${status}"
            )
            remoteWindowMonitor.wait(timeout: Duration.millisecond * 10)
            remoteWindowMonitor.unlock()
        }

        let maxFrameSize = min(Int64(engine.remoteSettings[SettingsMaxFrameSize.code]), remoteWindow.load())
        if (maxFrameSize == 0 && status != Closed && !(engineConn?.quit ?? false)) {
            throw HttpStreamException(FlowControlError, "Stream remote window is 0.")
        }
        return maxFrameSize
    }

    private func writeHeaders(streamEnd: Bool): Unit {
        let headers = FieldsList()
        let req = request.getOrThrow()
        let host = req.headers.getFirst("host") ?? throw HttpException("Required header 'Host' is not set.")
        let isWebsocket: Bool = match (req.headers.getFirst(":protocol")) {
            case Some(v) =>
                headers.add((":protocol", v))
                v == "websocket"
            case None => false
        }
        let authority = if (req.url.port.isEmpty()) {
            req.url.host + ":443"
        } else {
            req.url.host
        }
        var path: String
        // use proxy
        if (host != authority) {
            path = req.url.toString()
        } else if (req.url.path.isEmpty() && req.method == "OPTIONS") {
            path = ASTERISK
        } else {
            path = canonicalPath(req.url.rawPath)
            if (let Some(rawQuery) <- req.url.rawQuery && !rawQuery.isEmpty()) {
                // security: do not remove this read. Accessing url.query triggers
                // checkAndDecode on the raw query, rejecting literal control
                // characters and invalid escapes (including %00) before rawQuery
                // is written to the :path header.
                _ = req.url.query
                path += "?${rawQuery}"
            }
        }
        headers.add((":authority", authority))
        headers.add((":method", req.method))
        if (req.method != "CONNECT" || isWebsocket) {
            headers.add((":scheme", "https"))
            headers.add((":path", path))
        }

        for ((k, v) in req.headers.map) {
            if (H2_EXCLUDE_HEADERS.contains(k.toString())) {
                continue
            }
            // the h2 connection goes through a CONNECT tunnel, so the
            // request targets the origin server directly: proxy credentials
            // must not be forwarded (RFC 9110 11.7.1)
            if (engine.isToProxy && k == Str("proxy-authorization")) {
                continue
            }
            // we don't send content-length header
            if (k == Str("content-length") || k.startWith(b':')) {
                continue
            }

            headers.add((k.toString(), v.toString()))
        }
        engineConn?.writeHeaders(headers, streamEnd: streamEnd)
        httpLogDebug(logger, "[ClientStream#writeHeaders] finish write header of stream: ${streamId}")
    }

    /* wait up to 1s, if receive response end waiting immediately */
    private func waitContinue() {
        continueMonitor.lock()
        continueMonitor.wait(timeout: Duration.second)
        continueMonitor.unlock()
    }

    private func notifyContinue() {
        continueMonitor.lock()
        continueMonitor.notifyAll()
        continueMonitor.unlock()
    }

    /* use only when this stream is a push promised stream */
    func constructPushResponse(): HttpResponse {
        if (let Some(rsp) <- response) {
            return rsp
        }
        if (engineConn.isNone()) {
            engineConn = Http2ClientEngineConn(this)
        }

        request = decodeRequest()
        response = constructResponseInternal()
        response?._request = request.getOrThrow()
        return response.getOrThrow()
    }

    func constructResponse(): HttpResponse {
        // start readTimer
        // stop timer when stream end
        readTimer = HttpTimer(
            start: (request?.readTimeout ?? None) ?? engine.readTimeout,
            task: {
                =>
                    close(StreamClosed)
                    timeout = HttpTimeoutException("Receive response timeout for stream '${streamId}'.")
            }
        )

        if (expectContinuation) {
            httpLogDebug(logger, "[ClientStream#constructResponse] read continuation response")
            let resp = constructResponseInternal(continuation: true)
            expectContinuation = false
            // server skip 100-continue or meet error
            match (resp.status) {
                case 100 => continueResponse = resp
                case _ =>
                    resp._body = Http2ClientBodyProvider(engineConn.getOrThrow(), false)
                    response = resp
                    return resp
            }
        }
        response = constructResponseInternal()
        return response.getOrThrow()
    }

    private func constructResponseInternal(continuation!: Bool = false): HttpResponse {
        // block on decodeResponseHeader
        let (headers, status, hasBody) = try {
            decodeResponseHeader()
        } catch (e: Exception) {
            if (let Some(t) <- timeout) {
                throw t
            }
            readTimer.cancel()
            throw e
        }
        let req = request.getOrThrow()
        let isConnect = (req.method == "CONNECT" && status > 199 && status < 300)
        // evaluated up front: a pure header check, but calling it inside the
        // match pattern below would put a function call on the right side of
        // an operator (G.EXP.03)
        let websocket = isWebsocket()
        if (isConnect) {
            readTimer.cancel()
        }
        let body: InputStream = match {
            case isConnect && !websocket => engineConn.getOrThrow()
            case req.method != "HEAD" && hasBody && !continuation => Http2ClientBodyProvider(engineConn.getOrThrow(),
                isConnect)
            case _ => HttpEmptyBody.INSTANCE
        }

        let response = HttpResponseBuilder()
            .status(status)
            .version(HTTP2_0)
            .setHeaders(headers)
            .body(body)
            .request(req)
            .build()
        if (engine.localSettings[SettingsEnablePush.code] == 1) {
            response.pushResponses = pushStreams
        }
        return response
    }

    private func isWebsocket(): Bool {
        let req = request.getOrThrow()
        let ws = req.headers.getFirst(":protocol") ?? ""
        return ws == "websocket"
    }

    /* for push request, must no body */
    private func decodeRequest(): HttpRequest {
        // this request is from push frame, which doesn't have streamEnd flag
        let frame = match (inputQueue.dequeue().getOrThrow({=> HttpException("Response queue closed.")}) as FieldsFrame) {
            case Some(v) => v
            case None => throw HttpException("Push request not found.")
        }
        let headers = HttpHeaders()
        let requestBuilder = HttpRequestBuilder()

        var index = 1
        for ((key, values) in frame.fields) {
            match (key) {
                case ":authority" => headers.add("host", values)
                case ":path" => requestBuilder.url(values)
                case ":scheme" =>
                    if (values != "https") {
                        throw HttpException("Scheme must be 'https'.")
                    }
                case ":method" => requestBuilder.method(values)
                case _ =>
                    if (H2_EXCLUDE_HEADERS.contains(key)) {
                        continue
                    }
                    let value = values.split(",")
                    for (v in value) {
                        headers.add(key, v)
                    }
            }
            index++
        }
        requestBuilder.setHeaders(headers).version(HTTP2_0)
        return requestBuilder.build()
    }

    /* headers, response status, hasBody */
    private func decodeResponseHeader(): (HttpHeaders, UInt16, Bool) {
        httpLogDebug(logger, "[ClientStream#decodeResponseHeader] start decode headers")
        // The response never started: keep the established "Stream closed."
        // contract here even when the peer reset the stream, because callers
        // (and the API documentation) rely on that message for this stage.
        let frame = match (inputQueue.dequeue().getOrThrow({=> HttpException("Stream closed.")}) as FieldsFrame) {
            case Some(v) => v
            case None => throw HttpException("Response header not found.")
        }
        let headers = HttpHeaders()
        var status: UInt16 = 0
        httpLogDebug(logger, "[ClientStream#decodeResponseHeader] decode header ok")

        var index = 1
        for ((key, values) in frame.fields) {
            if (index != 1 && key.startsWith(":")) {
                throw HttpException("Malformed response.")
            }
            if (key == ":status") {
                status = UInt16.parse(values)
                continue
            }
            if (H2_EXCLUDE_HEADERS.contains(key)) {
                continue
            }
            if (key == "trailer") {
                respHasTrailer = true
            }
            // some header value contains comma, cannot split
            headers.add(key, values)
            index++
        }
        if (status == 0) {
            throw HttpException("Malformed response.")
        }
        return (headers, status, !frame.streamEnd)
    }

    func decodeTrailer(headerList: FieldsList): Unit {
        let trailers = HttpHeaders()

        for ((key, values) in headerList) {
            trailers.add(key, values)
        }
        let rsp = response.getOrThrow()
        checkTrailer(rsp)
        rsp._trailers = trailers
    }

    /**************************************** status machine ****************************************/
    /* process stream status before write frames */
    func preProcess(frame: Frame): Bool {
        match (frame) {
            case frame: DataFrame => return onDataWrite(frame)
            case frame: FieldsFrame => return onFieldsWrite(frame)
            case _: RstStreamFrame =>
                onRstWrite()
                return true
            case _: WindowUpdateFrame => return true
            case _ =>
                close(ProtocolError)
                throw HttpStreamException(ProtocolError, "Unexpected frame: '${frame}'.")
        }
    }

    private func onDataWrite(frame: DataFrame): Bool {
        if (shouldStopRequestBody()) {
            return false
        }
        match (status) {
            case Open =>
                if (frame.streamEnd) {
                    status = HalfClosedLocal
                }
            case HalfClosedRemote =>
                if (frame.streamEnd) {
                    status = Closed
                    engine.purgeStream(streamId)
                }
            case Closed => return false
            case _ => throw HttpConnectionException(ProtocolError, "Write data in '${status}' status.")
        }
        return true
    }

    private func onFieldsWrite(frame: FieldsFrame): Bool {
        if (shouldStopRequestBody()) {
            return false
        }
        match (status) {
            case Idle =>
                if (frame.streamEnd) {
                    status = HalfClosedLocal
                } else {
                    status = Open
                }
            case Open =>
                if (request?.trailers.isEmpty() ?? false) {
                    throw HttpConnectionException(ProtocolError, "Sent headers in 'Open' state: request has no trailer.")
                }
                if (!frame.streamEnd) {
                    throw HttpConnectionException(ProtocolError, "Trailer must have streamEnd flag.")
                }
                status = HalfClosedLocal
            case HalfClosedRemote =>
                if (request?.trailers.isEmpty() ?? false) {
                    throw HttpConnectionException(ProtocolError,
                        "Sent headers in 'HalfClosedRemote' state: request has no trailer.")
                }
                if (!frame.streamEnd) {
                    throw HttpConnectionException(ProtocolError, "Trailer must have streamEnd flag.")
                }
                status = Closed
                engine.purgeStream(streamId)
            case Closed => return false
            case _ => throw HttpConnectionException(ProtocolError,
                "Headers frame can only be sent in 'Idle', 'Open', or 'HalfClosedRemote' states.")
        }
        return true
    }

    /* write reset come from stream.close, only happen in user thread */
    private func onRstWrite(): Unit {
        failInitialHeaders(localAbort: true)
        status = Closed
        writeTimer.cancel()
        readTimer.cancel()
        // any frame enqueued between the abandon (close) and the input queue
        // close is stranded; re-credit the connection window for its data
        creditUnconsumedData()
        engine.purgeStream(streamId)
        closeConn()
    }

    /* process stream status after receive frames */
    func postProcess(frame: Frame): Unit {
        match (frame) {
            case frame: FieldsFrame => onFieldsRead(frame)
            case frame: DataFrame => onDataRead(frame)
            case frame: RstStreamFrame => onRstRead(frame)
            case frame: WindowUpdateFrame => onWindowUpdateRead(frame)
            case _ => throw HttpStreamException(ProtocolError, "Unexpected frame: '${frame}'.")
        }
        if ((status == Closed || status == HalfClosedRemote) && !inputQueue.isClosed()) {
            inputQueue.close()
        }
    }

    private func onDataRead(frame: DataFrame): Unit {
        streamEnd = frame.streamEnd
        if (streamEnd) {
            readTimer.cancel()
        }
        match (status) {
            case Open =>
                if (streamEnd) {
                    status = HalfClosedRemote
                }
            case HalfClosedLocal =>
                if (streamEnd) {
                    status = Closed
                    engine.purgeStream(streamId)
                }
            case HalfClosedRemote | Closed => throw HttpStreamException(StreamClosed,
                "Received data when remote closed.")
            case _ => throw HttpConnectionException(ProtocolError, "Received data in state '${status}'.")
        }
        if (frame.payloadLen > 0) {
            // NOTE: the stream window is re-credited only when the user consumes the
            // data (see onDataConsumed), never on arrival. Re-crediting on arrival
            // lets a malicious peer grow the buffered data unboundedly when the user
            // never reads the body.
            localWindow.fetchSub(frame.payloadLen)
        }
        if (frame.payloadLen == 0 && !frame.streamEnd) {
            // zero-length DATA without END_STREAM carries no data and consumes no
            // flow-control credit; enqueueing it into the unbounded inputQueue would
            // allow unbounded memory growth through empty frames. Drop it here.
            return
        }
        if (!inputQueue.enqueue(frame)) {
            // the stream is already closed and the frame will never be consumed,
            // re-credit the connection window so the peer can still send data
            engine.onConnDataConsumed(frame.payloadLen)
        }
    }

    /*
     * re-credit the stream window and the connection window when a DATA frame
     * has been consumed (dequeued by the user), see readBody/read of Http2ClientEngineConn
     */
    func onDataConsumed(payloadLen: UInt32): Unit {
        if (payloadLen == 0) {
            return
        }
        sendWindowUpdate(payloadLen)
        engine.onConnDataConsumed(payloadLen)
    }

    private func sendWindowUpdate(increment: UInt32): Unit {
        if (increment == 0) {
            return
        }
        localWindow.fetchAdd(increment)
        outputQueue.send(WindowUpdateFrame(streamId, increment), CONTROL_PRIORITY)
    }

    private func onFieldsRead(frame: FieldsFrame): Unit {
        streamEnd = frame.streamEnd
        if (streamEnd) {
            readTimer.cancel()
        }
        if (expectContinuation) {
            notifyContinue()
        }

        if (frame.pushId == 0) {
            onHeadersRead()
            inputQueue.enqueue(frame)
        } else {
            onPushRead()
            let pushStream = engine.getStream(frame.pushId).getOrThrow({
                => HttpException("Stream not found: push ID is '${frame.pushId}'.")
            })
            let fieldsFrame = FieldsFrame(frame.pushId, frame.fields)
            pushStream.inputQueue.enqueue(fieldsFrame)
        }
    }

    private func onHeadersRead(): Unit {
        match (status) {
            case Open =>
                if (streamEnd) {
                    status = HalfClosedRemote
                }
            case HalfClosedLocal =>
                if (streamEnd) {
                    status = Closed
                    engine.purgeStream(streamId)
                }
            // this case will occur when client receives PushPromise
            case ReservedRemote =>
                status = HalfClosedLocal
                if (streamEnd) {
                    status = Closed
                    engine.purgeStream(streamId)
                }
            case Closed => throw HttpConnectionException(StreamClosed, "Received headers frame in state 'Closed'.")
            case _ => throw HttpConnectionException(ProtocolError, "Received headers frame in state '${status}'.")
        }
    }

    private func onRstRead(frame: RstStreamFrame): Unit {
        httpLogDebug(logger, "[ClientStream#onRstRead] stream received reset: ${frame}")
        match (status) {
            case Idle => throw HttpConnectionException(ProtocolError, "Received rstStream frame on idle stream.")
            case _ =>
                handlePeerReset(frame.errorCode)
                status = Closed
                writeTimer.cancel()
                readTimer.cancel()
                // Keep queued response frames readable even if the reset arrives
                // before request writing finishes. The reader owns their DATA credit.
                engine.purgeStream(frame.streamId)
                closeConn()
        }
    }

    /* http_client will throw push if setting not allowed */
    private func onPushRead(): Unit {
        match (status) {
            case Idle => throw HttpConnectionException(ProtocolError, "Received push frame on idle stream.")
            case HalfClosedLocal | Open => ()
            case HalfClosedRemote => throw HttpStreamException(StreamClosed,
                "Received push frame in '${status}' status.")
            case Closed => throw HttpConnectionException(StreamClosed, "Received push frame in '${status}' status.")
            case _ => throw HttpConnectionException(ProtocolError, "Received push frame in '${status}' status.")
        }
    }

    private func onWindowUpdateRead(frame: WindowUpdateFrame): Unit {
        match (status) {
            case Idle => throw HttpConnectionException(ProtocolError, "Received window update frame on idle stream.")
            case _ => ()
        }
        if (remoteWindow.load() + Int64(frame.increment) > Int64(MAX_WINDOW)) {
            throw HttpConnectionException(FlowControlError, "Window overflow.")
        }
        remoteWindow.fetchAdd(Int64(frame.increment))
        // locked at func writeRequest write body
        remoteWindowMonitor.lock()
        remoteWindowMonitor.notifyAll()
        remoteWindowMonitor.unlock()
    }

    /**************************************** closing  ****************************************/
    func close(code: H2Error) {
        failInitialHeaders(localAbort: true)
        // close the input queue first: enqueue attempts after this point fail
        // and are re-credited by the enqueue site in onDataRead; frames already
        // enqueued are drained by creditUnconsumedData below
        closeConn()
        // buffered DATA frames will never be consumed by the user anymore,
        // re-credit the connection window (dequeue also works after close)
        creditUnconsumedData()
        // NOTE: do NOT set status to Closed here. The write thread relies on
        // the status to decide whether a RST for a stream that has never been
        // announced to the peer must be swallowed (see parseFrame): this close
        // may run before any frame of this stream reached the write thread,
        // and swallowing that RST is what advances lastSendId so that queued
        // headers of subsequent streams are not held back by the cache map.
        // The status is set to Closed by onRstWrite when the write thread
        // processes the RST; frames arriving in between are rejected by the
        // input queue close (enqueue failure) instead of the state machine.
        // shutdown all thread, change status
        outputQueue.send(RstStreamFrame(streamId, code.code), CONTROL_PRIORITY)
    }

    /*
     * re-credit the connection window for DATA frames which are still buffered in
     * the inputQueue and will never be consumed by the user; must only be called
     * when the stream is abandoned/reset, never on normal completion (the user
     * may still read the buffered body afterwards)
     */
    private func creditUnconsumedData(): Unit {
        while (let Some(frame) <- inputQueue.tryDequeue()) {
            if (let Some(df) <- (frame as DataFrame)) {
                engine.onConnDataConsumed(df.payloadLen)
            }
        }
    }

    func discardBufferedResponseData(): Unit {
        creditUnconsumedData()
    }

    func closeConn() {
        engineConn?.close()
        continueMonitor.lock()
        continueMonitor.notifyAll()
        continueMonitor.unlock()
        remoteWindowMonitor.lock()
        remoteWindowMonitor.notifyAll()
        remoteWindowMonitor.unlock()
        engine.wakeWindowWaiters()
    }
}

class Http2ClientEngineConn <: StreamingSocket {
    let stream: ClientStream
    let streamId: UInt32
    let inputQueue: ClosableBlockingQueue<Frame>
    let outputQueue: SPMCLevelQueue<Frame>

    var quit = false
    var bodyReadEnd = false
    var remaining: BytesIOStream = BytesIOStream()
    let logger: Logger

    init(stream: ClientStream) {
        this.stream = stream
        this.streamId = stream.streamId
        this.inputQueue = stream.inputQueue
        this.outputQueue = stream.outputQueue
        this.logger = stream.logger
    }

    public prop localAddress: SocketAddress {
        get() {
            return stream.engine.conn.socket.localAddress
        }
    }

    public prop remoteAddress: SocketAddress {
        get() {
            return stream.engine.conn.socket.remoteAddress
        }
    }

    public mut prop readTimeout: ?Duration {
        get() {
            return None
        }
        set(_) {
            throw HttpException("Cannot set timeout on HTTP/2 stream.")
        }
    }

    public mut prop writeTimeout: ?Duration {
        get() {
            return None
        }
        set(_) {
            throw HttpException("Cannot set timeout on HTTP/2 stream.")
        }
    }

    /* read raw bytes, normally used in upgraded protocol, e.g. websocket. */
    public func read(buf: Array<UInt8>): Int64 {
        if (buf.size == 0) {
            throw HttpException("Invalid argument 'buf': buffer is empty.")
        }
        if (remaining.remainLength > 0) {
            return remaining.read(buf)
        }
        let frame = inputQueue.dequeue()
        match (frame) {
            case Some(v) => match (v) {
                case f: DataFrame =>
                    // the data left the buffering queue, re-credit the flow control
                    // windows so the peer can keep sending on this connection
                    stream.onDataConsumed(f.payloadLen)
                    // not enough
                    return if (f.data.size <= buf.size) {
                    f.data.copyTo(buf, 0, 0, f.data.size)
                    f.data.size
                } else {
                    f.data.copyTo(buf, 0, 0, buf.size)
                    remaining.write(f.data[buf.size..])
                    buf.size
                }
                case _ =>
                    quit = true
                    throw HttpStreamException(ProtocolError, "WebSocket received unexpected frame: '${frame}'.")
            }
            case None =>
                quit = true
                throw HttpException("Failed to fetch data: connection is closed.")
        }
    }

    /* write raw bytes, normally used in upgraded protocol, e.g. websocket. */
    public func write(bytes: Array<UInt8>): Unit {
        writeBody(bytes, false)
    }

    /* for websocket close*/
    func writeWebSocketReset(): Unit {
        outputQueue.send(RstStreamFrame(streamId, Cancel.code), MESSAGE_PRIORITY)
    }

    /* receive field blocks (from encoder), send frames */
    func writeHeaders(fieldBlock: FieldsList, streamEnd!: Bool = false): Unit {
        if (quit || stream.isGoawayRejected() || stream.isPeerReset()) {
            return
        }
        checkHeaderListSize(fieldBlock)
        let fieldsFrame = FieldsFrame(streamId, fieldBlock, last: streamEnd)
        if (!outputQueue.send(fieldsFrame, MESSAGE_PRIORITY)) {
            if (stream.isGoawayRejected() || stream.isPeerReset()) {
                return
            }
            throw HttpException("Output queue closed while writing headers.")
        }
    }

    private func checkHeaderListSize(fields: FieldsList): Unit {
        let maxListSize = stream.engine.remoteSettings[SettingsMaxHeaderListSize.code]
        var totalSize: Int64 = 0
        for (field in fields) {
            totalSize += fieldSize(field)
        }
        if (totalSize > Int64(maxListSize)) {
            throw HttpException(
                "Request header list size '${totalSize}' exceeds maximum '${maxListSize}' set by peer's SETTINGS_MAX_HEADER_LIST_SIZE.")
        }
    }

    func writeBody(bytes: Array<UInt8>, streamEnd: Bool): Unit {
        if (quit || stream.isGoawayRejected() || stream.isPeerReset()) {
            return
        }
        let data = DataFrame(streamId, bytes, bytes.size, last: streamEnd)
        if (!outputQueue.send(data, MESSAGE_PRIORITY)) {
            if (stream.isGoawayRejected() || stream.isPeerReset()) {
                return
            }
            throw HttpException("Output queue closed while writing body.")
        }
        if (bytes.size > 0) {
            stream.remoteWindow.fetchSub(bytes.size)
        }
    }

    /**
     * Read the response body into buf, re-crediting the flow-control windows
     * as the data leaves the buffering queue, so the peer can keep sending on
     * this connection. Trailer fields are decoded after the body end.
     *
     * @param buf the buffer to read data into, must not be empty.
     * @return the number of bytes read; 0 when the body (and trailers) is
     * exhausted.
     *
     * @throws HttpException, if buf is empty, or the connection or stream is
     * closed while fetching data.
     * @throws HttpTimeoutException, if the read timeout expired.
     * @throws HttpStreamException, if an unexpected frame is received on the
     * stream.
     */
    func readBody(buf: Array<UInt8>): Int64 {
        if (buf.size == 0) {
            throw HttpException("Invalid argument 'buf': size is 0.")
        }
        if (bodyReadEnd && remaining.remainLength == 0) {
            return 0
        }
        if (remaining.remainLength > 0) {
            return remaining.read(buf)
        }
        while (true) {
            let frame = match (inputQueue.dequeue()) {
                case Some(v) => v
                case None =>
                    if (let Some(t) <- stream.timeout) {
                        throw t
                    }
                    stream.readTimer.cancel()
                    if (let Some(code) <- stream.resetError) {
                        let wireCode = stream.resetCode ?? code.code
                        throw HttpStreamException(code,
                            "Stream '${stream.streamId}' was reset by the peer, error code: ${wireCode}.")
                    }
                    throw HttpException("Failed to fetch data: connection or stream is closed.")
            }
            match (frame) {
                case f: DataFrame =>
                    // the data left the buffering queue, re-credit the flow control
                    // windows so the peer can keep sending on this connection
                    stream.onDataConsumed(f.payloadLen)
                    bodyReadEnd = f.streamEnd
                    let copyLen = min(buf.size, f.size)
                    // receive empty data frame but stream not end, there must be trailer
                    if (copyLen == 0) {
                        if (!f.streamEnd) {
                            // loop instead of recursing, a long run of empty
                            // frames must not build up call stack frames
                            continue
                        } else {
                            return 0
                        }
                    }
                    f.data.copyTo(buf, 0, 0, copyLen)
                    if (f.size > copyLen) {
                        remaining.write(f.data[copyLen..])
                    }
                    return copyLen
                case f: FieldsFrame =>
                    // read and decode trailer after read body end
                    // if no body but have trailer, must call body.read to get trailer
                    bodyReadEnd = true
                    stream.decodeTrailer(f.fields)
                    return 0
                case _ => throw HttpStreamException(ProtocolError, "Unexpected frame: '${frame}'.")
            }
        }
        return 0 // unreachable, the loop above only exits via return/throw
    }

    public func close(): Unit {
        // can not receive data if inputQueue closed
        if (!inputQueue.isClosed()) {
            inputQueue.close()
        }
        // cannot close outputQueue, it`s belong to connection
        quit = true
    }

    public func isClosed(): Bool {
        quit
    }

    public func toString(): String {
        "Client Stream"
    }
}

class Http2ClientBodyProvider <: InputStream & WebSocketConn & Resource {
    var readEnd = false
    let isConnect: Bool
    let conn: Http2ClientEngineConn
    init(conn: Http2ClientEngineConn, isConnect: Bool) {
        this.conn = conn
        this.isConnect = isConnect
    }

    public func read(buf: Array<Byte>): Int64 {
        if (isConnect) {
            throw HttpException("Cannot call read() on a CONNECT tunnel.")
        }
        if (readEnd) {
            return 0
        }
        let len = try {
            conn.readBody(buf)
        } catch (e: HttpStreamException) {
            // HttpStreamException is package-internal, while the response body
            // was always surfaced to callers as a public HttpException: keep
            // that contract so existing `catch (e: HttpException)` code still
            // handles a stream reset in the middle of a body.
            throw HttpException("Failed to fetch data: ${e.message}")
        }
        readEnd = len == 0
        return len
    }

    public func readRaw(byteArray: Array<UInt8>): Int64 {
        if (!isConnect) {
            throw HttpException("Cannot call readRaw() on non-CONNECT response.")
        }
        try {
            var len: Int64 = 0
            while (len < byteArray.size) {
                let singleReadLen = conn.read(byteArray[len..])
                if (singleReadLen == 0) {
                    break
                }
                len += singleReadLen
            }
            return len
        } catch (e: Exception) {
            throw ConnectionException("Connection closed.")
        }
    }

    public func writeRaw(byteArray: Array<UInt8>): Unit {
        if (!isConnect) {
            throw HttpException("Cannot write to non-CONNECT response.")
        }
        if (conn.quit) {
            throw ConnectionException("Connection closed.")
        }
        conn.write(byteArray)
    }

    public func close(): Unit {
        if (conn.quit) {
            conn.stream.discardBufferedResponseData()
            return
        }
        // ClientStream.close drains unread DATA and sends RST_STREAM.
        conn.stream.close(Cancel)
    }

    /*
     * HTTP/2 stream teardown is driven by the HTTP/2 layer itself (stream
     * reset), there is no TCP receive buffer to drain here.
     */
    public func drainForClose(): Unit {
        ()
    }

    public func isClosed(): Bool {
        conn.quit
    }
}
