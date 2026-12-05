/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.net.tls

import std.collection.{Map, HashMap}
import stdx.net.tls.common.*
import stdx.crypto.common.*
import stdx.crypto.x509.*

public struct TlsClientConfig <: TlsConfig {
    private var _domain: ?String = None
    private var _supportedAlpnProtocols: Array<String> = Array<String>()
    private var _certificate: ?(Array<X509Certificate>, PrivateKey) = None
    private var _signatureAlgorithms: ?Array<SignatureAlgorithm> = None
    /* level 2 means DH key lengh 2048, ECDH key length 224 */
    private var _securityLevel: Int32 = 2
    /* Server certificate verify mode */
    private var _verifyMode: CertificateVerifyMode = CertificateVerifyMode.Default
    /* Supported TLS versions */
    private var _supportedVersions: Array<TlsVersion> = []
    private var _supportedCipherSuites: Map<TlsVersion, Array<String>> = HashMap<TlsVersion, Array<String>>()

    public init() {}

    /**
     * securityLevel 0-5， refer to openssl SSL_CTX_set_security_level
     */
    public mut prop securityLevel: Int32 {
        get() {
            _securityLevel
        }
        set(value) {
            if (value < 0 || value > 5) {
                throw IllegalArgumentException("Invalid securityLevel '${value}': expected 0-5.")
            }
            _securityLevel = value
        }
    }

    /**
     * a pair of client certificate to send and the corresponding private key (not sent)
     */
    mut prop clientCertificate: ?(Array<X509Certificate>, PrivateKey) {
        get() {
            _certificate
        }
        set(v) {
            _certificate = v
        }
    }

    /**
     * specific domain name to request (SNI) or None to not request.
     * When set to a non-empty value, the server certificate is also verified
     * against this name (RFC 6125 hostname verification), except when
     * verifyMode is TrustAll or CustomVerify: with CustomVerify the user
     * callback is responsible for all certificate verification, including
     * the host name.
     * According to RFC 6066 section 3 an SNI 'HostName' must be a DNS name
     * without a trailing dot and must not be an IP literal: an IP literal is
     * never sent as the SNI extension and trailing dots are stripped before
     * sending. Trailing dots are also stripped from the name used for the
     * certificate hostname verification, while an IP literal set value is
     * used as-is for the verification.
     * When None or empty, a direct TlsSocket.client handshake sends no SNI
     * extension and performs no hostname verification; stdx.net.http clients
     * fall back to the request URL host (and verify the certificate against
     * it) only when serverName is None.
     */
    public mut prop serverName: ?String {
        get() {
            return _domain
        }
        set(v) {
            if (let Some(v) <- v) {
                checkString(v, "serverName")
            }
            _domain = v
        }
    }

    public mut prop verifyMode: CertificateVerifyMode {
        get() {
            _verifyMode
        }
        set(v) {
            _verifyMode = v
        }
    }

    /**
     * A list of requested ALPN protocol names
     * client will not negotiate ALPN if the list of empty
     *
     * @throws IllegalArgumentException while alpnList contains null character.
     */
    public mut prop supportedAlpnProtocols: Array<String> {
        get() {
            return _supportedAlpnProtocols
        }
        set(v) {
            for (s in v) {
                checkString(s, "supportedAlpnProtocols")
            }
            _supportedAlpnProtocols = v
        }
    }

    public mut prop supportedVersions: Array<TlsVersion> {
        get() {
            _supportedVersions
        }
        set(v) {
            _supportedVersions = v
        }
    }

    public mut prop supportedCipherSuites: Map<TlsVersion, Array<String>> {
        get() {
            _supportedCipherSuites
        }
        set(v) {
            for ((_, cipherSuites) in v) {
                for (cipherSuite in cipherSuites) {
                    checkString(cipherSuite, "supportedCipherSuites")
                }
            }
            _supportedCipherSuites = v
        }
    }

    /**
     * Client certificate and the corresponding private key
     */
    public mut prop certificate: ?(Array<Certificate>, PrivateKey) {
        get() {
            match (_certificate) {
                case Some(cert) => (cert[0].map({c => c}), cert[1])
                case None => None
            }
        }
        set(v) {
            _certificate = match (v) {
                case Some(cert) => (cert[0].map({c => c as X509Certificate ??
                    throw TlsException("Invalid certificate type: expected X509Certificate.")}), cert[1])
                case None => None
            }
        }
    }

    public mut prop signatureAlgorithms: ?Array<SignatureAlgorithm> {
        get() {
            return _signatureAlgorithms
        }
        set(v) {
            _signatureAlgorithms = v
        }
    }

    /*
     * Callback that is invoked for every handshake providing TLS initial
     * key data that is useful for debugging and decrypting a recorded
     * network dump. Should be NEVER used in production because the
     * provided string parameter is a sensitive data and
     * exposing it's content may seriously harm connection security.
     */
    public var keylogCallback: ?(TlsSocket, String) -> Unit = None
}

extend TlsContext {
    func configureClient(cfg: TlsClientConfig, session: ?TlsClientSession): Unit {
        withContext<Unit> {
            nativeContext, _ => configureClientContext(nativeContext, cfg, session)
        }
    }

    private func configureClientContext(
        context: CPointer<Ctx>,
        cfg: TlsClientConfig,
        session: ?TlsClientSession
    ): Unit {
        configureVerifyMode(cfg.verifyMode)
        configureSecurityLevel(cfg.securityLevel)

        if (let Some((chain, key)) <- cfg.clientCertificate) {
            setCertificateChainAndPrivateKey(chain, key)
        }

        setProtoVersions(context, cfg.supportedVersions)

        if (isVersionEnabled(cfg.supportedVersions, V1_2) &&
            let Some(cipherSuite) <- cfg.supportedCipherSuites.entryView(V1_2).value) {
            setCipherSuitesV1_2(context, cipherSuite)
        }

        if (isVersionEnabled(cfg.supportedVersions, V1_3) &&
            let Some(cipherSuite) <- cfg.supportedCipherSuites.entryView(V1_3).value) {
            setCipherSuitesV1_3(context, cipherSuite)
        }

        let alpnList = cfg.supportedAlpnProtocols
        if (!alpnList.isEmpty()) {
            setClientAlpnProtos(context, alpnList)
        }

        if (let Some(signatureAlgorithms) <- cfg.signatureAlgorithms) {
            setClientSignatureAlgorithms(context, signatureAlgorithms)
        }

        if (let Some(session) <- session) {
            session
                .holder
                .withNativeSession<Unit> {
                    nativeSession => unsafe { CJ_TLS_AddSession(context, nativeSession) }
                }
        }
    }
}
