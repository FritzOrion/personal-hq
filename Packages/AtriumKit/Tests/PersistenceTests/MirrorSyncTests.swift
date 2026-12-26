import Foundation
import GRDB
import Sealing
import Testing

@testable import Persistence

@Suite("Opening changes from other devices")
struct MirrorSyncTests {
    let fixture: MirrorFixture
    /// A list another device made.
    let list = UUID()

    init() throws {
        fixture = try MirrorFixture()
        try fixture.fromSync("sealedLists", list, sealing: ["title": .text("Groceries")])
    }

    @Test("A new row opens, with every kind of value, and nothing is sealed again or sent back")
    func insert() throws {
        let note = UUID()
        let values: [String: PlainValue] = [
            "title": .text("Hello"), "body": .null, "isPinned": .integer(1), "score": .real(2.5),
            "thumbnail": .blob(Data([0, 0xFF])), "color": .text("red"), "extra": .text("anything"),
        ]
        try fixture.logWrites(to: "sealedNotes")

        try fixture.fromSync("sealedNotes", note, sealing: values, asIs: ["listID": list.lowercased])

        var expected = values
        expected["id"] = .text(note.lowercased)
        expected["listID"] = .text(list.lowercased)
        expected["deletedAt"] = .null
        #expect(try fixture.values("notes", note) == expected)
        #expect(try fixture.values("lists", list)?["title"] == .text("Groceries"))
        #expect(try fixture.writes(to: "sealedNotes") == ["INSERT while syncing"])
        #expect(try fixture.waitingRows().isEmpty)
    }

    @Test(
        "A column of type ANY takes every kind of value, as it is",
        arguments: [PlainValue.null, .integer(7), .real(0.5), .text("7"), .blob(Data([7]))]
    )
    func anyColumn(value: PlainValue) throws {
        let note = UUID()
        try fixture.fromSync("sealedNotes", note, sealing: ["extra": value])
        #expect(try fixture.values("notes", note)?["extra"] == value)
    }

    @Test("A change opens into the plaintext copy, and nothing is sent back")
    func update() throws {
        try fixture.logWrites(to: "sealedLists")
        try fixture.fromSync("sealedLists", list, sealing: ["title": .text("Food")])
        #expect(try fixture.values("lists", list)?["title"] == .text("Food"))
        #expect(try fixture.writes(to: "sealedLists") == ["UPDATE while syncing"])
    }

    @Test("A row erased on another device is erased here")
    func erase() throws {
        try fixture.eraseFromSync("sealedLists", list)
        #expect(try fixture.count("lists") == 0)
    }

    @Test("A value missing from a row, such as one saved before its column existed, takes the column's default")
    func missingValues() throws {
        let note = UUID()
        try fixture.fromSync("sealedNotes", note, sealing: ["body": .text("Hello")])
        #expect(
            try fixture.values("notes", note) == [
                "id": .text(note.lowercased), "listID": .null, "title": .text(""), "body": .text("Hello"),
                "isPinned": .integer(0), "score": .null, "thumbnail": .null, "color": .text("blue"), "extra": .null,
                "deletedAt": .null,
            ]
        )
    }

    @Test("A sealed NULL opens as NULL, even in a column whose default is something else")
    func sealedNull() throws {
        let note = UUID()
        try fixture.fromSync("sealedNotes", note, sealing: ["color": .null])
        #expect(try fixture.values("notes", note)?["color"] == .null)
    }

    @Test("A whole number opens into a REAL column as a real number")
    func integerIntoReal() throws {
        let note = UUID()
        try fixture.fromSync("sealedNotes", note, sealing: ["score": .integer(3)])
        #expect(try fixture.values("notes", note)?["score"] == .real(3))
    }

    @Test(
        "A value its column doesn't take waits instead of failing the sync, and the last good copy stays",
        arguments: [
            ("text in an INTEGER column", "isPinned", PlainValue.text("yes")),
            ("a number in a TEXT column", "body", .integer(1)),
            ("a blob in a TEXT column", "body", .blob(Data([1]))),
            ("text in a REAL column", "score", .text("high")),
            ("a real number in an INTEGER column", "isPinned", .real(1)),
            ("NULL in a NOT NULL column", "title", .null),
        ]
    )
    func wrongKind(label: String, column: String, value: PlainValue) throws {
        let note = UUID()
        try fixture.fromSync("sealedNotes", note, sealing: ["title": .text("Hello"), "body": .text("Hi")])
        let lastGoodCopy = try #require(try fixture.values("notes", note))

        try fixture.fromSync("sealedNotes", note, sealing: [column: value])

        #expect(try fixture.values("notes", note) == lastGoodCopy)
        #expect(try fixture.waitingRows() == ["sealedNotes \(note.lowercased)"])
    }
}
