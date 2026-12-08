/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.net.tls

import stdx.net.tls.common.*

const NULL_BYTE = "\0"

func enableSNI(context: CPointer<Ctx>): Unit {
    unsafe {
        CJ_TLS_ServerEnableSNI(context)
    }
}

extend TlsVersion {
    func toNumericConstant(): Int32 {
        match (this) {
            case V1_2 => CJTLS_PROTO_VERSION_1_2
            case V1_3 => CJTLS_PROTO_VERSION_1_3
            case _ => CJTLS_PROTO_VERSION_BUTT
        }
    }
}

/*
 * An empty supportedVersions keeps the library defaults, i.e. all supported
 * versions are enabled, matching how setProtoVersions treats an empty list.
 * A non-empty list enables only the versions it names: cipher suite pins for
 * other versions are not applied.
 */
func isVersionEnabled(supportedVersions: Array<TlsVersion>, version: TlsVersion): Bool {
    supportedVersions.isEmpty() || supportedVersions.contains(version)
}

/*
 * @throws TlsException while the minVersion and maxVersion are not set together,
 * or proto versions is set failed.
 */
func setProtoVersions(ctx: CPointer<Ctx>, supportedVersions: Array<TlsVersion>): Unit {
    if (supportedVersions.isEmpty()) {
        return
    }
    let (minVersion, maxVersion) = match ((supportedVersions.contains(V1_2), supportedVersions.contains(V1_3))) {
        case (false, false) => return
        case (true, false) => (V1_2, V1_2)
        case (false, true) => (V1_3, V1_3)
        case (true, true) => (V1_2, V1_3)
    }
    var ret = unsafe { CJ_TLS_SetProtoVersions(ctx, minVersion.toNumericConstant(), maxVersion.toNumericConstant()) }
    if (ret <= 0) {
        throw TlsException("Failed to set proto versions: '${minVersion}' ~ '${maxVersion}'.")
    }
}

/*
 * @throws IllegalArgumentException while string contains null character.
 */
func checkString(str: String, sourceProperty: String): Unit {
    if (str.contains(NULL_BYTE)) {
        throw IllegalArgumentException("TLS config property '${sourceProperty}' contains null character.")
    }
}

/*
 * Basic heuristic to check whether the host is an IP literal:
 * any string containing ':' is treated as an IPv6 literal,
 * a string consisting of digits and dots with at least one dot is treated as an IPv4 literal.
 */
func isIpLiteral(host: String): Bool {
    if (host.isEmpty()) {
        return false
    }
    if (let Some(_) <- host.indexOf(b':')) {
        return true
    }
    var hasDot = false
    for (c in host) {
        if (c == b'.') {
            hasDot = true
            continue
        }
        if (!c.isAsciiNumber()) {
            return false
        }
    }
    return hasDot
}

/*
 * Returns the name with all trailing dots stripped.
 */
func stripTrailingDots(name: String): String {
    var result = name
    while (!result.isEmpty() && result[result.size - 1] == b'.') {
        result = result[..result.size - 1]
    }
    return result
}

/*
 * Returns the host name suitable for the RFC 6066 section 3 SNI 'HostName'
 * extension, or None if the name must not be sent as SNI:
 * IP literals are not permitted in 'HostName' and a name consisting only
 * of dots has no meaningful value. The name must be sent without a
 * trailing dot, so trailing dots are stripped. Any other name is
 * returned unchanged (including its case).
 */
func hostnameInSNI(name: String): ?String {
    var host = name
    // strip the brackets of an IPv6 literal
    if (host.size >= 2 && host[0] == b'[' && host[host.size - 1] == b']') {
        host = host[1..host.size - 1]
    }
    // strip the zone identifier of an IPv6 literal, e.g. 'fe80::1%eth0'
    if (let Some(zoneIndex) <- host.lastIndexOf(b'%')) {
        if (zoneIndex > 0) {
            host = host[..zoneIndex]
        }
    }
    if (isIpLiteral(host)) {
        return None
    }
    let result = stripTrailingDots(name)
    if (result.isEmpty()) {
        return None
    }
    return Some(result)
}

/*
 * Returns the host name used for the certificate hostname verification:
 * trailing dots are stripped, mirroring the SNI normalization above.
 * Go applies the same trailing-dot normalization on the verification
 * side (crypto/x509 matchHostnames trims a trailing dot from both the
 * pattern and the host), so 'example.com.' must match the SAN
 * 'example.com' instead of failing the verification of a valid
 * certificate. A name consisting only of dots has no meaningful
 * normalized value and is returned as-is, so that the verification
 * fails closed.
 */
func hostnameForVerify(name: String): String {
    let result = stripTrailingDots(name)
    if (result.isEmpty()) {
        return name
    }
    return result
}

// try-with-resources having proper return type
func tryWith<R, Ret>(resource: R, block: (R) -> Ret): Ret where R <: Resource {
    try {
        block(resource)
    } finally {
        resource.close()
    }
}

func copy(source!: CPointer<Byte>, destination!: Array<Byte>, count!: UIntNative) {
    unsafe {
        let acq = acquireArrayRawData(destination)
        let result = memcpy_s(acq.pointer, UIntNative(destination.size), source, count)
        releaseArrayRawData(acq)
        if (result != 0) {
            throw TlsException("Failed to copy '${count}' bytes.")
        }
    }
}

extend<T> CPointer<T> {
    func ifNotNull<R>(block: (CPointer<T>) -> R): ?R {
        if (isNull()) {
            None
        } else {
            block(this)
        }
    }
}

unsafe func toArray(ptr: CPointer<Byte>, size: UIntNative): Array<Byte> {
    if (ptr.isNull() && size != 0) {
        throw NoneValueException("Native pointer is null.")
    }

    let result = Array<Byte>(Int64(size), repeat: 0)
    if (size != 0) {
        copy(source: ptr, destination: result, count: size)
    }
    return result
}

func malloc<T>(count!: Int64 = 1, initial!: ?T = None): NativePointerResource<T> where T <: CType {
    NativePointerResource<T>(count, initial)
}

func mallocCopyOf<T>(source: ?Array<T>): NativePointerResource<T> where T <: CType {
    match (source) {
        case Some(source) => mallocCopyOf(source)
        case None => NativePointerResource<T>()
    }
}

func mallocCopyOf<T>(source: Array<T>): NativePointerResource<T> where T <: CType {
    let result = NativePointerResource<T>(source.size, None)
    for (index in 0..source.size) {
        unsafe {
            result.pointer.write(index, source[index])
        }
    }
    return result
}

class NativePointerResource<T> <: Resource where T <: CType {
    private var pointer_: CPointer<T>

    prop pointer: CPointer<T> {
        get() {
            pointer_
        }
    }

    mut prop value: T {
        get() {
            unsafe { pointer_.read() }
        }
        set(newValue) {
            unsafe { pointer_.write(newValue) }
        }
    }

    init() {
        pointer_ = CPointer()
    }

    init(count: Int64, sample: ?T) {
        unsafe {
            if (count <= 0) {
                throw IllegalArgumentException("Invalid count '${count}': expected positive value.")
            }
            pointer_ = LibC.malloc(count: count)
            if (pointer_.isNull()) {
                throw TlsException("Failed to allocate memory.")
            }
            if (let Some(s) <- sample) {
                for (index in 0..count) {
                    pointer_.write(index, s)
                }
            }
        }
    }

    public override func isClosed(): Bool {
        pointer_.isNull()
    }
    public override func close(): Unit {
        unsafe {
            LibC.free(pointer_)
            pointer_ = CPointer()
        }
    }
}

class ArrayBuilder<T> {
    private var items: Array<?T>
    private var size_ = 0

    init(capacity: Int64) {
        items = Array<?T>(capacity, repeat: None)
    }

    init() {
        this(10)
    }

    func append(item: T): Unit {
        if (size_ == items.size) {
            grow()
        }

        items[size_] = Some(item)
        size_++
    }

    func toArray(): Array<T> {
        Array<T>(size_) {
            index => items[index].getOrThrow()
        }
    }

    func isEmpty() {
        size_ == 0
    }

    private func grow(): Unit {
        let newArray = Array<?T>((items.size * 3 / 2) + 1, repeat: None)
        items.copyTo(newArray, 0, 0, items.size)
        items = newArray
    }
}

func checkDynMsg(dynMsg: DynMsg): Unit {
    if (!dynMsg.found) {
        let funcName = CString(dynMsg.funcName).toString()
        throw TlsException("Failed to load OpenSSL library or function '${funcName}'.")
    }
}
