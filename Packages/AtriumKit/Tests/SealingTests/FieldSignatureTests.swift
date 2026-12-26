import Foundation
import Testing

@testable import Sealing

@Suite("Signatures of synced changes")
struct FieldSignatureTests {
    // MARK: - Reading the text

    static let code = Data((0xE0...0xFF).map { UInt8($0) })
    static let encodedCode = code.base64EncodedString()

    @Test("The text gives the key ID and the code, and reads back exactly")
    func parse() throws {
        let text = "as1.9170e41f.\(Self.encodedCode)"
        let signature = try #require(FieldSignature(parsing: text))
        #expect(signature.keyID.rawValue == "9170e41f")
        #expect(signature.code == Self.code)
        #expect(signature.text == text)
    }

    static let malformed: [String] = [
        "",
        "as1",
        "as1..",
        "as1.9170e41f",
        "as1.9170e41f.",
        "as1..\(encodedCode)",
        "9170e41f.\(encodedCode)",
        "as1.9170E41F.\(encodedCode)",
        "as1.9170e41.\(encodedCode)",
        "as1.9170e41f.\(encodedCode).extra",
        " as1.9170e41f.\(encodedCode)",
        "as1.9170e41f.\(encodedCode)\n",
        "AS1.9170e41f.\(encodedCode)",
        "as01.9170e41f.\(encodedCode)",
        "as0.9170e41f.\(encodedCode)",
        "as.9170e41f.\(encodedCode)",
        "as2x.9170e41f.\(encodedCode)",
        // A sealed value isn't a signature.
        "hq1.9170e41f.\(encodedCode)",
        // A code that's a byte too short or too long.
        "as1.9170e41f.\(code.dropLast().base64EncodedString())",
        "as1.9170e41f.\((code + [0]).base64EncodedString())",
        // Base64 without its "=" padding, with the URL-safe alphabet, or with stray bits after the last byte.
        "as1.9170e41f.\(encodedCode.dropLast())",
        "as1.9170e41f.\(encodedCode.replacingOccurrences(of: "/", with: "_"))",
        "as1.9170e41f.\(Data(count: 32).base64EncodedString().dropLast(2))B=",
    ]

    @Test("Anything else is rejected", arguments: malformed)
    func rejects(text: String) {
        #expect(FieldSignature(parsing: text) == nil)
        #expect(!FieldSignature.isNewer(text))
    }

    static let newer = ["as2.9170e41f.\(encodedCode)", "as2", "as10.a.b.c"]

    @Test("A signature from a newer Atrium is told apart", arguments: newer)
    func newerVersion(text: String) {
        #expect(FieldSignature(parsing: text) == nil)
        #expect(FieldSignature.isNewer(text))
    }

    // MARK: - What it covers

    static let row = UUID(uuidString: "6F9619FF-8B86-D011-B42D-00C04FC964FF")!
    static let time = EditTime(parsing: "1798156800123-000000-0123456789abcdef")!

    static func edit(
        table: String = "sealedNotes", column: String = "title", row: UUID = row, time: EditTime = time, value: String?
    ) throws -> SignedChange {
        SignedChange(editOf: try FieldAddress(table: table, column: column, row: row), time: time, value: value)
    }

    static func erase(
        table: String = "sealedNotes", row: UUID = row, time: EditTime = time, seen: String
    ) throws -> SignedChange {
        try SignedChange(eraseOf: row, in: table, time: time, seen: seen)
    }

    @Test("An erase needs a plain table name", arguments: ["", "my notes", "notes\u{0}", "café"])
    func eraseTable(name: String) {
        #expect(throws: SealingError.invalidName(name)) { try Self.erase(table: name, seen: "{}") }
    }

    #if canImport(CryptoKit)
    // MARK: - Signing and checking

    let keyring = Keyring(current: .generate())

    /// From `scripts/sealing-reference.py`, written from docs/privacy/encryption-format.md. They use
    /// `KeyringTests.referenceKey`, the row 6f9619ff-8b86-d011-b42d-00c04fc964ff and the time
    /// 1798156800123-000000-0123456789abcdef. An empty column is an erase.
    static let knownAnswers: [(column: String, value: String?, signature: String)] = [
        ("title", KeyringTests.knownAnswers[0].1, "as1.9170e41f.eiXiMUWbMITHbKLlA4WR/etoZiL2VX6CNxCTZ5jSeRs="),
        ("title", nil, "as1.9170e41f.S7MHVb7dNgREqIfaxIeJPFLuyLS4/qnOrMiCd+xpBpA="),
        ("title", "", "as1.9170e41f.MI+zhmmFnwiBmWp3VorTjuxzGDb0nYsuS8AlmBHMt+4="),
        (
            "title", "\"Café ☕\" n'est pas {\"sealed\"}",
            "as1.9170e41f.Vw9gVBNjzKMN3eejdZk+Vo7bpK0f8dPslDtGCBULMho="
        ),
        (
            "folderID", "0f8fad5b-d9cb-469f-a165-70867728950e",
            "as1.9170e41f.aEuAmhknk6AHYNQeWGI28YxOI902Y3DCjyw/TF8pegE="
        ),
        (
            "", #"{"title":"1798156800122-000005-ffffffffffffffff","body":""}"#,
            "as1.9170e41f.WPcL2IHKYeqnXl1QiDGkzxqx1cFjbS2AKdqJSjXHUbk="
        ),
    ]

    @Test("Signatures match an independent implementation", arguments: knownAnswers)
    func knownAnswer(column: String, value: String?, signature: String) throws {
        let keyring = Keyring(current: try ContentKey(rawRepresentation: KeyringTests.referenceKey))
        let change =
            if column.isEmpty, let value { try Self.erase(seen: value) } else {
                try Self.edit(column: column, value: value)
            }
        #expect(keyring.sign(change) == signature)
        #expect(keyring.check(signature, of: change) == .signedByOwner)
    }

    /// The same moment with another millisecond, another counter and other random digits.
    static let otherTimes = [
        "1798156800124-000000-0123456789abcdef", "1798156800123-000001-0123456789abcdef",
        "1798156800123-000000-0123456789abcdee",
    ].map { EditTime(parsing: $0)! }

    @Test("Changing any part of a signed edit is noticed")
    func changedEdit() throws {
        let signature = keyring.sign(try Self.edit(value: "hq1.a"))
        var changed = [
            "table": try Self.edit(table: "sealedTasks", value: "hq1.a"),
            "column": try Self.edit(column: "body", value: "hq1.a"),
            "row": try Self.edit(row: UUID(), value: "hq1.a"),
            "value": try Self.edit(value: "hq1.b"),
            "no value": try Self.edit(value: nil),
            "an erase": try Self.erase(seen: "hq1.a"),
        ]
        for time in Self.otherTimes { changed[time.text] = try Self.edit(time: time, value: "hq1.a") }
        for (part, change) in changed {
            #expect(keyring.check(signature, of: change) == .notSignedByOwner, "\(part)")
        }
    }

    @Test("Changing any part of a signed erase is noticed")
    func changedErase() throws {
        let signature = keyring.sign(try Self.erase(seen: #"{"title":""}"#))
        var changed = [
            "table": try Self.erase(table: "sealedTasks", seen: #"{"title":""}"#),
            "row": try Self.erase(row: UUID(), seen: #"{"title":""}"#),
            "seen": try Self.erase(seen: #"{"title":"","body":""}"#),
            "an edit": try Self.edit(value: #"{"title":""}"#),
        ]
        for time in Self.otherTimes { changed[time.text] = try Self.erase(time: time, seen: #"{"title":""}"#) }
        for (part, change) in changed {
            #expect(keyring.check(signature, of: change) == .notSignedByOwner, "\(part)")
        }
    }

    @Test("NULL isn't any text", arguments: ["", "n", "v", "null"])
    func null(text: String) throws {
        let (null, value) = (try Self.edit(value: nil), try Self.edit(value: text))
        #expect(keyring.check(keyring.sign(null), of: value) == .notSignedByOwner)
        #expect(keyring.check(keyring.sign(value), of: null) == .notSignedByOwner)
    }

    @Test("A changed signature is noticed, whichever byte changed")
    func changedSignature() throws {
        let change = try Self.edit(value: "hq1.a")
        let signature = try #require(FieldSignature(parsing: keyring.sign(change)))
        for index in signature.code.indices {
            var code = signature.code
            code[index] ^= 0x01
            let changed = FieldSignature(keyID: signature.keyID, code: code).text
            #expect(keyring.check(changed, of: change) == .notSignedByOwner, "byte \(index)")
        }
    }

    @Test("Text that isn't a signature isn't the owner's", arguments: malformed)
    func malformedSignature(text: String) throws {
        #expect(keyring.check(text, of: try Self.edit(value: "hq1.a")) == .notSignedByOwner)
    }

    @Test("A signature from a newer Atrium waits for an update", arguments: newer)
    func newerSignature(text: String) throws {
        #expect(keyring.check(text, of: try Self.edit(value: "hq1.a")) == .cannotTellYet)
    }

    @Test("A signature waits for its key, and is checked once the key arrives")
    func missingKey() throws {
        let other = ContentKey.generate()
        let change = try Self.edit(value: "hq1.a")
        let signature = Keyring(current: other).sign(change)
        #expect(keyring.check(signature, of: change) == .cannotTellYet)
        #expect(Keyring(current: keyring.current, previous: [other]).check(signature, of: change) == .signedByOwner)
    }

    @Test("After a new key, older signatures still count and new ones use the new key")
    func newKey() throws {
        let change = try Self.edit(value: "hq1.a")
        let rotated = Keyring(current: .generate(), previous: [keyring.current])
        #expect(rotated.check(keyring.sign(change), of: change) == .signedByOwner)
        #expect(rotated.sign(change).hasPrefix("as1.\(rotated.current.id)."))
        #expect(rotated.check(rotated.sign(change), of: change) == .signedByOwner)
    }

    @Test("A signature relabeled with another key's ID isn't the owner's")
    func relabeled() throws {
        let other = ContentKey.generate()
        let change = try Self.edit(value: "hq1.a")
        let signature = try #require(FieldSignature(parsing: keyring.sign(change)))
        let relabeled = FieldSignature(keyID: other.id, code: signature.code).text
        let both = Keyring(current: keyring.current, previous: [other])
        #expect(both.check(relabeled, of: change) == .notSignedByOwner)
    }

    @Test("Two keys with the same ID each check their own signatures")
    func sharedKeyID() throws {
        let (first, second) = try KeyringTests.keysSharingAnID()
        let change = try Self.edit(value: "hq1.a")
        let both = Keyring(current: first, previous: [second])
        #expect(both.check(Keyring(current: first).sign(change), of: change) == .signedByOwner)
        #expect(both.check(Keyring(current: second).sign(change), of: change) == .signedByOwner)
        #expect(
            Keyring(current: first).check(Keyring(current: second).sign(change), of: change) == .notSignedByOwner)
    }
    #endif
}
