/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.net.http

import std.net.*
import std.sync.*
import std.collection.*
import std.convert.Parsable
import stdx.encoding.url.*
import stdx.net.tls.common.*
import stdx.log.*

class HttpClient2 <: HttpClient {
    // store all connections, key is domain or host:port
    let engines = HashMap<ConnectMapKey, HttpClientEngine2>()
    // An origin can have several draining connections after successive GOAWAY frames.
    let closingEngines = HashMap<ConnectMapKey, ArrayList<HttpClientEngine2>>(0)
    let engineLock = Mutex()
    let connector: Connector
    let tlsConfig: TlsConfig
    let proxy: String
    let client: Client
    let logger: Logger
    // the cross-scheme proxy bypass warning is emitted at most once per client
    let crossSchemeProxyWarned = AtomicBool(false)
    let localSettings: Map<UInt16, UInt32> = HashMap<UInt16, UInt32>()
    let readTimeout: Duration
    let writeTimeout: Duration

    init(client: Client) {
        this.client = client
        this.connector = client.connector
        this.readTimeout = client.readTimeout
        this.writeTimeout = client.writeTimeout
        this.proxy = client.httpsProxy
        this.logger = client.logger
        // h2c not supported , so if it's plain connection throws
        this.tlsConfig = client
            .getTlsConfig()
            .getOrThrow({
                => HttpConnectionException(ProtocolError, "HTTP/2 client must have a tls config.")
            })

        localSettings.add(SettingsHeaderTableSize.code, client.headerTableSize)
        localSettings.add(SettingsEnablePush.code, if (client.enablePush) {
            1
        } else {
            0
        })
        localSettings.add(SettingsMaxConcurrentStreams.code, client.maxConcurrentStreams)
        localSettings.add(SettingsInitialWindowSize.code, client.initialWindowSize)
        localSettings.add(SettingsMaxFrameSize.code, client.maxFrameSize)
        localSettings.add(SettingsMaxHeaderListSize.code, client.maxHeaderListSize)
        localSettings.add(SettingsEnableConnectProtocol.code, 0)
        localSettings.add(SettingsNoRfc7540Priorities.code, 0)
        httpLogDebug(logger, "[HttpClient2#init] HttpClient2 initial success")
    }

    func close(): Unit {
        if (engines.isEmpty() && closingEngines.isEmpty()) {
            httpLogWarn(logger, "[HttpClient2#close] engines are empty.")
            return
        }
        synchronized(engineLock) {
            for (engine in engines.values()) {
                engine.close()
            }
            engines.clear()
            for (retired in closingEngines.values()) {
                for (engine in retired) {
                    engine.close()
                }
            }
            closingEngines.clear()
        }
        httpLogDebug(logger, "[HttpClient2#close] client closed")
    }

    public func request(req: HttpRequest): HttpResponse {
        return requestImpl(req, retryOnDeadConn: true, retryOnClosing: true)
    }

    private func requestImpl(req: HttpRequest, retryOnDeadConn!: Bool, retryOnClosing!: Bool): HttpResponse {
        // get engine, check engine status(rebuild if stream overflow or exception ocurred)
        if (req.url.scheme != "https") {
            throw HttpException("HTTP/2 requires HTTPS scheme.")
        }
        let (targetAddrPort, proxyAddrPort, isToProxy) = parseHostAndPort(req.url)
        if (req.headers.get("host").isEmpty()) {
            req.headers.set("host", "${targetAddrPort.addr}:${targetAddrPort.port}")
        }
        let connnectKey: ConnectMapKey = match ((isToProxy)) {
            case false => ConnectMapKey(targetAddrPort, None<AddrPort>, "")
            case true => ConnectMapKey(targetAddrPort, proxyAddrPort, resolveProxyAuth(req, proxy))
        }
        let (httpEngine, engineReused) = selectEngine(connnectKey, isToProxy)
        return executeRequest(req, httpEngine, engineReused, retryOnDeadConn: retryOnDeadConn,
            retryOnClosing: retryOnClosing)
    }

    // execute the request on the selected engine. a pooled engine may die
    // silently (e.g. the server closed the idle connection, restarted, or the
    // connection drifted). align with the H1 pool behavior: when the failure
    // is caused by a dead connection and the method is idempotent, transparently
    // retry once on a freshly created engine instead of failing the caller.
    // After peer GOAWAY, only requests rejected by that peer may be replayed.
    private func executeRequest(req: HttpRequest, httpEngine: HttpClientEngine2, engineReused: Bool,
        retryOnDeadConn!: Bool, retryOnClosing!: Bool): HttpResponse {
        let response = try {
            httpEngine.request(req)
        } catch (e: Exception) {
            if (retryOnDeadConn && engineReused && isIdempotentMethod(req.method)
                && (httpEngine.quit.load() || httpEngine.conn.isClosed())
                && !httpEngine.receivedGoaway.load()) {
                httpLogDebug(logger,
                    "[HttpClient2#request] dead engine detected, reconnect and resend request")
                // mark the engine dead so the engine selection below rebuilds it
                httpEngine.shutdown()
                // The failed send may have consumed the request body; do not replay it.
                return requestImpl(req, retryOnDeadConn: false, retryOnClosing: false)
            }
            throw e
        }

        if (let Some(v) <- response) {
            return v
        }
        // GOAWAY may reject a stream after body bytes were consumed. checkReq
        // preserves raw and empty bodies and buffers streamed bodies; lastStreamId
        // guarantees the peer did not process this stream, so the retry can replay it.
        if (retryOnClosing) {
            return requestImpl(req, retryOnDeadConn: retryOnDeadConn, retryOnClosing: false)
        }
        throw HttpException("HTTP/2 request could not be completed after connection reselection.")
    }

    // select the engine for the target, rebuilding it when it is dead, closing
    // or has exhausted its stream ids. the returned flag tells whether the
    // engine is reused from the engines map: only a pooled engine can have
    // died silently on the server side
    private func selectEngine(connnectKey: ConnectMapKey, isToProxy: Bool): (HttpClientEngine2, Bool) {
        synchronized(engineLock) {
            var httpEngine = match (engines.get(connnectKey)) {
                case Some(v) => v
                case None =>
                    httpLogDebug(logger, "[HttpClient2#request] start engine to ${connnectKey}")
                    let engine = createEngine(connnectKey, isToProxy)
                    engines.add(connnectKey, engine)
                    return (engine, false)
            }
            pruneClosingEngines(connnectKey)
            // if engine is closing, start a new engine
            if (httpEngine.quit.load() || httpEngine.conn.isClosed()) {
                if (!httpEngine.quit.load()) {
                    httpEngine.shutdown()
                }
                httpLogDebug(logger, "[HttpClient2#request] restart engine to ${connnectKey}")
                // route the current request to the new engine instead of the
                // dead one, which would fail with "Connection closed."
                return (rebuildEngine(connnectKey, isToProxy), false)
            }
            if (httpEngine.closing.load() || httpEngine.lastStreamId.load() >= httpEngine.maxStreamId.load()) {
                httpLogDebug(logger, "[HttpClient2#request] restart engine to ${connnectKey}")
                let engine = rebuildEngine(connnectKey, isToProxy)
                match (closingEngines.get(connnectKey)) {
                    case Some(retired) => retired.add(httpEngine)
                    case None => closingEngines.add(connnectKey, ArrayList<HttpClientEngine2>([httpEngine]))
                }
                return (engine, false)
            }
            return (httpEngine, true)
        }
    }

    private func pruneClosingEngines(key: ConnectMapKey): Unit {
        if (let Some(retired) <- closingEngines.get(key)) {
            retired.removeIf({ engine =>
                if (engine.quit.load()) {
                    return true
                }
                if (!engine.receivedGoaway.load() && engine.hasNoStreams()) {
                    engine.close()
                    return true
                }
                false
            })
            if (retired.isEmpty()) {
                closingEngines.remove(key)
            }
        }
    }

    // create a fresh engine for the key and register it, replacing the dead or
    // closing one previously mapped there
    private func rebuildEngine(connnectKey: ConnectMapKey, isToProxy: Bool): HttpClientEngine2 {
        let newHttpEngine = createEngine(connnectKey, isToProxy)
        engines.add(connnectKey, newHttpEngine)
        return newHttpEngine
    }

    private func isIdempotentMethod(method: String): Bool {
        return ["GET", "HEAD", "OPTIONS", "PUT", "DELETE", "TRACE"].contains(method.toAsciiUpper())
    }

    public func connect(req: HttpRequest): (HttpResponse, ?StreamingSocket) {
        let response = try {
            request(req)
        } catch (e: NegotiateException) {
            throw HttpException("The server doesn't support HTTP/2.")
        }
        var socket = None<StreamingSocket>
        if (response.status / 100 == 2) {
            socket = response._body as StreamingSocket
            response._body = HttpEmptyBody.INSTANCE
        }
        return (response, socket)
    }

    /*
     * do connection handshake in this func
     */
    func createEngine(key: ConnectMapKey, isToProxy: Bool): HttpClientEngine2 {
        var addrPort: AddrPort = match (isToProxy) {
            case false => key.addrPort
            case true => key.httpsProxy.getOrThrow()
        }
        let ips = IPAddress.resolve(addrPort.addr)
        if (ips.size == 0) {
            throw HttpException("Failed to resolve address '${addrPort.addr}'.")
        }
        let sa = IPSocketAddress(ips[0], addrPort.port)
        let tmpConn = match (isToProxy) {
            case false => connector(sa)
            case true => getTunnelConnector(key)
        }
        // alpnProtocolsList have been checked before HttpClient2 initial, no need to check again
        if (let Some(conn) <- (tmpConn as TlsConnection)) {
            if (logger.enabled(LogLevel.DEBUG)) {
                httpLogDebug(logger, "[HttpClient2#createEngine] Reused existing TLS connection.")
            }
            return HttpClientEngine2(conn, localSettings, logger, readTimeout, writeTimeout, isToProxy)
        }
        let tlsConn: TlsConnection
        try {
            // The TLS handshake always targets the origin server (also when it
            // happens inside a proxy tunnel), so certificates are verified
            // against the request host name.
            let effectiveConfig = withTlsServerNameFallback(tlsConfig, key.addrPort.addr)
            tlsConn = getGlobalTlsKit().getTlsClient(tmpConn, effectiveConfig, session: None)
        } catch (e: Exception) {
            tmpConn.close()
            throw e
        }

        let result: TlsHandshakeResult
        try {
            result = tlsConn.handshake(timeout: None)
        } catch (e: Exception) {
            tlsConn.close()
            throw e
        }
        if (logger.enabled(LogLevel.DEBUG)) {
            httpLogDebug(logger, "[HttpClient2#createEngine] TLS handshake result. TLS Version: ${result.version}, cipher suite: ${result.cipherSuite}")
        }
        if (result.alpnProtocol != "h2") {
            tlsConn.close()
            throw NegotiateException()
        }
        return HttpClientEngine2(tlsConn, localSettings, logger, readTimeout, writeTimeout, isToProxy)
    }

    /**
     * Establish the CONNECT tunnel to the https proxy.
     *
     * @throws HttpException, if the proxy replies to the CONNECT request with a non-2xx status;
     * the exception message carries the proxy status code, reason phrase and the
     * Proxy-Authenticate challenge (if present), e.g. "proxy CONNECT failed: 502 Bad Gateway".
     */
    func getTunnelConnector(key: ConnectMapKey): StreamingSocket {
        let addrPort = key.addrPort
        let headers = HttpHeaders()
        headers.add("Host", addrPort.addr + ":" + addrPort.port.toString())
        if (!key.proxyAuth.isEmpty()) {
            headers.add("proxy-authorization", key.proxyAuth)
        }
        httpLogDebug(logger, "[HttpClient2#getTunnelConnector] Client2_0 getTunnelConnector,host=${addrPort.addr}:${addrPort.port}")
        let (resp, conn) = client.connect(proxy, header: headers)
        if (conn.isNone()) {
            throw HttpException(proxyConnectErrorMessage(resp, logger))
        }
        return conn.getOrThrow()
    }

    func parseHostAndPort(url: URL): (AddrPort, ?AddrPort, Bool) {
        var proxyAddrPort: Option<AddrPort> = None<AddrPort>
        let targetAddr: String = url.hostName
        var targetport: String = url.port.ifEmpty("443")
        let targetAddrPort: AddrPort = AddrPort(targetAddr, targetport)
        var isToProxy: Bool = false
        let hostInNoProxy = matchNoProxy(url.hostName, url.port)
        if (proxy.isEmpty() && !hostInNoProxy) {
            // HTTP/2 targets always use TLS, so a configured httpProxy is ignored here
            warnIfCrossSchemeProxyIgnored(url)
        }
        if (!proxy.isEmpty() && !hostInNoProxy) {
            // check port
            // IPv6 is not considered yet
            let proxyUrl = URL.parse(proxy)
            let proxyAddr = proxyUrl.hostName
            let proxyPort = proxyUrl.port.ifEmpty("443")
            proxyAddrPort = AddrPort(proxyAddr, proxyPort)
            isToProxy = true
        }
        return (targetAddrPort, proxyAddrPort, isToProxy)
    }

    // Proxies are scheme-scoped and HTTP/2 targets always use TLS, so only httpsProxy is honored
    // here. When httpsProxy is absent, targets connect directly; a proxy configured for the other
    // scheme (httpProxy) is silently ignored. Warn once per HttpClient2 instance (the HTTP/1.1
    // and HTTP/2 clients behind one Client each emit their own warning) so the bypass is visible.
    // The one-shot flag is consumed only when the warning is actually emitted.
    private func warnIfCrossSchemeProxyIgnored(url: URL): Unit {
        if (client.httpProxy.isEmpty() || !logger.enabled(LogLevel.WARN)
            || !crossSchemeProxyWarned.compareAndSwap(false, true)) {
            return
        }
        httpLogWarn(logger,
            "[HttpClient2#request] httpProxy '${safeProxyUrl(client.httpProxy)}' does not apply to https targets; this request to host:${url.hostName} connects directly. Configure httpsProxy (or the https_proxy environment variable) if proxying is intended.")
    }
}

/*
 * for every single connection
 */
class HttpClientEngine2 {
    let conn: BufferedConn
    let quit: AtomicBool = AtomicBool(false)
    let closing: AtomicBool = AtomicBool(false)
    let receivedGoaway: AtomicBool = AtomicBool(false)
    // whether this engine's connection goes through a CONNECT tunnel;
    // tunnel requests are sent to the origin server, so proxy credentials
    // must never be serialized onto these streams
    let isToProxy: Bool
    // max stream id can be create in this connection, can be changed by goaway
    let maxStreamId: AtomicUInt32 = AtomicUInt32(MAX_STREAM_ID)

    var localWindow: AtomicUInt32 = AtomicUInt32(DEFAULT_WINDOW_SIZE)
    var remoteWindow: AtomicUInt32 = AtomicUInt32(DEFAULT_WINDOW_SIZE)
    let remoteWindowMonitor: Monitor = Monitor()

    // streams.size is num of normal stream + push stream
    let streams: Map<UInt32, ClientStream> = HashMap<UInt32, ClientStream>()
    let streamsLock = Mutex()

    let encoder: Encoder
    let decoder: Decoder
    let fieldsWriter: FieldsWriter

    // headers & continuation will be in FieldsFrame
    let outputQueue: SPMCLevelQueue<Frame> = SPMCLevelQueue<Frame>(2)

    // Active stream count that created by client
    let activeClientStreamNum: AtomicUInt32 = AtomicUInt32(0)
    // Active stream count that created by server
    let activePPStreamNum: AtomicUInt32 = AtomicUInt32(0)
    // last ids
    let lastStreamId: AtomicUInt32 = AtomicUInt32(0)
    let lastPPStreamId: AtomicUInt32 = AtomicUInt32(0)
    // setting record: send in write thread, receive in read thread
    let settingsWaitingQueue = ClosableBlockingQueue<(?Map<UInt16, UInt32>, Timer)>(Int64.Max)

    // ping record
    let pingWaitingqueue = ClosableBlockingQueue<Timer>(Int64.Max)
    let localSettings: Map<UInt16, UInt32>
    let remoteSettings: Map<UInt16, UInt32> = initializeSettings()

    let logger: Logger

    // timeout
    let readTimeout: Duration
    let writeTimeout: Duration

    init(socket: StreamingSocket, settings: Map<UInt16, UInt32>, logger: Logger, readTimeout: Duration,
        writeTimeout: Duration, isToProxy: Bool) {
        this.conn = BufferedConn(socket)
        this.conn.logger = logger
        this.fieldsWriter = FieldsWriter(conn.bufferedWriter)
        this.localSettings = settings
        this.logger = logger
        this.encoder = Encoder(name: "HttpClientEngine2", _logger: logger)
        this.decoder = Decoder(encoder, name: "HttpClientEngine2", _logger: logger)
        this.readTimeout = readTimeout
        this.writeTimeout = writeTimeout
        this.isToProxy = isToProxy

        // init SETTINGS_HEADER_TABLE_SIZE by user config
        decoder.setHeaderTableSizeLimit(Int64(localSettings[SettingsHeaderTableSize.code]))
        encoder.setHeaderTableSizeLimit(Int64(localSettings[SettingsHeaderTableSize.code]))
        // SETTINGS_MAX_HEADER_LIST_SIZE
        decoder.maxHeaderListSize = Int64(localSettings[SettingsMaxHeaderListSize.code])

        startSendLoop()
        exchangePreface(conn)
        startReceiveLoop()
    }

    private func exchangePreface(conn: BufferedConn): Unit {
        conn.write(PREFACE)
        SettingsFrame(localSettings).writeTo(conn.bufferedWriter)
        settingsWaitingQueue.enqueue(
            (None, Timer.once(Duration.minute) {=> close(code: SettingsTimeout, msg: "settings timeout!")}))
        // receive initial setting
        let initialSettingFrame = match (Frame.read(conn)) {
            case Some(v) => v as SettingsFrame
            case None =>
                conn.close()
                throw HttpException("HTTP/2 connection initialization failed.")
        }
        match (initialSettingFrame) {
            case Some(v) => onSettingsRead(v)
            case None =>
                conn.close()
                throw HttpException("HTTP/2 connection initialization failed.")
        }
        httpLogDebug(logger, "[HttpClientEngine2#exchangePreface] HTTP/2 connection initial success")
    }

    private func startSendLoop() {
        spawn {
            sendRequestFrames()
        }
    }

    private func startReceiveLoop() {
        spawn {
            httpLogTrace(logger, "[HttpClientEngine2#startReceiveLoop] read thread start")
            try {
                do {
                    receiveResponse()
                } while (!quit.load())
            } catch (e: HttpConnectionException) {
                // RFC 9113 5.4.1: a connection error must tear the connection
                // down, otherwise the engine stays in the pool as a zombie and
                // every later request blocks until readTimeout.
                httpLogWarn(logger,
                    "[HttpClientEngine2#startReceiveLoop] connection exception occurred in read thread: ${e.message}")
                if (!quit.load()) {
                    // a broken connection has nothing left to drain: tear it
                    // down at once instead of waiting out the graceful delay
                    close(code: e.h2Error, msg: e.message, graceful: false)
                }
            } catch (e: Exception) {
                httpLogWarn(logger,
                    "[HttpClientEngine2#startReceiveLoop] exception occurred in read thread: ${e.message}")
                if (!quit.load()) {
                    close(code: H2Error.InternalError, msg: e.message, graceful: false)
                }
            }
        }
    }

    private func sendRequestFrames() {
        // record last sent max streamid
        var lastSendId: UInt32 = 0
        // cache frames which should not send
        let cacheMap = HashMap<UInt32, ArrayList<Frame>>()
        httpLogDebug(logger, "[HttpClientEngine2#sendRequestFrames] write thread start")
        var stream: ?ClientStream = None
        while (!quit.load()) {
            let frame = takeFrame(cacheMap, lastSendId + 2) ?? continue
            httpLogTrace(logger, "[HttpClientEngine2#sendRequestFrames] send frame ${frame}")
            try {
                if (frame is UnblockFrame && receivedGoaway.load()) {
                    if (hasNoStreams()) {
                        shutdown()
                    }
                    continue
                }
                // global frames
                if (frame.streamId == 0) {
                    preProcessGlobalFrame(frame)
                    frame.writeTo(conn.bufferedWriter)
                    continue
                }
                // if stream is None, then it`s already purged
                try {
                    stream = getStream(frame) ?? continue
                } catch (e: HttpConnectionException) {
                    continue
                }
                let parseResult = parseFrame(stream.getOrThrow(), frame, cacheMap, lastSendId)
                // update value of lastSendId, if has remaining cached frame, no update
                if (parseResult && !cacheMap.contains(lastSendId + 2)) {
                    lastSendId = max(lastSendId, frame.streamId)
                }
            } catch (e: HttpStreamException) {
                httpLogWarn(logger, "[HttpClientEngine2#sendRequestFrames] stream exception occurred: ${e.message}")
                stream?.close(e.h2Error)
            } catch (e: HttpConnectionException) {
                httpLogWarn(logger, "[HttpClientEngine2#sendRequestFrames] connection exception occurred: ${e.message}")
                close(code: e.h2Error, msg: e.message, graceful: false)
            } catch (e: ConnectionException | SocketException) {
                if (!quit.load()) {
                    shutdown()
                    httpLogWarn(logger,
                        "[HttpClientEngine2#sendRequestFrames] SocketException during sending request: ${e.message}")
                } else {
                    httpLogDebug(logger,
                        "[HttpClientEngine2#sendRequestFrames] engine already quit, ignore SocketException")
                }
            } catch (e: Exception) {
                httpLogWarn(logger,
                    "[HttpClientEngine2#sendRequestFrames] exception occurred in write thread: ${e.message}")
                close(code: H2Error.InternalError, msg: e.message, graceful: false)
                throw e
            }
        }
    }

    private func takeFrame(cacheMap: HashMap<UInt32, ArrayList<Frame>>, lastSendId: UInt32): ?Frame {
        // find frame from cacheMap first, if None receive from queue
        if (let Some(list) <- cacheMap.get(lastSendId)) {
            httpLogDebug(logger, "[HttpClientEngine2#sendRequestFrames] send cached fieldsFrame: ${lastSendId}")
            // already checked, must have value
            let first = list.remove(at: 0)
            if (list.isEmpty()) {
                cacheMap.remove(lastSendId)
            }
            first
        } else {
            outputQueue.receive()
        }
    }

    private func parseFrame(stream: ClientStream, frame: Frame, cacheMap: HashMap<UInt32, ArrayList<Frame>>,
        lastSendId: UInt32): Bool {
        match (frame) {
            case frame: FieldsFrame =>
                // only headers can hit this if , mustn`t happen in trailers
                // cache headers, resend when previous header is sent
                if (frame.streamId > lastSendId + 2) {
                    let list = cacheMap.getIfAbsent(frame.streamId, ArrayList<Frame>())
                    list.add(frame)
                    return false
                }
                if (stream.status == Idle) {
                    let (initialHeadersState, discardStream) = synchronized(streamsLock) {
                        if (quit.load()) {
                            stream.failInitialHeaders(localAbort: false)
                            (InitialHeadersFailed, false)
                        } else if (closing.load()) {
                            // An idle stream has not reached the peer, regardless of lastStreamId.
                            stream.rejectInitialHeadersOnGoaway()
                        } else {
                            (stream.claimInitialHeaders(), false)
                        }
                    }
                    if (discardStream) {
                        stream.discardRequestStream()
                        return true
                    }
                    match (initialHeadersState) {
                        case InitialHeadersRejected | InitialHeadersFailed |
                            InitialHeadersLocallyAborted | InitialHeadersRejectedAfterClaim =>
                            stream.discardRequestStream()
                            return true
                        case InitialHeadersWriting => ()
                        case _ =>
                            throw HttpConnectionException(ProtocolError, "Unexpected initial HEADERS state.")
                    }
                    if (!stream.preProcess(frame)) {
                        return true
                    }
                    fieldsWriter.streamId = frame.streamId
                    fieldsWriter.streamEnd = frame.streamEnd
                    frame.writeTo(fieldsWriter, encoder)
                    match (stream.completeInitialHeaders()) {
                        case InitialHeadersSent | InitialHeadersPeerReset => ()
                        case InitialHeadersLocallyAborted where !quit.load() =>
                            // Keep the stream registered until the writer processes its reset.
                            ()
                        case _ => stream.discardRequestStream()
                    }
                } else {
                    if (!stream.preProcess(frame)) {
                        return true
                    }
                    fieldsWriter.streamId = frame.streamId
                    fieldsWriter.streamEnd = frame.streamEnd
                    frame.writeTo(fieldsWriter, encoder)
                }
            case frame: WindowUpdateFrame => frame.writeTo(conn.bufferedWriter)
            case frame: RstStreamFrame =>
                let isIdle = stream.status == Idle
                if (!stream.preProcess(frame)) {
                    return true
                }
                if (!isIdle) {
                    frame.writeTo(conn.bufferedWriter)
                }
            case frame: DataFrame =>
                // cache data frame, if id bigger than last sent,put it in cache map
                if (frame.streamId > lastSendId + 2) {
                    let list = cacheMap[frame.streamId]
                    list.add(frame)
                    return false
                }
                // flow control
                waitWindow(stream, frame.payloadLen)
                if (quit.load() || stream.shouldStopRequestBody()) {
                    return true
                }
                try {
                    if (!stream.preProcess(frame)) {
                        return true
                    }
                } catch (e: HttpConnectionException) {
                    return false
                }
                frame.writeTo(conn.bufferedWriter)
                remoteWindow.fetchSub(frame.payloadLen)
            case _ => throw HttpException("Frame '${frame}' should not appear in this context.")
        }
        return true
    }

    private func waitWindow(stream: ClientStream, size: UInt32): Unit {
        while (size > remoteWindow.load() && !quit.load() && !stream.shouldStopRequestBody()) {
            remoteWindowMonitor.lock()
            if (size > remoteWindow.load() && !quit.load() && !stream.shouldStopRequestBody()) {
                httpLogDebug(logger,
                    "[HttpClientEngine2#waitWindow] connection wait for window update, current window:${remoteWindow.load()}, toWrite payloadLen:${size}"
                )
                remoteWindowMonitor.wait(timeout: Duration.millisecond * 10)
            }
            remoteWindowMonitor.unlock()
        }
    }

    func wakeWindowWaiters(): Unit {
        remoteWindowMonitor.lock()
        remoteWindowMonitor.notifyAll()
        remoteWindowMonitor.unlock()
    }

    private func receiveResponse(): Unit {
        let frame: Frame
        try {
            frame = match (Frame.read(conn, maxFrameSize: localSettings[SettingsMaxFrameSize.code])) {
                case Some(v) => v
                case None => return
            }
            httpLogTrace(logger, "[HttpClientEngine2#receiveResponse] receive frame:${frame}")
        } catch (e: HttpStreamException) {
            httpLogWarn(logger,
                "[HttpClientEngine2#receiveResponse] stream exception occurred when reading response: ${e}")
            return
        } catch (e: HttpConnectionException) {
            httpLogWarn(logger,
                "[HttpClientEngine2#receiveResponse] connection exception occurred when reading response: ${e}")
            close(code: e.h2Error, msg: e.message, graceful: false)
            throw HttpException("Error occurred when reading frames.")
        } catch (e: ConnectionException | SocketException) {
            if (!quit.load()) {
                shutdown()
                httpLogWarn(logger,
                    "[HttpClientEngine2#receiveResponse] SocketException during receiving response: ${e.message}")
            } else {
                httpLogDebug(logger, "[HttpClientEngine2#receiveResponse] engine already quit, ignore SocketException")
            }
            return
        }

        //handle global frame
        if (frame.streamId == 0) {
            postProcessGlobalFrame(frame)
            return
        }

        //handle other frames
        match (frame) {
            case hf: HeadersFrame => readAndDecodeHeaders(hf.streamId, hf.fieldBlock, hf.headerEnd, hf.streamEnd)
            case pf: PushFrame =>
                if (localSettings[SettingsEnablePush.code] == 0) {
                    throw HttpConnectionException(ProtocolError, "Received unexpected PushPromise frame.")
                }
                createPushStream(pf)
                readAndDecodeHeaders(pf.streamId, pf.fieldBlock, pf.headerEnd, false, pushId: pf.promisedId)
            // connection level flow control: the connection window is only re-credited
            // when the DATA frame is consumed (dequeued by the user) or dropped, never
            // on arrival. Re-crediting on arrival lets a malicious server grow the
            // buffered response body unboundedly when the user never reads it.
            case df: DataFrame =>
                localWindow.fetchSub(df.payloadLen)
                processStream(df)
            case _ => processStream(frame)
        }
    }

    /**
     * Decode the field block of a response: the first HEADERS/PUSH_PROMISE
     * frame (already read) plus all its CONTINUATION frames.
     *
     * Limit the total wire bytes buffered for one field block: a malicious
     * server can either keep the header block open (never set END_HEADERS)
     * to grow memory unboundedly, or deliver an oversized block in a single
     * HEADERS frame when the advertised SETTINGS_MAX_FRAME_SIZE exceeds
     * this limit. The first frame is checked before any buffering, and the
     * accumulated size is re-checked on every CONTINUATION frame.
     * NOTE: maxHeaderListSize bounds the decoded header list size
     * (RFC 9113, section 6.5.2); the wire envelope above it covers the
     * HPACK Huffman expansion (see MAX_HEADER_BLOCK_WIRE_FACTOR). The
     * authoritative decoded-size check still happens in Decoder.decode.
     * See also RFC 9113, sections 10.5 and 10.5.1 (Limits on Field Block
     * Size); closing the connection releases the block from further
     * processing.
     *
     * @param streamId the stream the field block belongs to.
     * @param fieldBlock payload of the first HEADERS/PUSH_PROMISE frame.
     * @param headerEndFlag whether END_HEADERS is set on the first frame.
     * @param streamEndFlag whether END_STREAM is set on the first frame.
     * @param pushId the promised stream id of a PUSH_PROMISE, 0 otherwise.
     *
     * @throws HttpConnectionException, if the field block exceeds the wire
     * envelope (ENHANCE_YOUR_CALM), or the CONTINUATION sequence is missing
     * or interrupted (ProtocolError).
     * @throws HpackException, if decoding the field block fails.
     * @throws SocketException, ConnectionException or TlsException, if
     * something wrong with the socket while reading CONTINUATION frames.
     */
    private func readAndDecodeHeaders(streamId: UInt32, fieldBlock: Array<UInt8>, headerEndFlag: Bool,
        streamEndFlag: Bool, pushId!: UInt32 = 0): Unit {
        let blockLimit = min(decoder.maxHeaderListSize * MAX_HEADER_BLOCK_WIRE_FACTOR,
            MAX_HEADER_BLOCK_WIRE_CAP)
        var blockBytes = Int64(fieldBlock.size)
        if (blockLimit > 0 && blockBytes > blockLimit) {
            throw HttpConnectionException(EnhanceYourCalm,
                "Accumulated header block size '${blockBytes}' exceeds maximum header list size '${blockLimit}'.")
        }
        let fieldsBlocks = ArrayList<UInt8>()
        fieldsBlocks.add(all: fieldBlock)
        var headerEnd = headerEndFlag

        while (!headerEnd) {
            let cf = Frame
                .read(conn, maxFrameSize: localSettings[SettingsMaxFrameSize.code])
                .getOrThrow(
                    {
                        => HttpConnectionException(ProtocolError,
                            "Headers and continuation frames should be continuous on connection level.")
                    }) as ContinuationFrame ?? throw HttpConnectionException(ProtocolError, // cjlint-ignore !G.EXP.03
                "Headers and continuation frames should be continuous on connection level.")

            if (cf.streamId != streamId) {
                throw HttpConnectionException(ProtocolError, "Unexpected Continuation on stream '${streamId}'.")
            }
            blockBytes += Int64(cf.fieldBlock.size)
            if (blockLimit > 0 && blockBytes > blockLimit) {
                throw HttpConnectionException(EnhanceYourCalm,
                    "Accumulated header block size '${blockBytes}' exceeds maximum header list size '${blockLimit}'.")
            }
            fieldsBlocks.add(all: cf.fieldBlock)
            headerEnd = cf.headerEnd
        }

        let fieldsList = decodeFields(decoder, fieldsBlocks)

        let fieldsFrame = FieldsFrame(streamId, fieldsList, last: streamEndFlag, pushId: pushId)
        processStream(fieldsFrame)
    }

    private func processStream(frame: Frame): Unit {
        let stream: ClientStream = match (getStream(frame)) {
            case Some(v) => v
            // receive frame from purged streams or shutdown frame ,ignore
            case None =>
                httpLogDebug(logger, "[HttpClientEngine2#processStream] get stream failed ${frame.streamId}")
                // the frame is dropped without being buffered, re-credit the
                // connection window so the peer can still send data on other streams
                if (let Some(df) <- (frame as DataFrame)) {
                    sendWindowUpdate(df.payloadLen)
                }
                return
        }
        try {
            stream.postProcess(frame)
        } catch (e: HttpConnectionException) {
            httpLogWarn(logger, "[HttpClientEngine2#processStream] connection exception occurred: ${e}")
            close(code: e.h2Error, msg: e.message, graceful: false)
            throw e
        } catch (e: HttpStreamException) {
            httpLogWarn(logger, "[HttpClientEngine2#processStream] stream exception occurred: ${e}")
            // the frame was rejected before being buffered, re-credit the
            // connection window so the peer can still send data on other streams
            if (let Some(df) <- (frame as DataFrame)) {
                sendWindowUpdate(df.payloadLen)
            }
            stream.close(e.h2Error)
        }
    }

    func createPushStream(frame: PushFrame): Unit {
        let pushId = frame.promisedId
        if (pushId % 2 != 0) {
            throw HttpConnectionException(ProtocolError, "Push stream identifier '${pushId}' must be even.")
        }
        if (pushId <= lastPPStreamId.load()) {
            throw HttpConnectionException(ProtocolError, "Push stream identifier '${pushId}' is not greater than previous.")
        }
        if (activePPStreamNum.load() >= remoteSettings[SettingsMaxConcurrentStreams.code]) {
            return
        }
        let stream = match (getStream(frame)) {
            case Some(v) => v
            case None => throw HttpConnectionException(ProtocolError, "Received push from unknown stream '${frame}'.")
        }
        lastPPStreamId.store(pushId)
        activePPStreamNum.fetchAdd(1)
        let pushStream = ClientStream(pushId, this)
        synchronized(streamsLock) {
            streams.add(pushId, pushStream)
        }
        stream.pushStreams.add(pushStream)
        httpLogDebug(logger,
            "[HttpClientEngine2#createPushStream] received server push on id:${frame.streamId}, push id:${pushId}")
    }

    /*
     * @returns None if the connection stopped admitting requests before stream creation, or if
     *          GOAWAY excluded this stream, even if request bytes were already written.
     *
     * @throws HttpException if the request is invalid (e.g. forbidden trailer
     *          fields, TRACE/CONNECT carrying trailers, stream limits reached)
     */
    func request(req: HttpRequest): ?HttpResponse {
        if (req.method == "CONNECT" && remoteSettings[SettingsEnableConnectProtocol.code] == 0) {
            throw HttpException("Target HTTP/2 server doesn't allow CONNECT method.")
        }
        checkUserAgent(req._version, req.headers)
        // sender-side validation for user-set trailers, symmetric with H1
        checkUserTrailersForSend(req)
        // parity with H1: validate the user-declared trailer names
        // (isReq=false: client-side pre-validation throws HttpException,
        //  not the server-side HttpStatusException)
        checkTrailerInHeader(req.headers, false)
        // parity with the H1 send path: TRACE/CONNECT must not carry trailers
        if (req.method == "TRACE" || req.method == "CONNECT") {
            if (let Some(tr) <- req._trailers) {
                if (!tr.isEmpty()) {
                    throw HttpException("Request method '${req.method}' does not support trailers.")
                }
            }
        }

        let stream: ClientStream = match (send(req)) {
            case Some(v) => v
            case None => return None
        }
        // block in receive
        httpLogDebug(logger,
            "[HttpClientEngine2#request] write request on ${stream.streamId} finished, wait for receiving response")
        try {
            return Some(receive(stream))
        } catch (e: Exception) {
            if (stream.isGoawayRejected()) {
                return None
            }
            throw e
        }
    }


    private func send(request: HttpRequest): ?ClientStream {
        if (conn.isClosed()) {
            return None
        }
        // throw to user thread, doesn't affect existing thread
        // remote limit N means at most N concurrent client streams (RFC 9113 5.1.2: MUST NOT exceed
        // the peer's limit), so the stream is denied when active count has already reached N
        // read the limit once so the check and the message report the same value
        let maxConcurrentStreams = remoteSettings[SettingsMaxConcurrentStreams.code]
        if (activeClientStreamNum.fetchAdd(1) >= maxConcurrentStreams) {
            activeClientStreamNum.fetchSub(1)
            // try to block follow requests instead of throw exception
            throw HttpException(
                "Active streams count '${maxConcurrentStreams}' reaches limit."
            )
        }

        var createdStream: ?ClientStream = None
        // Serialize initial HEADERS enqueue with the GOAWAY closing transition.
        synchronized(streamsLock) {
            if (!closing.load() && !quit.load() && !conn.isClosed()) {
                let streamId: UInt32
                if (lastStreamId.compareAndSwap(0, 1)) {
                    streamId = lastStreamId.load()
                } else {
                    streamId = lastStreamId.fetchAdd(2) + 2
                }
                let stream = ClientStream(streamId, this)
                streams.add(streamId, stream)
                createdStream = Some(stream)
                if (activeClientStreamNum.load() == 1 && streamId != 1) {
                    sendPing()
                }
                stream.sendHeaders(request)
            }
        }
        let stream = match (createdStream) {
            case Some(v) => v
            case None =>
                activeClientStreamNum.fetchSub(1)
                return None
        }
        if (!stream.waitForInitialHeaders()) {
            return None
        }

        if (!stream.sendBody()) {
            return None
        }
        return Some(stream)
    }

    func beginRequestBody(stream: ClientStream): ClientRequestBodyAction {
        let (action, streamNeedsDiscard) = synchronized(streamsLock) {
            if (closing.load() && stream.streamId > maxStreamId.load()) {
                let (state, discardStream) = stream.rejectInitialHeadersOnGoaway()
                let action = match (state) {
                    case InitialHeadersRejected | InitialHeadersRejectedAfterClaim => ClientRequestBodyRetry
                    case _ => ClientRequestBodyFail
                }
                (action, discardStream)
            } else if (quit.load()) {
                match (stream.markRequestBodyStarted()) {
                    case ClientRequestBodySkip => (ClientRequestBodySkip, false)
                    case _ =>
                        stream.failInitialHeaders(localAbort: false)
                        (ClientRequestBodyFail, false)
                }
            } else {
                (stream.markRequestBodyStarted(), false)
            }
        }
        if (streamNeedsDiscard) {
            stream.discardRequestStream()
        }
        return action
    }


    private func receive(stream: ClientStream): HttpResponse {
        let response: HttpResponse
        try {
            httpLogDebug(logger, "[HttpClientEngine2#receive] start construct response of stream ${stream.streamId}")
            response = stream.constructResponse()
        } catch (e: HttpConnectionException) {
            close(code: e.h2Error, msg: e.message, graceful: false)
            throw HttpException("Transport error on connection: ${e.message}")
        } catch (e: HttpStreamException) {
            stream.close(e.h2Error)
            throw HttpException("Transport error on stream: ${e.message}")
        }
        if (stream.streamId == MAX_STREAM_ID) {
            sendGoaway(MAX_STREAM_ID, NoError, debugMsg: "stream id used up")
        }
        return response
    }

    func getStream(frame: Frame): ?ClientStream {
        let id = frame.streamId
        synchronized(streamsLock) {
            if (streams.contains(id)) {
                return streams.get(id)
            }
        }
        if (isPushStream(id) && id > lastPPStreamId.load()) {
            throw HttpConnectionException(ProtocolError, "Unknown stream: '${frame}'.")
        }
        if (!isPushStream(id) && id > lastStreamId.load()) {
            throw HttpConnectionException(ProtocolError, "Unknown stream: '${frame}'.")
        }
        // purged stream can ignore frames
        return None
    }

    // for push streams
    func getStream(id: UInt32): ?ClientStream {
        synchronized(streamsLock) {
            return streams.get(id)
        }
    }

    func close(): Unit {
        if (!quit.load()) {
            close(msg: "Connection terminated by client.")
        }
    }

    private func close(code!: H2Error = NoError, msg!: ?String = None, graceful!: Bool = true) {
        httpLogDebug(logger,
            "[HttpClientEngine2#close] HTTP/2 Client closed, error code is ${code.code} , msg is ${msg ?? ""}")
        sendGoaway(this.lastStreamId.load(), code, debugMsg: msg)
        if (graceful) {
            // wait 1s to make sure server can receive the goaway
            sleep(Duration.second)
        }
        shutdown()
    }

    // package internal: HttpClient2 marks a pooled engine dead before
    // rebuilding a new one when transparently retrying a request
    func shutdown(): Unit {
        if (!quit.compareAndSwap(false, true)) {
            return
        }
        httpLogTrace(logger, "[HttpClientEngine2#shutdown] Shutdown.")
        // close queue in case queue block at receive
        settingsWaitingQueue.close()
        pingWaitingqueue.close()
        outputQueue.close()
        // wake the readers of every in-flight stream first: closing the
        // transport may take the graceful TLS shutdown delay, and nobody should
        // wait for it when the stream is already dead.
        synchronized(streamsLock) {
            for ((_, stream) in streams) {
                stream.failInitialHeaders(localAbort: false)
                if (stream.status == Closed) {
                    stream.writeTimer.cancel()
                    stream.readTimer.cancel()
                    continue
                }
                stream.status = Closed
                stream.closeConn()
                stream.remoteWindowMonitor.lock()
                stream.remoteWindowMonitor.notify()
                stream.remoteWindowMonitor.unlock()
                stream.writeTimer.cancel()
                stream.readTimer.cancel()
            }
        }
        remoteWindowMonitor.lock()
        remoteWindowMonitor.notifyAll()
        remoteWindowMonitor.unlock()
        // close connection
        conn.close()
    }

    /*
     * purged stream may occupy to much memory
     */
    func purgeStream(id: UInt32): Unit {
        if (logger.enabled(LogLevel.DEBUG)) {
            httpLogDebug(logger, "[HttpClientEngine2#purgeStream] purge stream ${id}.")
        }
        let (stream, drained) = synchronized(streamsLock) {
            let removed = streams.remove(id)
            (removed, removed.isSome() && receivedGoaway.load() && streams.size == 0)
        }
        if (let Some(_) <- stream) {
            if (isPushStream(id)) {
                activePPStreamNum.fetchSub(1)
            } else {
                activeClientStreamNum.fetchSub(1)
            }
        }
        if (drained) {
            // The writer finishes any final DATA or RST_STREAM before closing.
            outputQueue.send(UnblockFrame(), CONTROL_PRIORITY)
        }
    }

    func hasNoStreams(): Bool {
        synchronized(streamsLock) {
            streams.size == 0
        }
    }

    /*
     * process global frames to be write
     * only settings & ping frame need to handle, cause they have to wait for ack
     */
    private func preProcessGlobalFrame(frame: Frame): Unit {
        match (frame) {
            case f: SettingsFrame =>
                if (!f.ack) {
                    settingsWaitingQueue.enqueue(
                        (f.settings,
                            Timer.once(Duration.minute) {=> close(code: SettingsTimeout, msg: "settings timeout!")}))
                }
            case f: PingFrame =>
                if (!f.ack) {
                    pingWaitingqueue.enqueue(
                        Timer.once(Duration.minute) {=> close(code: ProtocolError, msg: "ping timeout!")})
                }
            case _ => ()
        }
    }

    /*
     * process received global frames
     */
    private func postProcessGlobalFrame(frame: Frame): Unit {
        match (frame) {
            case frame: SettingsFrame => onSettingsRead(frame)
            case frame: GoawayFrame => onGoawayRead(frame)
            case frame: WindowUpdateFrame => onWindowUpdateRead(frame)
            case frame: PingFrame => onPingRead(frame)
            case _ =>
                httpLogWarn(logger,
                    "[HttpClientEngine2#postProcessGlobalFrame] received unexpected global frame: ${frame}")
                close(code: ProtocolError, msg: "unknown global frame", graceful: false)
        }
    }

    /***************************** global frame ********************************/

    private func sendGoaway(lastStreamId: UInt32, errCode: H2Error, debugMsg!: ?String = None) {
        if (logger.enabled(LogLevel.TRACE)) {
            httpLogTrace(logger, "[HttpClientEngine2#sendGoaway] prepare to send goaway frame, lastStreamId=${lastStreamId}, errCode=${errCode.code}.")
        }
        synchronized(streamsLock) {
            closing.store(true)
        }
        let goaway: GoawayFrame
        match (debugMsg) {
            case Some(v) => goaway = GoawayFrame(lastStreamId, errCode.code, data: v.toArray())
            case None => goaway = GoawayFrame(lastStreamId, errCode.code)
        }
        outputQueue.send(goaway, CONTROL_PRIORITY)
    }

    private func onGoawayRead(frame: GoawayFrame): Unit {
        let affectedStreams = ArrayList<ClientStream>()
        let streamsToDiscard = ArrayList<ClientStream>()
        let shouldShutdown = synchronized(streamsLock) {
            let lastAcceptedStreamId = min(maxStreamId.load(), frame.lastStreamId)
            maxStreamId.store(lastAcceptedStreamId)
            receivedGoaway.store(true)
            closing.store(true)
            for ((streamId, stream) in streams) {
                if (!isPushStream(streamId) && streamId > lastAcceptedStreamId) {
                    let (state, shouldDiscardStream) = stream.rejectInitialHeadersOnGoaway()
                    match (state) {
                        case InitialHeadersRejected | InitialHeadersRejectedAfterClaim =>
                            affectedStreams.add(stream)
                            if (shouldDiscardStream) {
                                streamsToDiscard.add(stream)
                            }
                        case _ => ()
                    }
                }
            }
            streams.size == 0
        }
        let code = frame.errorCode
        let level = if (code == NoError.code) { LogLevel.DEBUG } else { LogLevel.WARN }
        if (logger.enabled(level)) {
            httpLog(logger, level,
                "[HttpClientEngine2#onGoawayRead] HTTP/2 client received goaway, error code:${code}, debug msg:${sanitizeForLog(frame.debugData)}",
                [])
        }
        for (stream in affectedStreams) {
            stream.writeTimer.cancel()
        }
        for (stream in streamsToDiscard) {
            stream.discardRequestStream()
        }
        if (shouldShutdown) {
            shutdown()
        }
    }


    /*
     * provides a way for a client to easily test a connection.
     * can be used by an endpoint to measure latency to their peer.
     */
    private func sendPing(ack!: Bool = false) {
        if (logger.enabled(LogLevel.TRACE)) {
            httpLogTrace(logger, "[HttpClientEngine2#sendPing] prepare to send ping frame, ack=${ack}.")
        }
        let pingFrame = PingFrame(isAck: ack)
        outputQueue.send(pingFrame, CONTROL_PRIORITY)
    }

    private func onPingRead(frame: PingFrame): Unit {
        if (frame.ack) {
            // RFC 9113 6.7: a PING ack with no outstanding PING is a protocol
            // error. dequeue() would park here forever on an unsolicited ack,
            // so tryDequeue fails fast and the loop guard closes the engine.
            let timer = pingWaitingqueue
                .tryDequeue()
                .getOrThrow({
                    => HttpConnectionException(ProtocolError, "No ping in queue when receive ack.")
                })
            timer.cancel()
            return
        }
        sendPing(ack: true)
    }

    /*
     * connection level
     */
    private func onWindowUpdateRead(frame: WindowUpdateFrame): Unit {
        if (remoteWindow.load() + frame.increment > MAX_WINDOW) {
            throw HttpConnectionException(FlowControlError, "Window overflow.")
        }
        remoteWindow.fetchAdd(frame.increment)
        remoteWindowMonitor.lock()
        remoteWindowMonitor.notifyAll()
        remoteWindowMonitor.unlock()
    }

    /*
     * for connection level
     */
    private func sendWindowUpdate(increment: UInt32): Unit {
        if (increment == 0) {
            return
        }
        httpLogDebug(logger,
            "[HttpClientEngine2#sendWindowUpdate] send global window_update:${increment}, current window:${localWindow.load()}"
        )
        localWindow.fetchAdd(increment)
        outputQueue.send(WindowUpdateFrame(0, increment), CONTROL_PRIORITY)
    }

    /*
     * re-credit the connection window when a DATA frame has been consumed
     * (dequeued by the user) or dropped; called from ClientStream
     */
    func onConnDataConsumed(increment: UInt32): Unit {
        sendWindowUpdate(increment)
    }

    private func onSettingsRead(frame: SettingsFrame): Unit {
        // apply settings when receive ack and stop timeout task
        if (frame.ack) {
            // RFC 9113 6.5: a SETTINGS ack with no outstanding SETTINGS is a
            // protocol error. dequeue() would park here forever on an
            // unsolicited ack, so tryDequeue fails fast and the loop guard
            // closes the engine.
            let (setting, timer) = settingsWaitingQueue
                .tryDequeue()
                .getOrThrow({
                    => HttpConnectionException(ProtocolError, "No settings in queue when receive ack.")
                })
            timer.cancel()
            if (let Some(s) <- setting) {
                localSettings.add(all: s)
            }
            return
        }
        // non ack
        sendSettings(true)
        var seenServerMaxStreamsSetting = false
        for ((k, v) in frame.settings) {
            validSetting(k, v)
            if (k == SettingsHeaderTableSize.code) {
                // receive SETTINGS_HEADER_TABLE_SIZE by peer Decoder
                encoder.receiveSettingsHeaderTableSize(Int64(v))
            }
            if (k == SettingsMaxHeaderListSize.code) {
                encoder.maxHeaderListSize = Int64(v)
            }
            if (k == SettingsInitialWindowSize.code) {
                setActiveStreamWindow(v)
            }
            if (k == SettingsMaxConcurrentStreams.code) {
                seenServerMaxStreamsSetting = true
            }
            remoteSettings.add(k, v)
        }

        if (!seenServerMaxStreamsSetting) {
            remoteSettings.add(SettingsMaxConcurrentStreams.code, DEFAULT_MAX_CONCURRENT_STREAMS)
        }

        // set fieldsWriter buffer
        // ensure send first request after receiving first settings frame
        let fieldsBlockSize = Int64(remoteSettings[SettingsMaxFrameSize.code])
        if (fieldsWriter.blockSize != fieldsBlockSize) {
            fieldsWriter.buffer = Array<Byte>(fieldsBlockSize, repeat: 0)
            fieldsWriter.blockSize = fieldsBlockSize
        }
    }

    private func sendSettings(ack: Bool, settings!: ?Map<UInt16, UInt32> = None): Unit {
        let frame = if (ack) {
            SettingsFrame()
        } else {
            // check
            SettingsFrame(settings.getOrThrow({
                => HttpException("Setting is none.")
            }))
        }
        outputQueue.send(frame, CONTROL_PRIORITY)
    }

    private func setActiveStreamWindow(initialWindow: UInt32): Unit {
        let increment = Int64(initialWindow) - Int64(this.remoteSettings[SettingsInitialWindowSize.code])

        synchronized(streamsLock) {
            for (stream in streams.values()) {
                if (stream.remoteWindow.load() + increment > Int64(MAX_WINDOW)) {
                    throw HttpConnectionException(FlowControlError,
                        "SettingsInitialWindowSize causes remote window of stream '${stream.streamId}' to exceed maximum value.")
                } else {
                    stream.remoteWindow.fetchAdd(increment)
                }
            }
        }
    }
}
