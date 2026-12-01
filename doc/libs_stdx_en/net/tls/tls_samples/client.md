# Client Example

Example:

<!-- compile -->
```cangjie
import std.net.TcpSocket
import stdx.crypto.x509.X509Certificate
import stdx.net.tls.*
import stdx.net.tls.common.*

main() {
    var config = TlsClientConfig()
    config.verifyMode = TrustAll
    config.supportedAlpnProtocols = ["h2"]

    // For session resumption
    var lastSession: ?TlsClientSession = None
    // Reconnection loop
    while (true) {
        try (socket = TcpSocket("127.0.0.1", 8443)) {
            // First establish TCP connection
            socket.connect()
            try (tls = TlsSocket.client(socket, clientConfig: config, session: lastSession)) {
                try {
                    tls.handshake()
                    // If successful, remember session for next reconnection.
                    // Note: in TLS 1.3 the session ticket is processed during a read on the
                    // socket, so querying here (before any read) may yield None; to capture
                    // the session for resumption, query it after a read has been performed
                    // (e.g. after reading the server response), see the notes on
                    // [TlsClientSession](./../tls_package_api/tls_package_classes.md#class-tlsclientsession).
                    lastSession = match (tls.handshakeResult) {
                        case Some(r) => r.session as TlsClientSession
                        case None => None
                    }
                } catch (e: Exception) {
                    // If negotiation fails, clear the session
                    lastSession = None
                    throw e
                }
                // TLS instance is ready
                tls.write("Hello, peer! Let's discuss our personal secrets.\n".toArray())
            }
        } catch (e: Exception) {
            println("client connection failed ${e}, retrying...")
        }
    }
}
```
