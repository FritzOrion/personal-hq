// CryptoKit exists only on Apple platforms. The rest of this target is portable and also builds on
// Linux, in the Docker test lane (ADR 0014).
#if canImport(CryptoKit)
import CryptoKit
import Foundation

/// The key that seals Atrium's synced content: 256 random bits (ADR 0017, "Keys").
///
/// The first device creates it, and iCloud Keychain brings it to the others. Values are never sealed with
/// it directly. Each use gets its own key derived from it with HKDF, so uses added later can't interfere.
///
/// Its descriptions show only its ID, never the key.
public struct ContentKey: Sendable {
    /// The key's public ID, which every value it seals records.
    public let id: KeyID
    /// The AES-256-GCM key for sealed values.
    let valueKey: SymmetricKey
    /// The HMAC-SHA256 key for signatures.
    let signingKey: SymmetricKey
    /// The 256 random bits themselves.
    private let key: SymmetricKey

    /// A new random key, from the system's secure random generator.
    public static func generate() -> ContentKey {
        ContentKey(SymmetricKey(size: .bits256))
    }

    /// The key with these 32 bytes.
    ///
    /// - Throws: `SealingError.invalidKey` for any other length.
    public init(rawRepresentation bytes: some ContiguousBytes) throws(SealingError) {
        let key = SymmetricKey(data: bytes)
        guard key.bitCount == 256 else { throw .invalidKey }
        self.init(key)
    }

    private init(_ key: SymmetricKey) {
        self.key = key
        let idBytes = Self.derive(from: key, info: "HQ key ID v1", byteCount: KeyID.byteCount)
        id = KeyID(bytes: idBytes.withUnsafeBytes { Array($0) })
        valueKey = Self.derive(from: key, info: "HQ sealed values v1", byteCount: 32)
        signingKey = Self.derive(from: key, info: "Atrium sync signature v1", byteCount: 32)
    }

    /// The key's 32 bytes. Only AtriumKit reads them: to keep the key in iCloud Keychain, and to lock a copy with
    /// the recovery code (`LockedKeys`).
    package var rawRepresentation: Data {
        key.withUnsafeBytes { Data($0) }
    }

    /// The AES-256-GCM key for the body of the one backup whose header holds `salt` (`BackupHeader`).
    func backupKey(salt: Data) -> SymmetricKey {
        Self.derive(from: key, info: "Atrium backup v1", salt: salt, byteCount: 32)
    }

    /// HKDF-SHA256. The key is already uniformly random, so it needs no salt (RFC 5869, 3.1), except to give each of
    /// several uses a key of its own.
    private static func derive(
        from key: SymmetricKey, info: String, salt: Data = Data(), byteCount: Int
    ) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: key, salt: salt, info: Data(info.utf8), outputByteCount: byteCount)
    }
}

extension ContentKey: Equatable {
    /// Whether the two keys are the same 256 bits. CryptoKit compares them in constant time.
    public static func == (lhs: ContentKey, rhs: ContentKey) -> Bool {
        lhs.key == rhs.key
    }
}

extension ContentKey: CustomStringConvertible, CustomReflectable {
    public var description: String { "content key \(id)" }
    public var customMirror: Mirror { Mirror(self, children: ["id": id]) }
}
#endif
