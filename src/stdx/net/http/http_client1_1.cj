/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.net.http

import std.sync.*
import std.collection.*
import std.net.*
import std.io.*
import std.sync.*
import std.convert.Parsable
import stdx.log.*
import stdx.net.tls.common.*
import stdx.encoding.url.URL

// limit the quantity of 1xx responses
const MAXUNFINALRESPONSES = 5 // max number of 1xx responses

class HttpClient1 <: HttpClient {

    // a map
    // <addr: HttpEngine1>
    let h1EngineMap = HashMap<ConnectMapKey, HttpEngine1>()
    let mapMtx = Mutex()

    let httpProxy: String
    let httpsProxy: String
    var isClosed = false
    // the cross-scheme proxy bypass warning is emitted at most once per client
    let crossSchemeProxyWarned = AtomicBool(false)

    HttpClient1(let client: Client) {
        httpProxy = client.httpProxy
        httpsProxy = client.httpsProxy
    }

    /**
     * @param request, the HttpRequest to be sent to the server.
     * @return HttpResponse.
     *
     * @throws HttpException, if proxy or url is invalid.
     * @throws HttpException, if content-length is not in form of int64, or content-length has different values,
     *  or the last value of transfer-encoding is not "chunked", or content-length and transfer-encoding are set together.
     * @throws HttpException, if there is a httpBody but neither content-length nor transfer-encoding be set.
     * @throws HttpException, if a field-name is not allowed in the trailers, that is field-name in TRAILER_EXCLUDE_LIST.
     * @throws HttpException, if too many 1xx responses.
     * @throws HttpException, if the Content-Length is wrong.
     * @throws SocketException or ConnectionException, if something wrong happened in socket.
     * @throws TlsException, if something wrong happened in TLS.
     */
    public func request(request: HttpRequest): HttpResponse {
        checkRequest(request)
        let hostInNoProxy = matchNoProxy(request.url.hostName, request.url.port)

        let (targetAddrPort, proxyAddrPort, isToProxy, isToHttpsProxy) = match ((request.url.scheme, hostInNoProxy)) {
            // no proxy
            case ("https", true) => (AddrPort(request.url.hostName, request.url.port.ifEmpty("443")), None<AddrPort>,
                false, false)
            case ("http", true) => (AddrPort(request.url.hostName, request.url.port.ifEmpty("80")), None<AddrPort>, false,
                false)
            // https proxy
            case ("https", false) =>
                warnIfCrossSchemeProxyIgnored("https", request)
                noProxyTarget(request, httpsProxy, "443", "80")
            // http proxy
            case ("http", false) =>
                warnIfCrossSchemeProxyIgnored("http", request)
                noProxyTarget(request, httpProxy, "80", "80")
            case _ => throw HttpException("Invalid protocol scheme: '${request.url.scheme}'.")
        }

        if (client.logger.enabled(LogLevel.DEBUG)) {
            httpLogDebug(client.logger,
                "[HttpClient1#request] request target host:${targetAddrPort.addr} port:${targetAddrPort.port}")
            if (isToProxy) {
                httpLogDebug(client.logger,
                    "[HttpClient1#request] request proxy host:${proxyAddrPort.getOrThrow().addr} port:${proxyAddrPort.getOrThrow().port}")
            }
        }

        let httpEngine: HttpEngine1
        let connnectKey: ConnectMapKey = match ((isToProxy, isToHttpsProxy)) {
            case (false, _) => ConnectMapKey(targetAddrPort, None<AddrPort>, "")
            case (true, false) => ConnectMapKey(proxyAddrPort.getOrThrow(), None<AddrPort>, "")
            case (true, true) => ConnectMapKey(targetAddrPort, proxyAddrPort, resolveProxyAuth(request, httpsProxy))
        }
        synchronized(mapMtx) {
            if (isClosed) {
                throw HttpException("Client is already closed.")
            }
            httpEngine = match (isToProxy) {
                case false => h1EngineMap.getIfAbsent(connnectKey, HttpEngine1(targetAddrPort, client, this, ""))
                case true => h1EngineMap.getIfAbsent(connnectKey,
                    HttpEngine1(proxyAddrPort.getOrThrow(), client, this, connnectKey.proxyAuth))
            }
        }

        if (request.headers.get("host").isEmpty()) {
            request.headers.set("host", "${targetAddrPort.addr}:${targetAddrPort.port}")
        }

        return httpEngine.sendRequest(request, isToProxy, isToHttpsProxy)
    }

    // Proxies are scheme-scoped: httpProxy serves "http" targets and httpsProxy serves "https"
    // targets, following the "http_proxy"/"https_proxy" environment variable convention. When the
    // proxy for the target scheme is absent, targets connect directly; a proxy configured for the
    // other scheme is silently ignored. Warn once per HttpClient1 instance (the HTTP/1.1 and
    // HTTP/2 clients behind one Client each emit their own warning) so the bypass is visible.
    // The one-shot flag is consumed only when the warning is actually emitted.
    private func warnIfCrossSchemeProxyIgnored(targetScheme: String, request: HttpRequest): Unit {
        // internal CONNECT tunnel requests built by getTunnelConnector target the proxy address
        // itself, so their url scheme is always "http" regardless of the target scheme; the
        // tunnel is the httpsProxy being honored, not a bypass, so never warn for them
        if (request.method == "CONNECT") {
            return
        }
        let crossProxyIgnored = if (targetScheme == "https") {
            httpsProxy.isEmpty() && !httpProxy.isEmpty()
        } else {
            httpProxy.isEmpty() && !httpsProxy.isEmpty()
        }
        if (crossProxyIgnored && client.logger.enabled(LogLevel.WARN)
            && crossSchemeProxyWarned.compareAndSwap(false, true)) {
            let (crossScheme, crossProxy) = if (targetScheme == "https") {
                ("http", httpProxy)
            } else {
                ("https", httpsProxy)
            }
            httpLogWarn(client.logger,
                "[HttpClient1#request] ${crossScheme}Proxy '${safeProxyUrl(crossProxy)}' does not apply to ${targetScheme} targets; this request to host:${request.url.hostName} connects directly. Configure ${targetScheme}Proxy (or the ${targetScheme}_proxy environment variable) if proxying is intended.")
        }
    }

    func noProxyTarget(request: HttpRequest, proxy: String, targetPort: String, proxyPort: String): (AddrPort, Option<AddrPort>, Bool, Bool) {
        // check port
        // IPv6 is not considered yet
        if (proxy.isEmpty()) {
            return (AddrPort(request.url.hostName, request.url.port.ifEmpty(targetPort)), None, false, false)
        } else {
            let proxyUrl = URL.parse(proxy)
            
            // check if caller already tries to establish proxying for this request manually, so skip proxying 
            if (!request.headers.get("host").isEmpty() && request.method == "CONNECT") {
                return (AddrPort(request.url.hostName, request.url.port.ifEmpty(targetPort)), None, false, false)
            }
            
            if (let Some(auth) <- parseProxyAuth(proxyUrl)) {
                // a client must not generate fields in a TRACE request containing
                // sensitive data that might be disclosed by the response. such as Cookie
                // RFC 9110 9.3.8. TRACE
                // And https proxy will handle authorization in a different way
                if (request.method != "TRACE" && request.url.scheme != "https") {
                    request.headers.set("proxy-authorization", auth)
                }
            }
            return (AddrPort(request.url.hostName, request.url.port.ifEmpty(targetPort)), AddrPort(proxyUrl.hostName,
                    proxyUrl.port.ifEmpty(proxyPort)), true, request.url.scheme == "https")
        }
    }

    public func connect(req: HttpRequest): (HttpResponse, ?StreamingSocket) {
        let resp = request(req)
        let connNode = match (resp.connNode.getOrThrow() as ConnNode) {
            case Some(v) => v
            case None => throw HttpException("Failed to get connection.")
        }

        if (resp.status / 100 == 2) {
            return (resp, connNode.h1Engine.extractFromConnInUse(connNode))
        } else {
            if (resp.body is HttpEmptyBody) {
                connNode.h1Engine.returnConn(connNode)
            }
            return (resp, None)
        }
    }

    func close() {
        if (client.logger.enabled(LogLevel.TRACE)) {
            httpLogTrace(client.logger, "[HttpClient1#close] start to close")
        }
        synchronized(mapMtx) {
            isClosed = true
            for ((_, engine) in h1EngineMap) {
                engine.close()
            }
            h1EngineMap.clear()
        }
    }
}

/**
 * checkRequest and set content-length or transfer-encoding: chunked.
 *
 * if no chunked and the body length can be determined by body.size,
 * we use the actual body length to reset the content-length;
 * if no chunked and no content-length, an exception will be thrown.
 *
 * trailer section only at the end of a chunked message,
 * see 9112 7.1.2
 *
 * @throws HttpException, if content-length is not in form of int64, or content-length has different values,
 * or the last value of transfer-encoding is not "chunked", or content-length and transfer-encoding are set together,
 * or content-length is wrong.
 * @throws HttpException, if a field-name is not allowed in the trailers, that is field-name in TRAILER_EXCLUDE_LIST.
 * @throws HttpException if there is a httpBody but neither content-length nor transfer-encoding be set.
 * @throws HttpException if a trailer field name is forbidden, or if content-length is combined with trailers.
 */
func checkRequest(request: HttpRequest) {
    checkUserAgent(request._version, request.headers)
    checkConnection(request.headers)
    var chunked: Bool
    (request.contentLength, chunked) = checkClAndTe(request.headers)
    if (request.method == "TRACE" || request.method == "CONNECT") {
        let length = request.contentLength ?? 0
        if (length != 0 || chunked) {
            throw HttpException("Request method '${request.method}' does not support content.")
        }
        if (let Some(tr) <- request._trailers) {
            if (!tr.isEmpty()) {
                throw HttpException("Request method '${request.method}' does not support trailers.")
            }
        }
        request.contentLength = 0
        request.headers.set("content-length", "0")
        return
    }

    checkTrailerInHeader(request.headers, false)
    chunked = applyTrailersForSend(request, chunked)

    checkExpect(request)

    if (chunked) {
        return
    }

    match ((request.contentLength, request.bodySize)) {
        case (None, Some(bodyLength)) =>
            request.contentLength = bodyLength
            request.headers.set("content-length", bodyLength.toString())
        case (None, None) => throw HttpException("Content-length or transfer-encoding is required for request body.")
        case (Some(contentLengthValue), Some(bodyLength)) =>
            if (contentLengthValue > bodyLength) {
                throw HttpException("Invalid content-length: expected '${contentLengthValue}', but body size is '${bodyLength}'.")
            }
        case _ => ()
    }
}

// trailers send-side handling: validate user trailers (forbidden fields
// throw), apply the receiver-side filter, and switch to chunked when
// trailers survive validation, declaring their names for strict
// receivers. Returns the adjusted chunked flag.
//
// @throws HttpException if a trailer field name is forbidden, or if
//          content-length is combined with trailers
func applyTrailersForSend(request: HttpRequest, chunked: Bool): Bool {
    let tr = match (request._trailers) {
        case Some(t) => t
        case None => return chunked
    }
    if (tr.isEmpty()) {
        return chunked
    }
    // sender-side validation: forbidden fields in user trailers fail fast
    for ((n, _) in tr.map) {
        if (trailerNameForbidden(n)) {
            throw HttpException("Invalid trailer field: '${n}' is forbidden in trailers.")
        }
    }
    checkTrailer(request)
    // declare the trailer field names for strict receivers
    // (dedup case-insensitively) - regardless of the framing chosen below
    let toDeclare = ArrayList<Str>()
    for ((n, _) in tr.map) {
        let declared = match (request.headers.getInternal("trailer")) {
            case Some(hv) => trailerNameDeclared(hv, n)
            case None => false
        }
        if (!declared) {
            toDeclare.add(n)
        }
    }
    for (n in toDeclare) {
        request.headers.add("trailer", n.toString())
    }
    // trailers can only be transmitted with chunked transfer-coding
    // (RFC 9110 11.6): switch automatically when the user set neither
    // transfer-encoding nor content-length
    if (!chunked) {
        if (let Some(cl) <- request.contentLength) {
            let _ = cl
            throw HttpException("Request trailers cannot be sent with content-length, use transfer-encoding: chunked instead.")
        }
        request.headers.add("transfer-encoding", "chunked")
        return true
    }
    return chunked
}

/**
 * one h1 engine only corresponds to one server
 * this class support concurrent requests to one server,
 * it uses pool of connNode underlying to serve different requests.
 */
class HttpEngine1 {
    // configuration
    let connector: Connector
    let tlsConfig: ?TlsConfig
    // max number of connections to the same server
    let poolSize: Int64
    let logger: Logger

    // a pool of ConnNode for this client
    //  idx == 0: plain connNode
    //  idx == 1: tls connNode
    let connPool: Array<ConnNodeLinkedList> = [ConnNodeLinkedList(), ConnNodeLinkedList()]
    let connInUse: Array<ConnNodeLinkedList> = [ConnNodeLinkedList(), ConnNodeLinkedList()]
    let connLock: Array<Mutex> = [Mutex(), Mutex()]
    // number of in-use (active) connections to one server; pooled idle
    // connections do not consume the limit. connNum is only incremented by
    // tryReserveSlot (both the pool-take and the create-new paths), so the
    // number of active connections never exceeds poolSize.
    var connNum = AtomicInt64(0)
    // total number of pooled idle connections across both protocol sub-pools;
    // when it reaches poolSize, a returned connection is closed instead of
    // being pooled (idle eviction)
    var idleCount = AtomicInt64(0)
    // monitor used to wake up requests waiting for a free connection slot,
    // notified whenever a connection is returned to the pool or closed
    let connAvailMonitor = Monitor()
    var isClosed = AtomicBool(false)

    HttpEngine1(
        let addrport: AddrPort,
        let client: Client,
        let httpClient1: HttpClient1,
        let proxyAuth: String
    ) {
        connector = client.connector
        tlsConfig = client.getTlsConfig()
        poolSize = client.poolSize
        logger = client.logger
    }

    private func isIdempotentMethod(method: String): Bool {
        return ["GET", "HEAD", "OPTIONS", "PUT", "DELETE", "TRACE"].contains(method.toAsciiUpper()) 
    }

    /**
     * Requests exceeding the per-server connection limit (poolSize) wait for
     * a free connection instead of being rejected. The waiting phase is not
     * bounded by readTimeout/writeTimeout; it ends when a connection is
     * returned or closed, or when the client is closed.
     *
     * @throws HttpException if too many 1xx responses.
     * @throws SocketException or ConnectionException if something wrong happened in socket.
     */
    func sendRequest(request: HttpRequest, isToProxy: Bool, isToHttpsProxy: Bool): HttpResponse {
        let isTls = if (request.url.scheme == "https") {
            1
        } else {
            0
        }
        let (connNode, isFromPool) = getConn(request, isTls, isToProxy, isToHttpsProxy: isToHttpsProxy)
        try {
            return connNode.sendRequest(request)
        } catch (e: ConnectionException) {
            closeConnInUse(connNode)
            // prevent connection in the pool is disconnected.
            // reconnect and resend the request
            if (isIdempotentMethod(request.method)) {
                httpLogDebug(logger, "[HttpEngine1#sendRequest] Client1_1 connection failed, reconnect and resend request")
                return reconnectSendRequest(request, isToProxy, isToHttpsProxy)
            } else {
                throw e
            }
        } catch (e: SocketException | TlsException) {
            closeConnInUse(connNode)
            let idempotent = isIdempotentMethod(request.method)
            if (isFromPool && idempotent) {
                httpLogDebug(logger,
                    "[HttpEngine1#sendRequest] Client1_1 connection failed, reconnect and resend request")
                return reconnectSendRequest(request, isToProxy, isToHttpsProxy)
            } else {
                throw e
            }
        } catch (e: HttpException) {
            closeConnInUse(connNode)
            // A connection taken from the pool may carry leftovers of the
            // previous response (a faulty server or proxy writing past its
            // body), so the status line reads as garbage. That says nothing about
            // the request: drop the connection and replay once on a fresh one, as
            // long as replaying cannot duplicate a side effect.
            let canReplay = isFromPool && connNode.statusLineUnparseable &&
                isIdempotentMethod(request.method) && request.bodySize == Some(0)
            if (canReplay) {
                httpLogDebug(logger,
                    "[HttpEngine1#sendRequest] Client1_1 unparseable response on a reused connection, " +
                    "reconnect and resend request")
                return reconnectSendRequest(request, isToProxy, isToHttpsProxy)
            }
            throw e
        } catch (e: Exception) {
            closeConnInUse(connNode)
            throw e
        }
    }

    private func reconnectSendRequest(request: HttpRequest, isToProxy: Bool, isToHttpsProxy: Bool): HttpResponse {
        let isTls = if (request.url.scheme == "https") {
            1
        } else {
            0
        }
        let (connNode, _) = getConn(request, isTls, isToProxy, forceNew: true,
            isToHttpsProxy: isToHttpsProxy)
        try {
            return connNode.sendRequest(request)
        } catch (e: Exception) {
            closeConnInUse(connNode)
            throw e
        }
    }

    /**
     * get connNode if the number of connections does not
     * reach the upper limit
     * idx == 0: plain connNode
     * idx == 1: tls connNode
     * forceNew: skip the pool and establish a brand-new connection; when
     * the per-server limit is reached, wait for a free slot as well
     */
    private func getConn(request: HttpRequest, index: Int64, isToProxy: Bool, forceNew!: Bool = false,
        isToHttpsProxy!: Bool = false): (ConnNode, Bool) {
        if (forceNew) {
            return (createNewConn(request, index, isToProxy, isToHttpsProxy: isToHttpsProxy), false)
        }
        if (let Some(connNode) <- tryGetConnFromPool(index)) {
            return (connNode, true)
        }
        // the per-server connection limit is reached: wait for a free
        // connection instead of rejecting the request (queuing semantics)
        return waitForConn(request, index, isToProxy, isToHttpsProxy: isToHttpsProxy)
    }

    /**
     * Wait until a pooled connection is free or a connection slot opens up
     * when the per-server limit (poolSize) is reached, then acquire the
     * connection. Wakes up whenever a connection is returned to the pool or
     * closed, so waiting requests are never rejected.
     */
    private func waitForConn(request: HttpRequest, index: Int64, isToProxy: Bool,
        isToHttpsProxy!: Bool = false): (ConnNode, Bool) {
        while (true) {
            // a returned connection may already be available in the pool
            if (let Some(connNode) <- tryGetConnFromPool(index)) {
                return (connNode, true)
            }
            // reserve a slot atomically and create the connection outside
            // any lock so other waiters can proceed
            if (waitForSlot(index)) {
                return (createReservedConn(request, index, isToProxy, isToHttpsProxy: isToHttpsProxy), false)
            }
        }
        throw HttpException("Internal error: unreachable code path.")
    }

    /**
     * Try to reserve a connection slot for the given pool index once.
     * Returns true with a slot reserved by tryReserveSlot; false when all
     * active slots are in use, after waiting once for a returned or closed
     * connection - the caller should then retry from its pool or call again.
     *
     * connNum counts only in-use (active) connections: pooled idle
     * connections do not consume the limit. Plain and TLS requests to the
     * same host:port share one engine and this active-connection limit,
     * while idle connections are pooled per protocol and never block each
     * other.
     */
    private func waitForSlot(index: Int64): Bool {
        if (isClosed.load()) {
            throw HttpException("Client is already closed.")
        }
        if (tryReserveSlot()) {
            return true
        }
        // all active slots are in use: sleep until an active connection is
        // returned to the pool or closed, then let the caller retry
        synchronized(connAvailMonitor) {
            if (connNum.load() >= poolSize) {
                connAvailMonitor.wait(timeout: Duration.millisecond * 100)
            }
        }
        return false
    }

    // atomically reserve one connection slot if the limit allows
    private func tryReserveSlot(): Bool {
        while (true) {
            let current = connNum.load()
            if (current >= poolSize) {
                return false
            }
            if (connNum.compareAndSwap(current, current + 1)) {
                return true
            }
        }
        throw HttpException("Internal error: unreachable code path.")
    }

    // wake up requests waiting for a free connection slot
    private func notifyConnAvail(): Unit {
        synchronized(connAvailMonitor) {
            connAvailMonitor.notifyAll()
        }
    }

    // get a connection from pool; the active-connection quota is reserved
    // here as well, so both the pool-take and the create-new paths go
    // through tryReserveSlot and the active count never exceeds poolSize
    private func tryGetConnFromPool(index: Int64): ?ConnNode {
        synchronized(connLock[index]) {
            if (isClosed.load()) {
                throw HttpException("Client is already closed.")
            }
            if (connPool[index].head.isSome()) {
                // no free quota: leave the connection in the pool and let
                // the caller wait for an active connection to be released
                if (!tryReserveSlot()) {
                    return None
                }
                httpLogDebug(logger, "[HttpEngine1#getConn] Client1_1 get conn from pool")
                let connNode = connPool[index].prepop().getOrThrow()
                // add connNode in use into connInUse; it leaves the idle set
                connInUse[index].prepend(connNode)
                idleCount.fetchAdd(-1)
                return connNode
            }
            return None
        }
    }

    private func createNewConn(request: HttpRequest, index: Int64, isToProxy: Bool, isToHttpsProxy!: Bool = false): ConnNode {
        // limit the total connection number; when the limit is reached, wait
        // for a free slot instead of failing, so a reconnect racing with
        // other waiters for a slot is never rejected with
        // "Too many connections to the same server."
        while (true) {
            if (waitForSlot(index)) {
                return createReservedConn(request, index, isToProxy, isToHttpsProxy: isToHttpsProxy)
            }
        }
        throw HttpException("Internal error: unreachable code path.")
    }

    // create a new connection with a slot already reserved by tryReserveSlot
    private func createReservedConn(request: HttpRequest, index: Int64, isToProxy: Bool,
        isToHttpsProxy!: Bool = false): ConnNode {
        if (isClosed.load()) {
            connNum.fetchAdd(-1)
            notifyConnAvail()
            throw HttpException("Client is already closed.")
        }

        // establish a new connection
        let connNode: ConnNode
        try {
            httpLogDebug(logger, "[HttpEngine1#getConn] Client1_1 get conn new")
            connNode = ConnNode(client, request, this, index != 0, isToProxy, isToHttpsProxy)
        } catch (e: Exception) {
            connNum.fetchAdd(-1)
            notifyConnAvail()
            throw e
        }

        // add connNode in use into connInUse
        synchronized(connLock[index]) {
            if (isClosed.load()) {
                connNode.close()
                connNum.fetchAdd(-1)
                notifyConnAvail()
                throw HttpException("Client is already closed.")
            }
            connInUse[index].prepend(connNode)
        }

        return connNode
    }

    /**
     * return connNode to pool
     * the caller will call this when finish consuming the body.
     */
    func returnConn(connNode: ConnNode): Unit {
        httpLogDebug(logger, "[HttpEngine1#returnConn] Client1_1 returnConn")
        // connNode closed by client should not be returned to connPool
        if (connNode.isClosed.load()) {
            return
        }
        let capturedState = connNode.lifeState.load()
        if ((capturedState % 4) != 0 || !connNode.lifeState.compareAndSwap(capturedState, capturedState + 4)) {
            closeConnInUse(connNode)
            return
        }
        if (connNode.shouldClose.load()) {
            closeConnInUse(connNode)
            return
        }
        let index: Int64 = if (connNode.isTls) {
            1
        } else {
            0
        }
        httpLogDebug(logger, "[HttpEngine1#returnConn] Client1_1 return connNode to connPool")
        synchronized(connLock[index]) {
            if (isClosed.load()) {
                // the engine was closed concurrently: the pool has been
                // cleared already, so close this connection instead of
                // pooling it (socket leak) - unless close() already closed
                // it and accounted for the count (avoid double decrement).
                // remove it from connInUse so close()'s in-use loop cannot
                // decrement the count a second time
                connInUse[index].remove(connNode)
                if (!connNode.isClosed.load()) {
                    closeConn(connNode)
                }
                return
            }
            // idle eviction: when both protocol sub-pools already hold
            // poolSize idle connections, close the returned connection
            // instead of pooling it
            if (idleCount.fetchAdd(1) >= poolSize) {
                idleCount.fetchAdd(-1)
                connInUse[index].remove(connNode)
                closeConn(connNode)
                return
            }
            // delete the connNode from connInUse
            connInUse[index].remove(connNode)
            // return the connNode in connPool; it becomes idle and stops
            // consuming the active-connection limit
            connPool[index].prepend(connNode)
            connNum.fetchAdd(-1)
        }
        // a free connection is available again, wake up waiting requests
        notifyConnAvail()
    }

    func connect(request: HttpRequest, isTls: Bool, isToHttpsProxy!: Bool = false): StreamingSocket {
        if (isTls && tlsConfig.isNone()) {
            throw HttpException("TLS configuration is required for HTTPS requests.")
        }
        let ips = IPAddress.resolve(addrport.addr)
        if (ips.size == 0) {
            throw HttpException("Failed to resolve address '${addrport.addr}'.")
        }
        var conn = match (isToHttpsProxy) {
            case false => connector(IPSocketAddress(ips[0], addrport.port))
            case true => getTunnelConnector(request)
        }
        if (let Some(tlsConn) <- (conn as TlsConnection)) {
            return tlsConn
        }
        httpLogDebug(logger,"[HttpEngine1#connect] get conn finish")
        if (isTls) {
            // The TLS handshake always targets the origin server (also when it
            // happens inside a proxy tunnel), so certificates are verified
            // against the request host name; otherwise the TLS peer is the
            // engine peer address itself.
            let tlsHost = if (isToHttpsProxy) {
                request.url.hostName
            } else {
                addrport.addr
            }
            let effectiveConfig = withTlsServerNameFallback(tlsConfig.getOrThrow(), tlsHost)
            let tlsConn = getGlobalTlsKit().getTlsClient(conn, effectiveConfig, session: None)
            try {
                tlsConn.handshake(timeout: None)
            } catch (e: Exception) {
                httpLogWarn(logger, "[HttpEngine1#connect] TLS handshake error, the connection is closed.")
                tlsConn.close()
                throw e
            }
            conn = tlsConn
            httpLogDebug(logger,"[HttpEngine1#connect] handshake finish")
        }
        return conn
    }

    /**
     * Establish the CONNECT tunnel to the https proxy for the request.
     *
     * @throws HttpException, if the proxy replies to the CONNECT request with a non-2xx status;
     * the exception message carries the proxy status code, reason phrase and the
     * Proxy-Authenticate challenge (if present), e.g. "proxy CONNECT failed: 502 Bad Gateway".
     */
    func getTunnelConnector(request: HttpRequest): StreamingSocket {
        let headers = HttpHeaders()
        let host = request.headers.getFirst("Host") ?? (request.url.hostName + ":" + request.url.port.ifEmpty("443"))
        headers.add("Host", host)
        if (!proxyAuth.isEmpty()) {
            headers.add("proxy-authorization", proxyAuth)
        }
        if (logger.enabled(LogLevel.DEBUG)) {
            httpLogDebug(logger,
                "[HttpEngine1#getTunnelConnector] Client1_1 getTunnelConnector,https proxy:${safeProxyUrl(client.httpsProxy)}")
        }
        let req = HttpRequestBuilder().connect().url(client.httpsProxy).version(HTTP1_1).setHeaders(headers).build()
        let (resp, conn) = httpClient1.connect(req)
        if (conn.isNone()) {
            throw HttpException(proxyConnectErrorMessage(resp, logger))
        }
        return conn.getOrThrow()
    }

    func closeConnInUse(connNode: ConnNode): Unit {
        let index: Int64 = if (connNode.isTls) {
            1
        } else {
            0
        }
        synchronized(connLock[index]) {
            if (connNode.isClosed.load()) {
                return
            }
            // delete the connNode from connInUse
            connInUse[index].remove(connNode)
            // close
            closeConn(connNode)
        }
    }

    func extractFromConnInUse(connNode: ConnNode): BufferedConn {
        if (connNode.isClosed.load()) {
            throw HttpException("Client is already closed.")
        }
        let index = if (connNode.isTls) {
            1
        } else {
            0
        }
        synchronized(connLock[index]) {
            // delete the connNode from connInUse
            connInUse[index].remove(connNode)
            connNum.fetchAdd(-1)
        }
        // a connection slot opened up, wake up waiting requests
        notifyConnAvail()
        return connNode.conn
    }

    private func closeConn(connNode: ConnNode): Unit {
        // close
        // The connNode may already have been closed elsewhere, in which case
        // connNum was decremented at that time; skip to keep the decrement
        // exactly once per node.
        if (connNode.isClosed.load()) {
            return
        }
        if (logger.enabled(LogLevel.TRACE)) {
            httpLogTrace(logger, "[HttpEngine1#closeConn] prepare to close connNode")
        }
        connNode.close()
        connNum.fetchAdd(-1)
        // a connection slot opened up, wake up waiting requests
        notifyConnAvail()
    }

    func close(): Unit {
        httpLogDebug(logger, "[HttpEngine1#close] close_begin_connNum: ${connNum.load()}")
        for (index in 0..2) {
            synchronized(connLock[index]) {
                // close connNode in pool; idle connections already stopped
                // consuming the active-connection limit, so just close them
                // and account for the idle count
                var idleRemoved: Int64 = 0
                while (let Some(connNode) <- connPool[index].prepop()) {
                    connNode.close()
                    idleRemoved++
                }
                if (idleRemoved > 0) {
                    idleCount.fetchAdd(-idleRemoved)
                }
                // close connNode still in use; skip connections that were
                // already closed and decremented by a concurrent returnConn
                // racing with isClosed being set (keep the decrement
                // idempotent)
                while (let Some(connNode) <- connInUse[index].prepop()) {
                    if (!connNode.isClosed.load()) {
                        closeConn(connNode)
                    }
                    connNode.writeTimer.cancel()
                    connNode.readTimer.cancel()
                }
                isClosed.store(true)
            }
        }
        // wake up waiting requests so they can observe the closed state
        notifyConnAvail()
        httpLogDebug(logger, "[HttpEngine1#close] close_end_connNum: ${connNum.load()}")
    }
}

class ConnNodeLinkedList {
    var head: ?ConnNode = None

    func prepend(connNode: ConnNode): Unit {
        connNode.prev = None
        connNode.next = head
        if (let Some(node) <- head) {
            node.prev = connNode
        }
        head = connNode
    }

    func prepop(): ?ConnNode {
        return match (head) {
            case None => head
            case Some(node) =>
                head = node.next
                if (let Some(headNode) <- head) {
                    headNode.prev = None
                }
                node.next = None
                node
        }
    }

    func remove(connNode: ConnNode) {
        if (let Some(v) <- connNode.prev) {
            v.next = connNode.next
        } else {
            // connNode is in first place
            head = connNode.next
        }
        if (let Some(v) <- connNode.next) {
            v.prev = connNode.prev
        }
        connNode.prev = None
        connNode.next = None
    }
}

class ConnNode <: BodyProviderConn {
    var prev: ?ConnNode = None
    var next: ?ConnNode = None

    let shouldClose = AtomicBool(false)
    let continueMonitor = Monitor()
    var isClosed = AtomicBool(false)

    // Lifecycle state resolving the timer cancel-vs-reuse race.
    // - timer task (setReadTimer/setWriteTimer): CAS(captured, captured + 1).
    //   Wins only if the value is unchanged since this timer was armed, i.e. the
    //   conn is still in the SAME use - so a stale task can never kill a pooled
    //   or reused connection. A write-timer win followed by a late read-timer fire
    //   may add a second +1 (captured % 4 == 2) and misattribute the failure as a read
    //   timeout - accepted: the error type is unchanged and the conn is closed
    //   anyway.
    // - returnConn: requires captured % 4 == 0 and CAS(v, v + 4); any
    //   failure discards the conn instead of pooling it. Phase != 0 guarantees a
    //   timer task won during this use, so a closed conn can never re-enter the
    //   pool and affect the NEXT request - which is the actual invariant.
    // Why +4 / % 4: 
    // - +2 not work. Both timers may win their CAS during one use (write timer
    //   wins, then a late read-timer fire adds another +1), so a per-use stride
    //   of +2 could no longer tell that this use was already terminated by a timer.
    // - +3 / %3 (stride 3, phase = v % 3) would also be correct, but 4 is a power of two:
    //   the compiler lowers `v % 4` to a bitwise AND while `% 3` needs a real
    //   division, so +4 gives the modulo check a chance to be optimized.
    let lifeState = AtomicInt64(0)

    let conn: BufferedConn
    let logger: Logger
    let readTimeout: Duration
    let writeTimeout: Duration
    var readTimer = HttpTimer.empty
    var writeTimer = HttpTimer.empty
    let _isReadTimeout = AtomicBool(false)
    let _isWriteTimeout = AtomicBool(false)

    var isUpgraded = false
    // Set when a status line read fails on a reused connection: the pooled entry
    // was polluted by leftovers of the previous response, so the request can be
    // replayed on a fresh connection. Any other failure describes the message
    // the server actually sent and must reach the caller unchanged.
    var statusLineUnparseable = false

    ConnNode(
        client: Client,
        request: HttpRequest,
        let h1Engine: HttpEngine1,
        let isTls: Bool,
        let isToProxy: Bool,
        let isToHttpsProxy: Bool
    ) {
        conn = BufferedConn(h1Engine.connect(request, isTls, isToHttpsProxy: isToHttpsProxy))
        conn.logger = client.logger
        logger = client.logger
        readTimeout = client.readTimeout
        writeTimeout = client.writeTimeout
    }

    public prop isReadTimeout: AtomicBool {
        get() {
            _isReadTimeout
        }
    }

    prop isWriteTimeout: AtomicBool {
        get() {
            _isWriteTimeout
        }
    }

    public func getBufferConn(): BufferedConn {
        return conn
    }

    public func closeConn(): Unit {
        h1Engine.closeConnInUse(this)
    }

    public func returnConn(): Unit {
        h1Engine.returnConn(this)
    }

    /**
     * @throws HttpException if too many 1xx responses.
     * @throws HttpTimeoutException if read or write timeout.
     * @throws SocketException or ConnectionException if something wrong happened in socket.
     */
    func sendRequest(request: HttpRequest): HttpResponse {
        httpLogTrace(logger, "[ConnNode#sendRequest] Client1.1 send request.")
        try {
            sendRequestTimeout(request)
        } catch (e: Exception) {
            if (logger.enabled(LogLevel.TRACE)) {
                httpLogTrace(logger, "[ConnNode#sendRequest] catch exception on sendRequestTimeout: ${e}")
            }
            writeTimer.cancel()
            readTimer.cancel()
            throw match {
                case isReadTimeout.load() => HttpTimeoutException(
                    "Client1.1 read response timeout and the connection is closed.")
                case isWriteTimeout.load() => HttpTimeoutException(
                    "Client1.1 write request timeout and the connection is closed.")
                case _ => e
            }
        }
    }

    /**
     * @throws HttpException if too many 1xx responses.
     * @throws SocketException or ConnectionException if something wrong happened in socket.
     */
    func sendRequestTimeout(request: HttpRequest): HttpResponse {
        // check request header
        checkUpgradeAndCloseInHeader(request)
        // send request header
        sendRequestHeaderTimeout(request)

        // if Expect, then wait for 100 Continue
        let expectContinuation = AtomicBool(request.expectContinuation)
        let shouldSendBody = AtomicBool(true)
        // send request body
        let fut = spawn {sendRequestBodyTimeout(request, expectContinuation, shouldSendBody)}

        var responseOp: ?HttpResponse = None
        try {
            // read response

            // method is used to decide whether there is a response body
            // the 1xx response will be discarded
            setReadTimer(request.readTimeout ?? readTimeout)
            var response = readResponse(request)
            responseOp = response
            if (logger.enabled(LogLevel.DEBUG)) {
                httpLogDebug(logger, "[ConnNode#sendRequestTimeout] Client1.1 read response ${response}")
            }
            // process 1xx response
            response = process1xxResponse(response, request, expectContinuation, shouldSendBody)
            responseOp = response
            shouldSendBody.swap(false)
            if (expectContinuation.load()) {
                synchronized(continueMonitor) {
                    continueMonitor.notifyAll()
                }
            }

            // client will close the conn after reading the response message containing the "close" connection option
            // upgrade and connect only depend on the status code
            if (this.shouldClose.load() && !isUpgraded && request.method != "CONNECT") {
                match (response.body) {
                    case body: HttpNormalBodyProvider =>
                        response._body = HttpNormalBody(body)
                        h1Engine.closeConnInUse(this)
                    case _: HttpEmptyBody => h1Engine.closeConnInUse(this)
                    case _ => ()
                }
            }
        } finally {
            // wait until the sending is complete. 
            // when the sending fails, the sending coroutine generates a log 
            try {	 
                fut.get()	 
            } catch (_: SocketException) {}
        }
        // the connNode will be returned or closed
        // until the caller has finished consuming the body.
        // h1Engine.returnConn() does this
        let response = responseOp ?? throw HttpException("Internal error, response is None.")
        response.connNode = this
        if (response.body is HttpEmptyBody) {
            if (isUpgraded || request.method == "CONNECT") {
                httpLogDebug(logger, "[ConnNode#sendRequestTimeout] connection was not returned to connPool")
            } else {
                h1Engine.returnConn(this)
            }
        }
        return response
    }

    private func checkUpgradeAndCloseInHeader(request: HttpRequest): Unit {
        // isUpgraded will be true if the HttpRequest is a request for upgrading to WebSocket.
        // see Client.send(req: HttpRequest)
        if (!request.headers.get("upgrade").isEmpty()) {
            isUpgraded = true
        }
        if (let Some(values) <- request.headers.getInternal("connection")) {
            if (values.splitAnyMatch(SYMBOL_COMMA, "close")) {
                shouldClose.store(true)
            }
        }
    }

    private func sendRequestHeaderTimeout(request: HttpRequest): Unit {
        let bufferBuilder = StringBuilder()
        bufferBuilder.append(request.method)
        bufferBuilder.append(r' ')
        bufferBuilder.append(requestTarget(request))
        bufferBuilder.append(r' ')
        bufferBuilder.append(request.version.toString())
        bufferBuilder.append("\r\n")
        bufferBuilder.append(toHeaderString(request.headers, isToHttpsProxy))

        let headerSize = bufferBuilder.size
        // send request line and headers
        // SocketException means the conn is closed by the server,
        // client should reconnect the server and resend the request again
        httpLogDebug(logger, "[ConnNode#sendRequestHeaderTimeout] Client1.1 send request header")
        setWriteTimer(request.writeTimeout ?? writeTimeout)
        conn.write(unsafe { bufferBuilder.toString().rawData().slice(0, headerSize) })
    }

    private func sendRequestBodyTimeout(
        request: HttpRequest,
        expectContinuation: AtomicBool,
        shouldSendBody: AtomicBool
    ): Unit {
        // wait until 100 continue or final response
        if (expectContinuation.load()) {
            synchronized(continueMonitor) {
                continueMonitor.wait(timeout: Duration.second)
            }
        }
        // send message body
        if (shouldSendBody.load()) {
            httpLogDebug(logger, "[ConnNode#sendRequestTimeout] Client1.1 send request body")
            try {
                sendBody(request)
            } catch (e: SocketException | TlsException) {
                httpLogWarn(logger, "[ConnNode#sendRequestTimeout] Client1.1 send body failed, since ${e.message}")
            }
        }
        writeTimer.cancel()
    }

    private func process1xxResponse(
        initResponse: HttpResponse,
        request: HttpRequest,
        expectContinuation: AtomicBool,
        shouldSendBody: AtomicBool
    ): HttpResponse {
        var response = initResponse
        var countUnfinalResponses = 0
        while (response.status / 100 == 1) {
            countUnfinalResponses++
            // treat 101 as a terminal status
            if (response.status == 101) {
                break
            }
            if (countUnfinalResponses > MAXUNFINALRESPONSES) {
                shouldSendBody.swap(false)
                throw HttpException("Too many 1xx responses: count is '${countUnfinalResponses}'.")
            }
            // to send body
            if (expectContinuation.load() && response.status == 100) {
                expectContinuation.swap(false)
                synchronized(continueMonitor) {
                    continueMonitor.notifyAll()
                }
            }
            // a 1xx response is terminated by the end of the header section
            // it cannot contain content or trailers.
            // RFC9110 15.2.
            // there is no need to worry about the body on the connection
            response = readResponse(request)
            if (logger.enabled(LogLevel.DEBUG)) {
                httpLogDebug(logger, "[ConnNode#sendRequestTimeout] Client1.1 read response ${response}")
            }
        }
        return response
    }

    private func setWriteTimer(writeTimeout: Duration) {
        let capturedState = lifeState.load()
        writeTimer = HttpTimer(
            start: writeTimeout,
            task: {
                =>
                if (isClosed.load()) {
                    return
                }
                if (!lifeState.compareAndSwap(capturedState, capturedState + 1)) {
                    return
                }
                httpLogWarn(logger, "[ConnNode#sendRequestTimeout] Client1.1 write request timeout")
                isWriteTimeout.swap(true)
                h1Engine.closeConnInUse(this)
            }
        )
    }

    private func setReadTimer(readTimeout: Duration) {
        let capturedState = lifeState.load()
        readTimer = HttpTimer(
            start: readTimeout,
            task: {
                =>
                if (isClosed.load()) {
                    return
                }
                if (!lifeState.compareAndSwap(capturedState, capturedState + 1)) {
                    return
                }
                httpLogWarn(logger, "[ConnNode#sendRequestTimeout readTimer] Client1.1 read response timeout")
                isReadTimeout.swap(true)
                h1Engine.closeConnInUse(this)
            }
        )
    }

    private func requestTarget(request: HttpRequest): StringBuilder {
        // the request target format depends on both the method being requested and
        // whether the request is to a proxy.
        // RFC 9112 3.2.
        let requestTarget = StringBuilder()
        // The "authority-form" of request-target is only used for CONNECT requests.
        // It consists of only the uri-host and port number of the tunnel destination,
        // separated by a colon(":").
        // RFC 9112 3.2.3.
        if (request.method == "CONNECT") {
            // authority-form
            if (!request.headers.get("Host").isEmpty()) {
                requestTarget.append(request.headers.getFirst("Host") ?? "")
            } else {
                requestTarget.append(request.url.hostName)
                if (request.url.port.isEmpty()) {
                    if (request.url.scheme == "https") {
                        requestTarget.append(":443")
                    } else if (request.url.scheme == "http") {
                        requestTarget.append(":80")
                    }
                } else {
                    requestTarget.append(":")
                    requestTarget.append(request.url.port)
                }
            }
        // cjlint-ignore -start !G.OTH.03
        // when a client wishes to request OPTIONS for the server as a whole, as opposed to a specific
        // named resource of that server, the client send only "*" (%x2A) as the request-target.
        // for example
        // OPTIONS http://www.example.org:8001 HTTP/1.1
        // should be forwarded by the final proxy as
        // OPTIONS * HTTP/1.1
        // Host: www.example.org:8001
        // RFC 9112 3.2.4.
        // cjlint-ignore -end
        } else if (request.method == "OPTIONS") {
            // asterisk-form
            if (request.url.path.isEmpty()) {
                requestTarget.append(ASTERISK)
            } else {
                requestTarget.append(canonicalPath(request.url.rawPath))
            }

        // when making a request to a proxy, other than a CONNECT or server-wide OPTIONS request,
        // a client send the target URI in "absolute-form" as the request-target
        } else if (isToProxy) {
            // absolute-form
            requestTarget.append(request.url.toString())
        // origin-form
        // absolute-path ["?" query]
        } else {
            requestTarget.append(canonicalPath(request.url.rawPath))
            if (let Some(rawQuery) <- request.url.rawQuery && !rawQuery.isEmpty()) {
                // security: do not remove this read. Accessing url.query triggers
                // checkAndDecode on the raw query, rejecting literal control
                // characters and invalid escapes (including %00) before rawQuery
                // is written to the request line.
                _ = request.url.query
                requestTarget.append("?")
                requestTarget.append(rawQuery)
            }
        }
        return requestTarget
    }

    /**
     * read response from connection
     *
     * @throws SocketException or ConnectionException if something wrong happened in socket.
     */
    private func readResponse(request: HttpRequest): HttpResponse {
        // response-message = status-line CRLF
        //                    *( field-line CRLF )
        //                    CRLF
        //                    [ message-body ]
        let responseBuilder = HttpResponseBuilder()
        // status-line = HTTP-version SP status-code SP [ reason-phrase ]
        let (version, statusCode) = readStatusLine()
        // field-line  = field-name ":" OWS field-value OWS
        let headers = readHeaders()
        if (let Some(values) <- headers.getInternal("connection")) {
            if (values.splitAnyMatch(b',', "close")) {
                shouldClose.store(true)
            }
            if (version == "HTTP/1.0" && !values.splitAnyMatch(b',', "keep-alive")) { // cjlint-ignore !G.EXP.03
                shouldClose.store(true)
            }
        } else if (version == "HTTP/1.0") {
            shouldClose.store(true)
        }

        let resp = responseBuilder
            .version(Protocol.fromString(version))
            .status(statusCode)
            .setHeaders(headers)
            .request(request)
            .build()
        // message-body = *OCTET
        resp._body = getBodyProvider(request.method, resp)
        return resp
    }

    private func readStatusLine(): (String, UInt16) {
        // although the line terminator for the start-line and fields is the sequence CRLF,
        // a recipient may recognize a single LF as a line terminator and ignore any preceding CR
        // a bare CR is a CR character not immediately followed by LF,
        // a recipient of such a bare CR must consider that element to be invalid.
        // see RFC 9112 2.2.
        let statusLine = readLine()
        return try {
            parseAndCheckResponseLine(statusLine)
        } catch (e: HttpException) {
            // Only a status line that does not parse on a reused connection
            // indicates leftovers from the previous response; other parse
            // failures (trailers, headers, status code) describe the message
            // the server sent.
            statusLineUnparseable = true
            throw e
        }
    }

    private func readHeaders(): HttpHeaders {
        // HTTP does not place a predefined limit on the length of each field line,
        // field value, or on the length of a header or trailer section as a whole
        // RFC 9112 5.4.
        // However, we apply limits to protect against malicious servers.
        let header = HttpHeaders()
        var headerSize = 0
        var headerCount = 0

        // although the line terminator for the start-line and fields is the sequence CRLF,
        // a recipient may recognize a single LF as a line terminator and ignore any preceding CR
        // a bare CR is a CR character not immediately followed by LF,
        // a recipient of such a bare CR must consider that element to be invalid.
        // RFC 9112 2.2.
        var line = readLine()
        while (!line.isEmpty()) {
            // field-line       = field-name ":" OWS field-value OWS
            // field-name       = token
            // field-value      = *field-content
            // field-content    = field-vchar
            //                    [ 1*( SP / HTAB / field-vchar ) field-vchar ]
            // field-vchar      = VCHAR / obs-text
            // VCHAR            = %x21-7E
            // obs-text         = %x80-FF
            // RFC 9110 5.5.
            let (name, value) = parseAndCheckHeaderLine(line, false)

            // Security: Check header size limit
            headerSize += name.size + value.size + 1
            if (headerSize >= Int64(DEFAULT_MAX_HEADER_LIST_SIZE)) {
                throw HttpException("Response header size '${headerSize}' exceeds limit '${DEFAULT_MAX_HEADER_LIST_SIZE}'.")
            }

            // Security: Check header count limit
            headerCount++
            if (headerCount > Int64(DEFAULT_MAX_HEADER_COUNT)) {
                throw HttpException("Response header count '${headerCount}' exceeds limit '${DEFAULT_MAX_HEADER_COUNT}'.")
            }

            header.add(name, value)
            line = readLine()
        }
        return header
    }

    private func readLine(): Str {
        let line = conn.readLine()
        if (!line.byteMatches({byte => return byte != CR})) {
            throw HttpException("Status line or header section cannot contain raw CR.")
        }
        return line
    }

    /**
     * get httpBody
     * the presence of a message body in a response depends on both
     * the request method to which it is responding and the response status code.
     * RFC 9112 6.
     */
    private func getBodyProvider(method: String, response: HttpResponse): InputStream {
        let statusCode = response.status
        let headers = response.headers
        // any 2xx response to a CONNECT request implies that the connection will become
        // a tunnel immediately after the empty line that concludes the header fields.
        // a client must ignore any Content-Length or Transfer-Encoding header fields.
        if (method == "CONNECT" && statusCode / 100 == 2) {
            readTimer.cancel()
            headers.del("transfer-encoding")
            headers.del("content-length")
            return HttpEmptyBody.INSTANCE
        }
        // any response to a HEAD request and any response with a 1xx, 204, or 304
        // status code is always terminated by the first empty line after the header fields,
        // regardless of the header field present in the message, and thus cannot contain
        // a message body or trailer section.
        // received in such a message.
        // RFC 9112 6.3.1. and 6.3.2.
        // return connNode when no body
        if (method == "HEAD" || (statusCode / 100 == 1) || statusCode == 204 || statusCode == 304) {
            readTimer.cancel()
            return HttpEmptyBody.INSTANCE
        }

        // body length and chunked
        // bodyLength > 0       bodyType>0,     means content-length,
        // isChunked == true    bodyType==None, means chunked,
        // otherwise            bodyType==-1,   means a response message without a declared message body length
        let bodyLength: ?Int64
        let isChunked: Bool
        var bodyType: ?Int64
        (bodyLength, isChunked) = checkClAndTe(headers)
        bodyType = bodyLength
        if (!isChunked && bodyType == None) {
            bodyType = -1
        }

        // read response body from conn,
        // the connNode will be returned or closed when user finish reading the body
        match (bodyType) {
            case Some(value) =>
                if (value == -1) {
                    response._bodySize = None
                    return ResponseBodyProviderUtilConnectionClose(this, readTimer)
                }
                // Content-Length = 0
                if (value == 0) {
                    readTimer.cancel()
                    return HttpEmptyBody.INSTANCE
                }
                response._bodySize = value
                return HttpNormalBodyProvider(this, value, readTimer)
            case None =>
                checkTrailerInHeader(response.headers, false)
                response._bodySize = None
                return HttpChunkedBodyProvider(this, response, readTimer, 0)
        }
    }

    /**
     * @throws SocketException if something wrong happened in socket.
     */
    private func sendBody(request: HttpRequest) {
        let body = request.body
        // request.contentLength: see checkRequest
        // None: send body in chunked
        // Some: send body in Content-Length
        match (request.contentLength) {
            // chunked
            // chunked-body    = *chunk
            //                   last-chunk
            //                   trailer-section
            //                   CRLF
            // chunk           = chunk-size CRLF
            // last-chunk      = 1*("0") CRLF
            // trailer-section = *( field-line CRLF )
            case None => writeBodyByChunk(body, request.trailers)
            case Some(contentLen) => writeBodyByCT(body, contentLen)
        }
    }

    private func writeBodyByChunk(body: InputStream, trailers: HttpHeaders) {
        match (body) {
            case rb: HttpRawBody =>
                writeChunks(rb.rawBody)
                writeLastChunk(trailers)
            case _ =>
                if (let Some(bb) <- (body as HttpBufferedBody)) {
                    writeChunks(bb.bytes)
                }
                let data = Array<Byte>(CHUNK_SIZE, repeat: 0)
                var readLen = body.read(data)
                while (readLen > 0) {
                    writeChunks(data.slice(0, readLen))
                    readLen = body.read(data)
                }
                writeLastChunk(trailers)
        }
    }

    private func writeChunks(body: Array<Byte>): Unit {
        var sendLen = 0
        while (sendLen < body.size) {
            let len = min(CHUNK_SIZE, body.size - sendLen)
            writeChunk(body.slice(sendLen, len))
            sendLen += len
        }
    }

    private func writeChunk(buf: Array<Byte>): Unit {
        let size = buf.size.toHexString()
        // no chunk-extension
        conn.write(size)
        conn.write("\r\n")
        if (buf.size > 0) {
            conn.write(buf)
            conn.write("\r\n")
        }
    }

    private func writeLastChunk(trailers: HttpHeaders): Unit {
        // write last-chunk
        conn.write("0\r\n")
        // write trailers
        conn.write(trailers.toString())
    }

    private func writeBodyByCT(body: InputStream, contentLen: Int64): Unit {
        if (contentLen == 0) {
            return
        }
        match (body) {
            case rb: HttpRawBody => conn.write(rb.rawBody.slice(0, contentLen))
            case _ =>
                var remainLen = contentLen
                if (let Some(bb) <- (body as HttpBufferedBody)) {
                    conn.write(bb.bytes)
                    remainLen -= bb.length
                    if (remainLen == 0) {
                        return
                    }
                }
                let data = Array<Byte>(contentLen, repeat: 0)
                while (true) {
                    let readLen = body.read(data.slice(0, remainLen))
                    if (readLen <= 0 || remainLen < readLen) {
                        shouldClose.store(true)
                        httpLogError(logger, "[ConnNode#sendBody] the content-length is wrong")
                        return
                    }
                    conn.write(data.slice(0, readLen))
                    remainLen -= readLen
                    if (remainLen == 0) {
                        return
                    }
                }
        }
    }

    /**
     * close the connection
     */
    func close(): Unit {
        if (logger.enabled(LogLevel.TRACE)) {
            httpLogTrace(logger, "[ConnNode#close] start to close")
        }
        if (!isClosed.swap(true)) {
            conn.close()
        }
    }
}

func toHeaderString(httpHeaders: HttpHeaders, excludeProxyAuth: Bool): StringBuilder {
    let stringBuilder = StringBuilder()
    let host = httpHeaders.getFirst("host") ?? throw HttpException("Request headers must contain 'host' field.")
    // a user agent that sends Host should send it as the
    // first field in the header section of a request
    stringBuilder.append("host: ")
    stringBuilder.append(host)
    stringBuilder.append("\r\n")
    httpHeaders.del("host")
    if (excludeProxyAuth) {
        // RFC 9110 11.7.1: proxy credentials must not be forwarded to the
        // origin server; exclude them from serialization non-destructively
        httpHeaders.writeTo(stringBuilder, "proxy-authorization")
    } else {
        httpHeaders.writeTo(stringBuilder)
    }
    httpHeaders.set("host", host)
    return stringBuilder
}

class ResponseBodyProviderUtilConnectionClose <: InputStream & Resource {
    var bytesRead: Int64 = 0
    ResponseBodyProviderUtilConnectionClose(let connNode: ConnNode, let timer: HttpTimer) {}
    // if there is data in the cache,
    // the value is returned immediately
    public func read(buf: Array<Byte>): Int64 {
        if (connNode.conn.isClosed()) {
            return 0
        }

        try {
            let n = connNode.conn.read(buf)
            if (n > 0) {
                // Security: Check body size limit for responses without Content-Length
                // This prevents malicious servers from sending unlimited data
                bytesRead += n
                if (bytesRead > DEFAULT_MAX_BODY_SIZE) {
                    connNode.h1Engine.closeConnInUse(connNode)
                    throw HttpException("Response body size '${bytesRead}' exceeds limit '${DEFAULT_MAX_BODY_SIZE}'.")
                }
            }
            return n
        } catch (e: Exception) {
            connNode.h1Engine.closeConnInUse(connNode)
            if (e is ConnectionException) { // socket is closed
                return 0
            }
            throw e
        }
    }

    public func close(): Unit {
        timer.cancel()
        connNode.h1Engine.closeConnInUse(connNode)
    }

    public func isClosed(): Bool {
        connNode.getBufferConn().isClosed()
    }
}
