import Foundation

// CryptoKit exists only on Apple platforms, so sealing and opening chunks do too. The header is portable.
#if canImport(CryptoKit)
import CryptoKit
#endif

/// The start of a backup file, `ab1`: three lines that anyone can read. The format is in
/// `docs/privacy/encryption-format.md` ("Backups"). Its body is sealed in chunks (`BackupSealer`, `BackupOpener`).
///
/// The locked copy of the keys is here, outside the seal, because someone with only the file and the recovery code
/// needs it to get the key.
package struct BackupHeader: Equatable, Sendable {
    /// The first part of every backup.
    static let version = "ab1"
    /// The most bytes a header has. A reader needs no more of the file than this to read it.
    package static let maximumLength = 4096
    static let saltLength = 32

    /// The ID of the content key that the body's key comes from.
    package let keyID: KeyID
    /// Random bytes, new for each backup, so that no two bodies have the same key.
    let salt: Data
    /// `nil` if there was no recovery code yet.
    package let lockedCopy: LockedCopy?

    /// The locked copy of the keys, as it syncs, and when its recovery code was made.
    package struct LockedCopy: Equatable, Sendable {
        /// Its text (`LockedKeys`). A newer Atrium may have written it, so only unlocking it reads what it says.
        package let text: String
        /// In milliseconds since 1970.
        package let madeAt: Int64

        /// It's `nil` if either wouldn't fit on its line.
        package init?(text: String, madeAt: Int64) {
            guard (1...4000).contains(text.utf8.count), text.utf8.allSatisfy({ (0x21...0x7E).contains($0) }),
                (0...9_999_999_999_999).contains(madeAt)
            else { return nil }
            self.text = text
            self.madeAt = madeAt
        }
    }

    init(keyID: KeyID, salt: Data, lockedCopy: LockedCopy?) {
        self.keyID = keyID
        self.salt = salt
        self.lockedCopy = lockedCopy
    }

    /// The header as it's written. Every chunk of the body authenticates all of it.
    package var bytes: Data {
        let lines = [
            "\(Self.version).\(keyID.rawValue).\(salt.base64EncodedString())",
            lockedCopy?.text ?? "",
            lockedCopy.map { String($0.madeAt) } ?? "",
        ]
        return Data(lines.map { $0 + "\n" }.joined().utf8)
    }

    /// Reads the header that `file` starts with.
    ///
    /// - Parameter file: The first `maximumLength` bytes of a file, or all of a shorter one.
    /// - Throws: `BackupError.notABackup`, `.newerVersion` or `.damaged`.
    package init(startOf file: Data) throws(BackupError) {
        let start = String(decoding: file.prefix(16), as: UTF8.self)
        guard start.hasPrefix(Self.version + ".") else {
            throw start.prefixMatch(of: /ab[1-9][0-9]*\./) == nil ? .notABackup : .newerVersion
        }
        let lines = file.split(separator: UInt8(ascii: "\n"), maxSplits: 3, omittingEmptySubsequences: false)
            .map { String(decoding: $0, as: UTF8.self) }
        guard lines.count == 4 else { throw .damaged }
        let parts = lines[0].split(separator: ".")
        guard parts.count == 3, let keyID = KeyID(rawValue: String(parts[1])),
            let salt = Data(base64Encoded: String(parts[2])), salt.count == Self.saltLength
        else { throw .damaged }
        let lockedCopy = Int64(lines[2]).flatMap { LockedCopy(text: lines[1], madeAt: $0) }
        self.init(keyID: keyID, salt: salt, lockedCopy: lockedCopy)
        // Writing it again rejects every other spelling, and a line that couldn't be read.
        guard file.starts(with: bytes) else { throw .damaged }
    }
}

/// Why Atrium couldn't make a backup, or restore one.
///
/// The descriptions never include data, keys or file paths, so they're safe to log (CLAUDE.md rule 6).
public enum BackupError: Error, Equatable, Sendable, CustomStringConvertible {
    /// There's no key on this device yet, so nothing can seal a backup.
    case noKey
    /// The file isn't a backup.
    case notABackup
    /// A newer version of Atrium made the backup, and it holds something this version doesn't know.
    case newerVersion
    /// The backup was changed, damaged or cut off.
    case damaged
    /// The key that opens the backup isn't on this device. The recovery code can bring it back
    /// (`KeyManager.recover(with:from:)`).
    case missingKey(KeyID)
    /// Atrium already holds something, and a backup only restores into an empty one.
    case notEmpty

    public var description: String {
        switch self {
        case .noKey: "there's no key on this device yet to seal a backup with"
        case .notABackup: "the file isn't an Atrium backup"
        case .newerVersion: "a newer version of Atrium made the backup"
        case .damaged: "the backup is damaged or cut off"
        case .missingKey(let keyID): "the backup was sealed with key \(keyID), which isn't on this device"
        case .notEmpty: "a backup can only be restored into an empty Atrium"
        }
    }
}

#if canImport(CryptoKit)
extension BackupHeader {
    /// The header of a new backup, with a salt from the system's secure random generator.
    ///
    /// - Parameter key: The content key that the body's key will come from.
    package init(key: ContentKey, lockedCopy: LockedCopy?) {
        let salt = SymmetricKey(size: .init(bitCount: 8 * Self.saltLength)).withUnsafeBytes { Data($0) }
        self.init(keyID: key.id, salt: salt, lockedCopy: lockedCopy)
    }

    /// The nonce of the chunk with this number, counting from 0.
    fileprivate static func nonce(_ number: UInt64, isLast: Bool) throws -> AES.GCM.Nonce {
        let count = withUnsafeBytes(of: number.bigEndian) { Data($0) }
        return try AES.GCM.Nonce(data: Data(count: 3) + count + [isLast ? 1 : 0])
    }
}

/// Seals the body of a backup in chunks. A chunk opens only in its own place, and the last one only as the last, so a file
/// that was cut off doesn't open.
package struct BackupSealer {
    /// How many bytes every chunk but the last holds.
    static let chunkLength = 1_048_576

    private let header: Data
    private let key: SymmetricKey
    private var number: UInt64 = 0
    /// What isn't sealed yet. A full chunk stays here until something follows it, because it could be the last.
    private var waiting = Data()

    /// - Parameter key: The content key that `header` names.
    package init(_ header: BackupHeader, key: ContentKey) {
        self.header = header.bytes
        self.key = key.backupKey(salt: header.salt)
    }

    /// Adds `more` to the body, and gives the chunks that are now ready to write, if any.
    package mutating func seal(_ more: Data) throws -> Data {
        waiting.append(more)
        var chunks = Data()
        while waiting.count > Self.chunkLength {
            chunks.append(try sealChunk(waiting.prefix(Self.chunkLength), isLast: false))
            waiting = Data(waiting.dropFirst(Self.chunkLength))
        }
        return chunks
    }

    /// Seals what's left as the last chunk. The body holds at least one byte by now, because an empty DEFLATE stream has
    /// two.
    package mutating func finish() throws -> Data {
        try sealChunk(waiting, isLast: true)
    }

    private mutating func sealChunk(_ chunk: Data, isLast: Bool) throws -> Data {
        let nonce = try BackupHeader.nonce(number, isLast: isLast)
        let box = try AES.GCM.seal(chunk, using: key, nonce: nonce, authenticating: header)
        number += 1
        return box.ciphertext + box.tag
    }
}

/// Opens the body of a backup, chunk by chunk, in order.
package struct BackupOpener {
    /// How many bytes every sealed chunk but the last has.
    package static let chunkLength = BackupSealer.chunkLength + SealedFormat.tagLength

    private let header: Data
    /// The body's key, from each content key with the ID that the header names.
    private let keys: [SymmetricKey]
    private var number: UInt64 = 0

    /// - Throws: `BackupError.missingKey` if `keyring` doesn't have the key that `header` names.
    package init(_ header: BackupHeader, keyring: Keyring?) throws(BackupError) {
        let keys = keyring?.keys(withID: header.keyID) ?? []
        guard !keys.isEmpty else { throw .missingKey(header.keyID) }
        self.header = header.bytes
        self.keys = keys.map { $0.backupKey(salt: header.salt) }
    }

    /// Opens the next `chunkLength` bytes of the body, or what's left if they're the last.
    ///
    /// - Throws: `BackupError.damaged` if they aren't what was sealed in this place.
    package mutating func open(_ chunk: Data, isLast: Bool) throws(BackupError) -> Data {
        for key in keys {
            if let nonce = try? BackupHeader.nonce(number, isLast: isLast),
                let box = try? AES.GCM.SealedBox(
                    nonce: nonce, ciphertext: chunk.dropLast(SealedFormat.tagLength),
                    tag: chunk.suffix(SealedFormat.tagLength)),
                let plaintext = try? AES.GCM.open(box, using: key, authenticating: header)
            {
                number += 1
                return plaintext
            }
        }
        throw .damaged
    }
}
#endif
