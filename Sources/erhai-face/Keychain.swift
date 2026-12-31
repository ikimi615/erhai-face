import Foundation
import Security

enum KeychainError: Error, LocalizedError {
    case unexpectedStatus(OSStatus)
    case emptyPassword
    case allocationFailed

    var errorDescription: String? {
        switch self {
        case .unexpectedStatus(let status):
            let msg = (SecCopyErrorMessageString(status, nil) as String?) ?? "OSStatus \(status)"
            return "Keychain 错误: \(msg) (\(status))"
        case .emptyPassword:
            return "密码不能为空"
        case .allocationFailed:
            return "无法分配受保护的密码内存页"
        }
    }
}

/// Ephemeral `mlock()`-backed secret byte buffer wiped deterministically via `memset_s`.
/// Avoids keeping immutable ARC-managed Swift `String` copies of user credentials in daemon RAM.
final class LockedSecret {
    private let lock = NSLock()
    private var ptr: UnsafeMutablePointer<UInt8>?
    private(set) var count: Int
    private var wasLocked: Int32 = 0

    init?(bytes: UnsafeRawBufferPointer) {
        guard !bytes.isEmpty, let base = bytes.baseAddress else {
            return nil
        }
        var lockedFlag: Int32 = 0
        guard let buf = erhai_secret_alloc(bytes.count, &lockedFlag) else {
            return nil
        }
        memcpy(buf, base, bytes.count)
        self.ptr = buf
        self.count = bytes.count
        self.wasLocked = lockedFlag
    }

    init?(cString: UnsafePointer<CChar>) {
        let len = strlen(cString)
        guard len > 0 else { return nil }
        var lockedFlag: Int32 = 0
        guard let buf = erhai_secret_alloc(len, &lockedFlag) else {
            return nil
        }
        memcpy(buf, cString, len)
        self.ptr = buf
        self.count = len
        self.wasLocked = lockedFlag
    }

    func constantTimeEquals(_ other: LockedSecret) -> Bool {
        lock.lock()
        other.lock.lock()
        defer {
            other.lock.unlock()
            lock.unlock()
        }
        guard let p1 = ptr, let p2 = other.ptr, count > 0, count == other.count else {
            return false
        }
        var diff: UInt8 = 0
        for i in 0..<count {
            diff |= (p1[i] ^ p2[i])
        }
        return diff == 0
    }

    func withUnsafeBytes<R>(_ body: (UnsafeBufferPointer<UInt8>) throws -> R) rethrows -> R? {
        lock.lock()
        defer { lock.unlock() }
        guard let p = ptr, count > 0 else { return nil }
        return try body(UnsafeBufferPointer(start: p, count: count))
    }

    /// Transcodes UTF-8 bytes directly into a locked UTF-16 `UniChar` buffer for `CGEvent`
    /// without constructing an intermediate Swift `String`, wiping the UTF-16 buffer immediately after.
    func withUTF16Units<R>(_ body: (UnsafeBufferPointer<UniChar>) -> R) -> R? {
        lock.lock()
        defer { lock.unlock() }
        guard let src = ptr, count > 0 else { return nil }

        let maxUnits = count * 2
        var u16Locked: Int32 = 0
        let byteLen = maxUnits * MemoryLayout<UniChar>.stride
        guard let rawU16 = erhai_secret_alloc(byteLen, &u16Locked) else {
            return nil
        }
        defer {
            erhai_secret_free(rawU16, byteLen, u16Locked)
        }
        let u16 = UnsafeMutableRawPointer(rawU16).assumingMemoryBound(to: UniChar.self)
        var outCount = 0
        var i = 0
        while i < count {
            let b0 = UInt32(src[i])
            var cp: UInt32 = 0xFFFD
            if b0 < 0x80 {
                cp = b0
                i += 1
            } else if (b0 & 0xE0) == 0xC0, i + 1 < count {
                let b1 = UInt32(src[i + 1]) & 0x3F
                cp = ((b0 & 0x1F) << 6) | b1
                i += 2
            } else if (b0 & 0xF0) == 0xE0, i + 2 < count {
                let b1 = UInt32(src[i + 1]) & 0x3F
                let b2 = UInt32(src[i + 2]) & 0x3F
                cp = ((b0 & 0x0F) << 12) | (b1 << 6) | b2
                i += 3
            } else if (b0 & 0xF8) == 0xF0, i + 3 < count {
                let b1 = UInt32(src[i + 1]) & 0x3F
                let b2 = UInt32(src[i + 2]) & 0x3F
                let b3 = UInt32(src[i + 3]) & 0x3F
                cp = ((b0 & 0x07) << 18) | (b1 << 12) | (b2 << 6) | b3
                i += 4
            } else {
                i += 1
            }

            if cp <= 0xFFFF {
                u16[outCount] = UniChar(cp)
                outCount += 1
            } else if cp <= 0x10FFFF {
                let v = cp - 0x10000
                u16[outCount] = UniChar(0xD800 + (v >> 10))
                u16[outCount + 1] = UniChar(0xDC00 + (v & 0x3FF))
                outCount += 2
            }
        }
        guard outCount > 0 else { return nil }
        return body(UnsafeBufferPointer(start: u16, count: outCount))
    }

    func wipe() {
        lock.lock()
        let p = ptr
        let n = count
        let l = wasLocked
        ptr = nil
        count = 0
        wasLocked = 0
        lock.unlock()
        if let p = p {
            erhai_secret_free(p, n, l)
        }
    }

    deinit {
        wipe()
    }
}

/// Ordinary software-protected macOS Keychain storage.
/// Intentionally avoids Secure Enclave / Biometry ACLs because OnePlus Pad 2 Pro has no SEP.
final class PasswordKeychain {
    static let service = "com.erhai.face-unlock"
    static var account: String { NSUserName() }

    private static func baseQuery() -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
    }

    static func save(secret: LockedSecret) throws {
        let status: OSStatus? = secret.withUnsafeBytes { buf in
            guard let base = buf.baseAddress, !buf.isEmpty else {
                return errSecParam
            }
            guard let cfData = CFDataCreate(kCFAllocatorDefault, base, buf.count) else {
                return errSecAllocate
            }
            SecItemDelete(baseQuery() as CFDictionary)

            var query = baseQuery()
            query[kSecValueData as String] = cfData
            query[kSecAttrLabel as String] = "Erhai Face Unlock Password"
            // Readable while screen is locked (after first login since boot), no SEP required
            query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            return SecItemAdd(query as CFDictionary, nil)
        }
        guard let st = status else {
            throw KeychainError.emptyPassword
        }
        guard st == errSecSuccess else {
            throw KeychainError.unexpectedStatus(st)
        }
    }

    static func save(password: String) throws {
        guard !password.isEmpty else {
            throw KeychainError.emptyPassword
        }
        var data = Data(password.utf8)
        defer {
            data.withUnsafeMutableBytes { raw in
                erhai_secure_zero(raw.baseAddress, raw.count)
            }
        }
        let secret: LockedSecret? = data.withUnsafeBytes { raw in
            LockedSecret(bytes: raw)
        }
        guard let locked = secret else {
            throw KeychainError.allocationFailed
        }
        defer { locked.wipe() }
        try save(secret: locked)
    }

    /// Loads the stored password directly into an `mlock()`-backed `LockedSecret`.
    static func loadLockedSecret() -> (LockedSecret?, OSStatus) {
        var query = baseQuery()
        query[kSecReturnData as String] = kCFBooleanTrue
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, var data = result as? Data, !data.isEmpty else {
            return (nil, status)
        }
        let secret: LockedSecret? = data.withUnsafeBytes { raw in
            LockedSecret(bytes: raw)
        }
        data.withUnsafeMutableBytes { raw in
            erhai_secure_zero(raw.baseAddress, raw.count)
        }
        return (secret, status)
    }

    static func exists() -> Bool {
        var query = baseQuery()
        query[kSecReturnAttributes as String] = kCFBooleanTrue
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        let status = SecItemCopyMatching(query as CFDictionary, nil)
        return status == errSecSuccess
    }

    static func delete() -> Bool {
        let status = SecItemDelete(baseQuery() as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}
