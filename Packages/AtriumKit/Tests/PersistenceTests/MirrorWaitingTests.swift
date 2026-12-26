import Foundation
import GRDB
import Sealing
import Testing

@testable import Persistence

@Suite("Rows that wait to be opened")
struct MirrorWaitingTests {
    @Test("Without the key, rows from other devices wait, and open once it arrives, without being sealed again")
    func keyArrives() throws {
        let fixture = try MirrorFixture(withKey: false)
        let list = UUID()
        let task = UUID()
        try fixture.fromSync("sealedLists", list, sealing: ["title": .text("Groceries")])
        try fixture.fromSync(
            "sealedTasks", task,
            sealing: ["title": .text("Milk"), "isDone": .integer(1)],
            asIs: ["listID": list.lowercased]
        )
        try fixture.fromSync("sealedLists", list, sealing: ["title": .text("Food")])

        #expect(try fixture.count("lists") == 0)
        #expect(try fixture.count("tasks") == 0)
        #expect(try fixture.waitingRows() == ["sealedLists \(list.lowercased)", "sealedTasks \(task.lowercased)"])
        #expect(try fixture.openWaitingRows() == 0)

        fixture.keys.update(fixture.keyring)
        try fixture.logWrites(to: "sealedLists")
        try fixture.logWrites(to: "sealedTasks")

        #expect(try fixture.openWaitingRows() == 2)
        #expect(try fixture.values("lists", list)?["title"] == .text("Food"))
        #expect(
            try fixture.values("tasks", task) == [
                "id": .text(task.lowercased), "listID": .text(list.lowercased), "title": .text("Milk"),
                "isDone": .integer(1), "deletedAt": .null,
            ]
        )
        #expect(try fixture.waitingRows().isEmpty)
        #expect(try fixture.writes(to: "sealedLists").isEmpty)
        #expect(try fixture.writes(to: "sealedTasks").isEmpty)
    }

    @Test("A second change from another device to a row that waits is saved, and the row waits once")
    func changeWhileWaiting() throws {
        // A change to a row this device has is saved with an upsert, which takes its update path. Inside the
        // triggers that fire, SQLite would turn `INSERT OR IGNORE` into `INSERT OR ABORT`.
        let fixture = try MirrorFixture(withKey: false)
        let list = UUID()
        try fixture.fromSync("sealedLists", list, sealing: ["title": .text("Groceries"), "deletedAt": .null])

        try fixture.fromSync("sealedLists", list, sealing: ["title": .text("Food")])

        #expect(try fixture.opened("sealedLists", list)?["title"] == .text("Food"))
        #expect(try fixture.waitingRows() == ["sealedLists \(list.lowercased)"])
    }

    @Test(
        "A value that can't be opened waits, the last good copy stays, and the next good change opens it",
        arguments: Damage.allCases
    )
    func damaged(damage: Damage) throws {
        let fixture = try MirrorFixture()
        let list = UUID()
        try fixture.fromSync("sealedLists", list, sealing: ["title": .text("Groceries")])

        try fixture.fromSync("sealedLists", list, asIs: ["title": damage.titleValue(of: list, in: fixture)])

        #expect(try fixture.values("lists", list)?["title"] == .text("Groceries"))
        #expect(try fixture.waitingRows() == ["sealedLists \(list.lowercased)"])
        #expect(try fixture.openWaitingRows() == 0)
        #expect(try fixture.waitingRows() == ["sealedLists \(list.lowercased)"])

        try fixture.fromSync("sealedLists", list, sealing: ["title": .text("Food")])

        #expect(try fixture.values("lists", list)?["title"] == .text("Food"))
        #expect(try fixture.waitingRows().isEmpty)
    }

    @Test("The pass opens what it can, says how many, and leaves the rest waiting")
    func someOpen() throws {
        let fixture = try MirrorFixture(withKey: false)
        let groceries = UUID()
        let errands = UUID()
        try fixture.fromSync("sealedLists", groceries, sealing: ["title": .text("Groceries")])
        try fixture.fromSync("sealedLists", errands, asIs: ["title": "not sealed"])
        fixture.keys.update(fixture.keyring)

        #expect(try fixture.openWaitingRows() == 1)
        #expect(try fixture.waitingRows() == ["sealedLists \(errands.lowercased)"])
        #expect(try fixture.openWaitingRows() == 0)
    }

    @Test("A row erased on another device while it waits stops waiting")
    func erasedWhileWaiting() throws {
        let fixture = try MirrorFixture(withKey: false)
        let list = UUID()
        try fixture.fromSync("sealedLists", list, sealing: ["title": .text("Groceries")])

        try fixture.eraseFromSync("sealedLists", list)

        #expect(try fixture.waitingRows().isEmpty)
    }

    @Test("An edit to a row whose newer copy waits writes only what the owner changed, so both edits survive")
    func editWhileNewerCopyWaits() throws {
        let fixture = try MirrorFixture()
        let groceries = UUID()
        let errands = UUID()
        let task = UUID()
        try fixture.fromSync("sealedLists", groceries, sealing: ["title": .text("Groceries")])
        try fixture.fromSync(
            "sealedTasks", task,
            sealing: ["title": .text("Milk"), "isDone": .integer(0), "deletedAt": .null],
            asIs: ["listID": groceries.lowercased]
        )
        // Another device renames the task and moves it to a new list, which can't be opened yet, so the
        // task waits for it and this device still has the old copy.
        try fixture.fromSync("sealedLists", errands, asIs: ["title": "not sealed"])
        try fixture.fromSync(
            "sealedTasks", task, sealing: ["title": .text("Oat milk")], asIs: ["listID": errands.lowercased]
        )
        #expect(try fixture.values("tasks", task)?["title"] == .text("Milk"))
        #expect(try fixture.waitingRows() == ["sealedLists \(errands.lowercased)", "sealedTasks \(task.lowercased)"])

        // Meanwhile the owner ticks the task off here.
        try fixture.edit(#"UPDATE "tasks" SET "isDone" = 1 WHERE "id" = ?"#, [task.lowercased])

        let bothEdits: [String: PlainValue] = [
            "id": .text(task.lowercased), "listID": .text(errands.lowercased), "title": .text("Oat milk"),
            "isDone": .integer(1), "deletedAt": .null,
        ]
        #expect(try fixture.opened("sealedTasks", task) == bothEdits)

        // The list opens, and then so does the task.
        try fixture.fromSync("sealedLists", errands, sealing: ["title": .text("Errands")])
        #expect(try fixture.openWaitingRows() == 1)
        #expect(try fixture.values("tasks", task) == bothEdits)
        #expect(try fixture.waitingRows().isEmpty)
    }
}

/// The ways a sealed value can fail to open.
enum Damage: CaseIterable, Sendable {
    case notSealed
    case empty
    case tampered
    case sealedWithAnotherKey
    case sealedForAnotherRow
    case sealedForAnotherColumn
    case sealedForAnotherTable
    case sealedByANewerAtrium

    /// A `sealedLists.title` value for the row `id` that's damaged this way.
    func titleValue(of id: UUID, in fixture: MirrorFixture) throws -> String {
        let good = try fixture.sealed(.text("Food"), "sealedLists", "title", id)
        switch self {
        case .notSealed:
            return "Food"
        case .empty:
            return ""
        case .tampered:
            // A character in the middle of the ciphertext, changed.
            var characters = Array(good)
            let middle = characters.count - 20
            characters[middle] = characters[middle] == "A" ? "B" : "A"
            return String(characters)
        case .sealedWithAnotherKey:
            return try Keyring(current: .generate())
                .seal(.text("Food"), at: FieldAddress(table: "sealedLists", column: "title", row: id))
        case .sealedForAnotherRow:
            return try fixture.sealed(.text("Food"), "sealedLists", "title", UUID())
        case .sealedForAnotherColumn:
            return try fixture.sealed(.text("Food"), "sealedLists", "body", id)
        case .sealedForAnotherTable:
            return try fixture.sealed(.text("Food"), "sealedTasks", "title", id)
        case .sealedByANewerAtrium:
            return "hq2" + good.dropFirst(3)
        }
    }
}
