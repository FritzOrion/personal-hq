// CryptoKit exists only on Apple platforms, so these tests run on the Mac and not in Docker.
#if canImport(CryptoKit)
import CryptoKit
import Foundation
import Testing

@testable import Sealing

@Suite("Sealing and opening with keys")
struct KeyringTests {
    let keyring = Keyring(current: .generate())
    let address: FieldAddress

    init() throws {
        address = try FieldAddress(table: "sealedNotes", column: "title", row: UUID())
    }

    @Test("Every kind of value opens as exactly what was sealed", arguments: PlaintextCodingTests.values)
    func roundTrip(value: PlainValue) throws {
        let sealed = try keyring.seal(value, at: address)
        #expect(sealed.hasPrefix("hq1.\(keyring.current.id)."))
        #expect(try keyring.open(sealed, at: address) == value)
    }

    @Test("Sealing the same value twice gives different text, and both open")
    func freshNonces() throws {
        let first = try keyring.seal(.text("Same"), at: address)
        let second = try keyring.seal(.text("Same"), at: address)
        #expect(first != second)
        #expect(try keyring.open(first, at: address) == .text("Same"))
        #expect(try keyring.open(second, at: address) == .text("Same"))
    }

    @Test("A value opens only in the field it was sealed for")
    func boundToItsField() throws {
        let sealed = try keyring.seal(.text("Private"), at: address)
        let elsewhere = [
            try FieldAddress(table: "sealedNotes", column: "body", row: address.row),
            try FieldAddress(table: "sealedNotes", column: "title", row: UUID()),
            try FieldAddress(table: "sealedTasks", column: "title", row: address.row),
        ]
        for other in elsewhere {
            #expect(throws: SealingError.authenticationFailed) { try keyring.open(sealed, at: other) }
        }
    }

    @Test("A changed value doesn't open, whichever byte changed")
    func tampering() throws {
        let envelope = try Envelope(parsing: keyring.seal(.text("Private"), at: address))
        for index in envelope.box.indices {
            var box = envelope.box
            box[index] ^= 0x01
            let changed = Envelope(keyID: envelope.keyID, box: box).text
            #expect(throws: SealingError.authenticationFailed, "byte \(index)") {
                try keyring.open(changed, at: address)
            }
        }
    }

    @Test("A value relabeled with another key's ID doesn't open")
    func relabeled() throws {
        let other = ContentKey.generate()
        let both = Keyring(current: keyring.current, previous: [other])
        let envelope = try Envelope(parsing: keyring.seal(.text("Private"), at: address))
        let relabeled = Envelope(keyID: other.id, box: envelope.box).text
        #expect(throws: SealingError.authenticationFailed) { try both.open(relabeled, at: address) }
    }

    @Test("A value sealed with a key this device doesn't have waits for that key")
    func missingKey() throws {
        let other = Keyring(current: .generate())
        let sealed = try other.seal(.text("Private"), at: address)
        #expect(throws: SealingError.missingKey(other.current.id)) { try keyring.open(sealed, at: address) }
    }

    @Test("After a new key, older values still open and new values use the new key")
    func newKey() throws {
        let before = try keyring.seal(.text("Before"), at: address)
        let rotated = Keyring(current: .generate(), previous: [keyring.current])
        let after = try rotated.seal(.text("After"), at: address)
        #expect(after.hasPrefix("hq1.\(rotated.current.id)."))
        #expect(try rotated.open(before, at: address) == .text("Before"))
        #expect(try rotated.open(after, at: address) == .text("After"))
        #expect(throws: SealingError.missingKey(rotated.current.id)) { try keyring.open(after, at: address) }
    }

    @Test("Short texts, NULL and numbers don't show their size")
    func sizesHidden() throws {
        let short = try (0...62).map { try keyring.seal(.text(String(repeating: "a", count: $0)), at: address).count }
        #expect(Set(short).count == 1)
        #expect(try keyring.seal(.null, at: address).count == short[0])
        let numbers: [PlainValue] = [
            .integer(.min), .integer(0), .integer(42), .integer(.max), .real(3.25), .real(.nan),
        ]
        #expect(try Set(numbers.map { try keyring.seal($0, at: address).count }).count == 1)
    }

    @Test("The largest value seals and opens")
    func largest() throws {
        let blob = Data((0..<(SealedFormat.maximumPlaintextLength - 2)).map { UInt8(truncatingIfNeeded: $0) })
        let sealed = try keyring.seal(.blob(blob), at: address)
        #expect(try keyring.open(sealed, at: address) == .blob(blob))
    }

    @Test("A value that opens but holds invalid contents is reported")
    func invalidContents() throws {
        let key = keyring.current
        let additionalData = SealedFormat.additionalData(keyID: key.id, address: address)
        let box = try AES.GCM.seal(Data([0x07]), using: key.valueKey, authenticating: additionalData)
        let sealed = Envelope(keyID: key.id, box: try #require(box.combined)).text
        #expect(throws: SealingError.invalidPlaintext) { try keyring.open(sealed, at: address) }
    }

    @Test("A value from a newer Atrium says so")
    func newerVersion() {
        #expect(throws: SealingError.unsupportedVersion("hq2")) { try keyring.open("hq2.0123abcd.AAAA", at: address) }
    }

    @Test("A key must be 256 bits", arguments: [0, 16, 31, 33, 64])
    func keyLength(byteCount: Int) {
        #expect(throws: SealingError.invalidKey) { try ContentKey(rawRepresentation: Data(count: byteCount)) }
    }

    @Test("The key ID comes from the key")
    func keyIDs() throws {
        #expect(try ContentKey(rawRepresentation: Self.referenceKey).id.rawValue == "9170e41f")
        #expect(try ContentKey(rawRepresentation: Data(repeating: 1, count: 32)).id.rawValue != "9170e41f")
    }

    // MARK: - Against an independent implementation

    /// The content key the known answers use: the bytes 0x00 to 0x1f.
    static let referenceKey = Data((0..<32).map { UInt8($0) })

    /// From an independent implementation of `docs/privacy/encryption-format.md`,
    /// `scripts/sealing-reference.py`, in Python with pyca/cryptography. They all use `referenceKey`, the
    /// nonce 0xa0 to 0xab, and the field `referenceAddress()`. A fixed nonce makes them repeatable; Atrium never
    /// reuses one.
    static let knownAnswers: [(PlainValue, String)] = [
        (
            .text("Hello, HQ"),
            "hq1.9170e41f.oKGio6SlpqeoqaqrHr7tqHW5BIzdsdSuEifo7XzB2gSO7/UnDttz7ba8Du7CSaEUIwxv9iyPtINScLrQWHF"
                + "eYzMEjmGMXOPFHsNHDxflUov7NN5sswn1SXVuDmk="
        ),
        (
            .text(""),
            "hq1.9170e41f.oKGio6SlpqeoqaqrHnaIxBnWKKyV4FSuEifo7XzB2gSO7/UnDttz7ba8Du7CSaEUIwxv9iyPtINScLrQWHF"
                + "eYzMEjmGMXOPFHsNHD2u0dONI599Zx7296/yVMnQ="
        ),
        (
            .text("Café ☕"),
            "hq1.9170e41f.oKGio6SlpqeoqaqrHrXpotp/CE4NddSuEifo7XzB2gSO7/UnDttz7ba8Du7CSaEUIwxv9iyPtINScLrQWHF"
                + "eYzMEjmGMXOPFHsNHD9SgH4spqOXkqOEHoz8M5Mg="
        ),
        (
            .text(String(repeating: "x", count: 62)),
            "hq1.9170e41f.oKGio6SlpqeoqaqrHo7wvGGuUNTtmCzWal+QlQS5onz2l41fdqMLlc7Edpa6MdlsW3QXjlT3zPsqCMKoIAk"
                + "mG0t89hn0JJu9Zrs/j6rICN8w/DEXHbyPbOyGlWI="
        ),
        (
            .text(String(repeating: "x", count: 63)),
            "hq1.9170e41f.oKGio6SlpqeoqaqrHo7wvGGuUNTtmCzWal+QlQS5onz2l41fdqMLlc7Edpa6MdlsW3QXjlT3zPsqCMKoIAk"
                + "mG0t89hn0JJu9Zrs/d8qzydBr7rjmsqCkxyZa+DkGiRpVHV9zww=="
        ),
        (
            .text(String(repeating: "y", count: 300)),
            "hq1.9170e41f.oKGio6SlpqeoqaqrHo/xvWCvUdXsmS3Xa16RlAW4o333loxed6IKlM/Fd5e7MNhtWnUWj1X2zforCcOpIQg"
                + "nGkp99xj1JZq8Z7o+djPKsKkSl8Gf+xMZMvFHMe2sqh0WnQPRWodQAl4JTythkA9ry+K0r3bfX1lDwLUn3mffRHp4jnRgMw5"
                + "x4v6Jmtw7nJvzZojCxoanaP1E+plqVH53N8dvawbb/+WKkB++1/W+bW0QOhRlKEfw1pSZMt4X0sFZiG8M8BinYmbj1CKfUaw"
                + "pGvN8IBO4kL35i9sZuKlwI3jSh78UvQP6hW7utw9lOMh8VAKeD52vHCG2vOse1tPkD0966dAJ1URzB+OO74PEsPYg8P8Ngqp"
                + "im7/JpmSBzNuKmDiWUQ8g1sGp5CVtM8OhFRh7bI5KSxecxSJompv9ugfB4Z9p4a3DOCXAh1A="
        ),
        (.integer(42), "hq1.9170e41f.oKGio6SlpqeoqaqrHPaIxBnWKKy/GBMnXRoqbrApOE6AOk4P4g=="),
        (.integer(-1), "hq1.9170e41f.oKGio6SlpqeoqaqrHAl3O+Yp11Nq1xtMNYaboLFHLVp/BXKVZw=="),
        (.integer(.min), "hq1.9170e41f.oKGio6SlpqeoqaqrHHaIxBnWKKyVcr+yeVxzuyzzmQyInAGlGQ=="),
        (.real(3.25), "hq1.9170e41f.oKGio6SlpqeoqaqrH7aCxBnWKKyVzSzeim9YEy4/seMVoJ751A=="),
        (.real(-0.0), "hq1.9170e41f.oKGio6SlpqeoqaqrH3aIxBnWKKyVR7q/9+7W6DchWQ3GADTgJA=="),
        (
            .null,
            "hq1.9170e41f.oKGio6SlpqeoqaqrHXaIxBnWKKyV4FSuEifo7XzB2gSO7/UnDttz7ba8Du7CSaEUIwxv9iyPtINScLrQWHF"
                + "eYzMEjmGMXOPFHsNHD/mnLua7HtmI9J5VdatWV8A="
        ),
        (
            .blob(Data([0x00, 0x80, 0x00])),
            "hq1.9170e41f.oKGio6SlpqeoqaqrGfYIxJnWKKyV4FSuEifo7XzB2gSO7/UnDttz7ba8Du7CSaEUIwxv9iyPtINScLrQWHF"
                + "eYzMEjmGMXOPFHsNHD9zztqWv2vu6tGIwQzK40bA="
        ),
        (
            .blob(Data()),
            "hq1.9170e41f.oKGio6SlpqeoqaqrGXaIxBnWKKyV4FSuEifo7XzB2gSO7/UnDttz7ba8Du7CSaEUIwxv9iyPtINScLrQWHF"
                + "eYzMEjmGMXOPFHsNHD0Jj9uv+QtC0sOTLXWGtJY4="
        ),
    ]

    static func referenceAddress() throws -> FieldAddress {
        try FieldAddress(
            table: "sealedNotes", column: "title",
            row: #require(UUID(uuidString: "6f9619ff-8b86-d011-b42d-00c04fc964ff")))
    }

    @Test("Sealed values match an independent implementation", arguments: knownAnswers)
    func knownAnswer(value: PlainValue, sealed: String) throws {
        let keyring = Keyring(current: try ContentKey(rawRepresentation: Self.referenceKey))
        let nonce = try AES.GCM.Nonce(data: Data((0xA0...0xAB).map { UInt8($0) }))
        let address = try Self.referenceAddress()
        #expect(try keyring.seal(value, at: address, nonce: nonce) == sealed)
        let opened = try keyring.open(sealed, at: address)
        #expect(opened == value)
        if case .real(let real) = value, case .real(let openedReal) = opened {
            #expect(openedReal.bitPattern == real.bitPattern)
        }
    }

    /// Two keys with one ID. The reference implementation (scripts/sealing-reference.py) found them after trying
    /// 92,048 keys.
    static func keysSharingAnID() throws -> (ContentKey, ContentKey) {
        (
            try ContentKey(
                rawRepresentation: hexBytes("9c7da3e23f74279a142887b1692650ff080c81fca207a16b54eeff74bb175ef6")),
            try ContentKey(
                rawRepresentation: hexBytes("135c8a15434c0bb885e298c749200662d7137342932a9172ea05248a29c6caaa"))
        )
    }

    @Test("Two keys with the same ID each open their own values")
    func sharedKeyID() throws {
        let (first, second) = try Self.keysSharingAnID()
        #expect(first.id == second.id)
        #expect(first.id.rawValue == "4e998a6c")

        let both = Keyring(current: first, previous: [second])
        let fromFirst = try Keyring(current: first).seal(.text("First"), at: address)
        let fromSecond = try Keyring(current: second).seal(.text("Second"), at: address)
        #expect(try both.open(fromFirst, at: address) == .text("First"))
        #expect(try both.open(fromSecond, at: address) == .text("Second"))
        #expect(throws: SealingError.authenticationFailed) { try Keyring(current: first).open(fromSecond, at: address) }

        let sealedByReference =
            "hq1.4e998a6c.oKGio6Slpqeoqaqr3jtMFyLRX+p/DzAl1kOeNFjyERCn6///h87kV3audZELyKhg8TG0oW1X04houw8AcLm"
            + "FPUMlCE1fi6lcEuCGuv6v68OToxpadCXDsCkLHGY="
        #expect(try both.open(sealedByReference, at: Self.referenceAddress()) == .text("From the other key"))
    }
}

private func hexBytes(_ hex: String) -> Data {
    let digits = Array(hex.utf8)
    return Data(
        stride(from: 0, to: digits.count, by: 2).map {
            UInt8(String(decoding: digits[$0...$0 + 1], as: UTF8.self), radix: 16)!
        })
}
#endif
