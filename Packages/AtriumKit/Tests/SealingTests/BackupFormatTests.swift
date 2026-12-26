import Foundation
import Testing

@testable import Sealing

#if canImport(CryptoKit)
import CryptoKit
#endif

@Suite("The backup format")
struct BackupFormatTests {
    // From `scripts/sealing-reference.py`, written from docs/privacy/encryption-format.md: the key 0x00 to 0x1f, the salt
    // 0xc0 to 0xdf, and `LockedKeysTests.oneKey`, whose code was made on 25 December 2026 at 00:00:00.123 UTC. A fixed
    // salt makes them repeatable. Atrium never reuses one.
    static let firstLine = "ab1.9170e41f.wMHCw8TFxsfIycrLzM3Oz9DR0tPU1dbX2Nna29zd3t8="
    static let text = "\(firstLine)\n\(LockedKeysTests.oneKey)\n1798156800123\n"
    static let textWithoutCode = "\(firstLine)\n\n\n"

    static let header = BackupHeader(
        keyID: LockedKeysTests.firstID, salt: Data((0xC0...0xDF).map { UInt8($0) }),
        lockedCopy: BackupHeader.LockedCopy(text: LockedKeysTests.oneKey, madeAt: 1_798_156_800_123))

    // MARK: - The header

    @Test("The header matches an independent implementation, with a recovery code and without")
    func headerKnownAnswers() throws {
        #expect(Self.header.lockedCopy != nil)
        #expect(Self.header.bytes == Data(Self.text.utf8))
        let withoutCode = BackupHeader(keyID: Self.header.keyID, salt: Self.header.salt, lockedCopy: nil)
        #expect(withoutCode.bytes == Data(Self.textWithoutCode.utf8))
    }

    @Test("A header reads back exactly, whatever follows it", arguments: [text, textWithoutCode])
    func parse(text: String) throws {
        for body in [Data(), Data("\n\n".utf8), Data([0x00, 0xFF, 0x0A])] {
            let header = try BackupHeader(startOf: Data(text.utf8) + body)
            #expect(header.bytes == Data(text.utf8))
            #expect(header.keyID == LockedKeysTests.firstID)
            #expect(header.lockedCopy == (text == Self.text ? Self.header.lockedCopy : nil))
        }
    }

    @Test("A later version of the locked copy, and the first and last dates, are kept as they are")
    func lockedCopies() throws {
        for (text, date) in [("hqr2.anything", Int64(0)), (String(repeating: "~", count: 4000), 9_999_999_999_999)] {
            let copy = try #require(BackupHeader.LockedCopy(text: text, madeAt: date))
            let header = BackupHeader(keyID: Self.header.keyID, salt: Self.header.salt, lockedCopy: copy)
            #expect(header.bytes.count <= BackupHeader.maximumLength)
            #expect(try BackupHeader(startOf: header.bytes) == header)
        }
    }

    @Test(
        "A locked copy that wouldn't be one short line is refused",
        arguments: ["", "hqr1 x", "hqr1\nx", "hqr1\r", "hqr1é", String(repeating: "x", count: 4001)]
    )
    func unfitCopy(text: String) {
        #expect(BackupHeader.LockedCopy(text: text, madeAt: 0) == nil)
    }

    @Test("A date outside 1970 to 2286 is refused", arguments: [-1, 10_000_000_000_000])
    func unfitDate(date: Int64) {
        #expect(BackupHeader.LockedCopy(text: "hqr1.x", madeAt: date) == nil)
    }

    @Test(
        "A file that doesn't start as a backup does isn't one",
        arguments: ["", "ab1", "AB1.", " ab1.", "ab.", "ab0.", "ab01.", "ab1x.", "hq1.9170e41f.", "PK\u{3}", "\n\n\n"]
    )
    func notABackup(text: String) {
        #expect(throws: BackupError.notABackup) { try BackupHeader(startOf: Data(text.utf8)) }
    }

    @Test("A newer version is told apart", arguments: ["ab2.", "ab10.anything\nelse", "ab2.\(firstLine)\n\n\n"])
    func newerVersion(text: String) {
        #expect(throws: BackupError.newerVersion) { try BackupHeader(startOf: Data(text.utf8)) }
    }

    static let damaged: [String] = [
        "ab1.",
        firstLine,
        "\(firstLine)\n\n",
        // Only one of the last two lines.
        "\(firstLine)\n\(LockedKeysTests.oneKey)\n\n",
        "\(firstLine)\n\n1798156800123\n",
        // Other spellings of the date.
        "\(firstLine)\nhqr1.x\n01798156800123\n",
        "\(firstLine)\nhqr1.x\n+1798156800123\n",
        "\(firstLine)\nhqr1.x\n-1\n",
        "\(firstLine)\nhqr1.x\n1798156800123 \n",
        "\(firstLine)\nhqr1.x\n1798156800.123\n",
        "\(firstLine)\r\n\n\n",
        // Other first lines.
        "ab1.9170E41F.wMHCw8TFxsfIycrLzM3Oz9DR0tPU1dbX2Nna29zd3t8=\n\n\n",
        "ab1.9170e41f\n\n\n",
        "\(firstLine).\n\n\n",
        "ab1..9170e41f.wMHCw8TFxsfIycrLzM3Oz9DR0tPU1dbX2Nna29zd3t8=\n\n\n",
        // Base64 without its "=" padding, with stray bits after the last byte, or of 31 or 33 bytes.
        "\(firstLine.dropLast())\n\n\n",
        "\(firstLine.dropLast(2))9=\n\n\n",
        "ab1.9170e41f.\(Data(count: 31).base64EncodedString())\n\n\n",
        "ab1.9170e41f.\(Data(count: 33).base64EncodedString())\n\n\n",
    ]

    @Test("Anything else that starts as a backup does is damaged", arguments: damaged)
    func damagedHeader(text: String) {
        #expect(throws: BackupError.damaged) { try BackupHeader(startOf: Data(text.utf8)) }
    }

    #if canImport(CryptoKit)
    // MARK: - The body

    let keyring = Keyring(current: LockedKeysTests.firstKey)

    /// Seals `plaintext`, given in pieces of this length, and gives the chunks.
    static func sealed(_ plaintext: Data, inPiecesOf length: Int = 1 << 16) throws -> [Data] {
        var sealer = BackupSealer(header, key: LockedKeysTests.firstKey)
        var body = Data()
        for start in stride(from: 0, to: plaintext.count, by: length) {
            body.append(try sealer.seal(plaintext.dropFirst(start).prefix(length)))
        }
        body.append(try sealer.finish())
        return stride(from: 0, to: body.count, by: BackupOpener.chunkLength).map {
            Data(body.dropFirst($0).prefix(BackupOpener.chunkLength))
        }
    }

    /// Opens chunks in order, the last as the last.
    static func opened(_ chunks: [Data], header: BackupHeader = header, keyring: Keyring) throws -> Data {
        var opener = try BackupOpener(header, keyring: keyring)
        return try chunks.indices.reduce(into: Data()) { plaintext, index in
            plaintext.append(try opener.open(chunks[index], isLast: index == chunks.count - 1))
        }
    }

    @Test("The body's key and a short body match an independent implementation, both ways")
    func bodyKnownAnswers() throws {
        let key = LockedKeysTests.firstKey.backupKey(salt: Self.header.salt).withUnsafeBytes { Data($0) }
        #expect(
            key.map { String(format: "%02x", $0) }.joined()
                == "5e7c6c22f5bc148cb282e9c37159a31d40642f29986a6c7bd2c73e14723fc7c9")

        let body = try #require(Data(base64Encoded: "lSl0Fl1TyjCVMHF0AxJdeUH5skppUVo9xP4QPmk="))
        #expect(try Self.sealed(Data("Hello, Atrium".utf8)) == [body])
        #expect(try Self.opened([body], keyring: keyring) == Data("Hello, Atrium".utf8))
    }

    @Test(
        "A full last chunk, and one with a byte after it, match an independent implementation",
        arguments: [
            (1_048_576, [1_048_592], "875c0e1c67d06730dfdd159972002d6764bf2c8c71b93abb0f96c0ff46cb39f0"),
            (1_048_577, [1_048_592, 17], "23b34f9a18e253c0f7dfcb6088c2df527fc4c0e4dd74721fc7801dec8120d179"),
        ])
    func fullChunks(length: Int, sealedLengths: [Int], digest: String) throws {
        let plaintext = Data((0..<length).map { UInt8(truncatingIfNeeded: $0) })
        let chunks = try Self.sealed(plaintext)
        #expect(chunks.map(\.count) == sealedLengths)
        #expect(try Self.sealed(plaintext, inPiecesOf: length) == chunks)
        #expect(SHA256.hash(data: Data(chunks.joined())).map { String(format: "%02x", $0) }.joined() == digest)
        #expect(try Self.opened(chunks, keyring: keyring) == plaintext)
    }

    @Test("Each backup has a salt of its own, so the same contents never look the same twice")
    func salts() throws {
        let headers = [0, 1].map { _ in BackupHeader(key: LockedKeysTests.firstKey, lockedCopy: nil) }
        #expect(headers[0].salt.count == 32)
        #expect(headers[0].salt != headers[1].salt)
        let bodies = try headers.map { header in
            var sealer = BackupSealer(header, key: LockedKeysTests.firstKey)
            return try sealer.seal(Data("Hello, Atrium".utf8)) + sealer.finish()
        }
        #expect(bodies[0] != bodies[1])
    }

    @Test("A changed, cut or longer chunk doesn't open, whichever byte changed")
    func changedChunk() throws {
        let chunk = try #require(try Self.sealed(Data("Hello, Atrium".utf8)).first)
        var changed = chunk.indices.map { index in
            var chunk = chunk
            chunk[index] ^= 0x01
            return chunk
        }
        changed += chunk.indices.map { chunk.prefix($0) } + [chunk + [0]]
        for chunk in changed {
            #expect(throws: BackupError.damaged) { try Self.opened([chunk], keyring: keyring) }
        }
    }

    @Test("Chunks open only in their own places, and the last one only as the last")
    func misplacedChunks() throws {
        let chunks = try Self.sealed(Data(count: 2 * BackupSealer.chunkLength + 5))
        #expect(chunks.count == 3)
        #expect(throws: Never.self) { try Self.opened(chunks, keyring: keyring) }
        for order in [[0], [0, 1], [1, 2], [0, 2], [1, 0, 2], [0, 0, 1, 2], [0, 1, 1, 2], [0, 1, 2, 2]] {
            #expect(throws: BackupError.damaged, "\(order)") {
                try Self.opened(order.map { chunks[$0] }, keyring: keyring)
            }
        }
    }

    @Test("A body opens only under its own header")
    func changedHeader() throws {
        let chunks = try Self.sealed(Data("Hello, Atrium".utf8))
        let date = try #require(BackupHeader.LockedCopy(text: LockedKeysTests.oneKey, madeAt: 1_798_156_800_124))
        let copy = try #require(BackupHeader.LockedCopy(text: LockedKeysTests.twoKeys, madeAt: 1_798_156_800_123))
        for lockedCopy in [date, copy, nil] {
            let header = BackupHeader(keyID: Self.header.keyID, salt: Self.header.salt, lockedCopy: lockedCopy)
            #expect(throws: BackupError.damaged) { try Self.opened(chunks, header: header, keyring: keyring) }
        }
    }

    @Test("A key that isn't the current one opens what it sealed, and a missing one is named")
    func keys() throws {
        let chunks = try Self.sealed(Data("Hello, Atrium".utf8))
        let other = ContentKey.generate()
        let rotated = Keyring(current: other, previous: [LockedKeysTests.firstKey])
        #expect(try Self.opened(chunks, keyring: rotated) == Data("Hello, Atrium".utf8))
        for keyring in [Keyring(current: other), nil] {
            #expect(throws: BackupError.missingKey(LockedKeysTests.firstID)) {
                try BackupOpener(Self.header, keyring: keyring)
            }
        }
    }

    @Test("Two keys with the same ID each open their own backups")
    func sharedKeyID() throws {
        let (first, second) = try KeyringTests.keysSharingAnID()
        let header = BackupHeader(key: first, lockedCopy: nil)
        for key in [first, second] {
            var sealer = BackupSealer(header, key: key)
            let body = try sealer.seal(Data("Hello, Atrium".utf8)) + sealer.finish()
            let keyring = Keyring(current: first, previous: [second])
            #expect(try Self.opened([body], header: header, keyring: keyring) == Data("Hello, Atrium".utf8))
        }
    }
    #endif
}
