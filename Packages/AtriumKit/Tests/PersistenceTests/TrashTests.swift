import Foundation
import GRDB
import SQLiteData
import Sealing
import Testing

@testable import Persistence

@Suite("The trash")
struct TrashTests {
    let fixture: MirrorFixture
    let groceries = SyncedItem("lists", UUID())
    let errands = SyncedItem("lists", UUID())
    /// A task in `groceries`, and a photo of it.
    let milk = SyncedItem("tasks", UUID())
    let carton = SyncedItem("photos", UUID())
    /// Another task in `groceries`.
    let bread = SyncedItem("tasks", UUID())
    /// A note that refers to `groceries`, but isn't in it.
    let recipe = SyncedItem("notes", UUID())

    init() throws {
        fixture = try MirrorFixture()
        try add(groceries, ["title": "Groceries"])
        try add(errands, ["title": "Errands"])
        try add(milk, ["listID": groceries.id.lowercased, "title": "Milk"])
        try add(carton, ["taskID": milk.id.lowercased])
        try add(bread, ["listID": groceries.id.lowercased, "title": "Bread"])
        try add(recipe, ["listID": groceries.id.lowercased])
    }

    // MARK: - Moving to the trash and putting back

    @Test("An item in the trash is hidden until it's put back")
    func item() throws {
        try fixture.moveToTrash(bread)
        #expect(try trash() == [bread])
        #expect(try visible() == [groceries, errands, milk, carton, recipe])

        try fixture.putBack(bread)
        #expect(try trash().isEmpty)
        #expect(try visible() == [groceries, errands, milk, carton, bread, recipe])
        #expect(try fixture.values("tasks", bread.id)?["listID"] == .text(groceries.id.lowercased))
    }

    @Test("A list takes everything in it to the trash and back, two levels down, and nothing in it is written")
    func list() throws {
        let inside = ["tasks", "sealedTasks", "photos", "sealedPhotos"]
        for table in inside { try fixture.logWrites(to: table) }

        try fixture.moveToTrash(groceries)
        #expect(try trash() == [groceries])
        #expect(try visible() == [errands, recipe])

        try fixture.putBack(groceries)
        #expect(try visible() == [groceries, errands, milk, carton, bread, recipe])
        for table in inside { #expect(try fixture.writes(to: table).isEmpty, "\(table)") }
    }

    @Test("An item that belongs to two others is hidden with either")
    func twoParents() throws {
        try fixture.edit(#"UPDATE "photos" SET "noteID" = ?"#, [recipe.id.lowercased])

        try fixture.moveToTrash(recipe)
        #expect(try visible() == [groceries, errands, milk, bread])
        try fixture.moveToTrash(milk)
        try fixture.putBack(recipe)
        #expect(try visible() == [groceries, errands, bread, recipe])
        try fixture.putBack(milk)
        #expect(try visible().contains(carton))
    }

    @Test("Moving an item to the trash and putting it back are the owner's edits, to that one field")
    func sealsTheDate() throws {
        let before = try #require(try fixture.values("sealedTasks", milk.id))
        try fixture.logWrites(to: "sealedTasks")

        try fixture.moveToTrash(milk)

        let after = try #require(try fixture.values("sealedTasks", milk.id))
        #expect(Set(after.keys.filter { after[$0] != before[$0] }) == ["deletedAt"])
        #expect(try fixture.opened("sealedTasks", milk.id) == fixture.values("tasks", milk.id))
        #expect(try fixture.opened("sealedTasks", milk.id)?["deletedAt"] != .null)

        try fixture.putBack(milk)

        #expect(try fixture.opened("sealedTasks", milk.id)?["deletedAt"] == .null)
        #expect(try fixture.writes(to: "sealedTasks") == ["UPDATE", "UPDATE"])
    }

    @Test("An item keeps the date it first went to the trash, and a module reads that date back")
    func date() throws {
        let moved = Date(timeIntervalSince1970: 1_800_000_000.25)
        try fixture.moveToTrash(milk, at: moved)
        try fixture.moveToTrash(milk, at: moved.addingTimeInterval(60))

        let task = try fixture.database.read { db in
            try TaskRow.where { $0.deletedAt.eq(moved) }.fetchOne(db)
        }
        #expect(task?.id == milk.id)
        #expect(task?.deletedAt == moved)
        #expect(try fixture.database.read { try TaskRow.find(bread.id).fetchOne($0) }?.deletedAt == nil)
    }

    @Test("A list that another device moves to the trash is hidden here, with what's in it, until it's put back")
    func fromAnotherDevice() throws {
        try fixture.fromSync("sealedLists", groceries.id, sealing: ["deletedAt": .text("2026-12-25 10:00:00.000")])
        #expect(try trash() == [groceries])
        #expect(try visible() == [errands, recipe])

        try fixture.fromSync("sealedLists", groceries.id, sealing: ["deletedAt": .null])
        #expect(try visible() == [groceries, errands, milk, carton, bread, recipe])
    }

    @Test("An item trashed on its own stays in the trash, whatever happens to its list")
    func trashedOnItsOwn() throws {
        try fixture.moveToTrash(milk)
        try fixture.moveToTrash(groceries)
        #expect(try trash() == [milk, groceries])

        try fixture.putBack(groceries)
        #expect(try trash() == [milk])
        #expect(try visible() == [groceries, errands, bread, recipe])

        try fixture.moveToTrash(groceries)
        #expect(try fixture.erase(groceries) == [groceries, bread])
        #expect(try trash() == [milk])

        // Its list is gone, so it comes back in none, with its photo.
        try fixture.putBack(milk)
        #expect(try visible() == [errands, milk, carton, recipe])
        #expect(try fixture.values("tasks", milk.id)?["listID"] == .null)
    }

    @Test("An item put back from a list that's still in the trash leaves the list", arguments: [true, false])
    func leavesHiddenList(trashedOnItsOwn: Bool) throws {
        if trashedOnItsOwn { try fixture.moveToTrash(milk) }
        try fixture.moveToTrash(groceries)

        try fixture.putBack(milk)

        #expect(try visible() == [errands, milk, carton, recipe])
        #expect(try trash() == [groceries])
        #expect(try fixture.opened("sealedTasks", milk.id)?["listID"] == .null)
        try fixture.putBack(groceries)
        #expect(try fixture.values("tasks", milk.id)?["listID"] == .null)
        #expect(try fixture.values("tasks", bread.id)?["listID"] == .text(groceries.id.lowercased))
    }

    @Test("Items put back together stay together, and only the first one leaves a hidden list")
    func putBackTogether() throws {
        try fixture.moveToTrash(carton, milk, groceries)
        try fixture.putBack(carton, milk)
        #expect(try visible() == [errands, milk, carton, recipe])
        #expect(try fixture.values("photos", carton.id)?["taskID"] == .text(milk.id.lowercased))

        try fixture.moveToTrash(bread)
        try fixture.putBack(bread, groceries)
        #expect(try visible() == [groceries, errands, milk, carton, bread, recipe])
        #expect(try fixture.values("tasks", bread.id)?["listID"] == .text(groceries.id.lowercased))
    }

    @Test("An item put back leaves only what's hidden, not the other things it belongs to")
    func leavesOneParent() throws {
        try fixture.edit(#"UPDATE "photos" SET "noteID" = ?"#, [recipe.id.lowercased])
        try fixture.moveToTrash(milk)

        try fixture.putBack(carton)

        #expect(try visible().contains(carton))
        #expect(try fixture.values("photos", carton.id)?["taskID"] == .null)
        #expect(try fixture.values("photos", carton.id)?["noteID"] == .text(recipe.id.lowercased))
    }

    // MARK: - Erasing

    @Test("Erasing a list erases both copies of everything the owner sees in it, and lists each as erased")
    func erase() throws {
        try fixture.moveToTrash(groceries)

        #expect(try fixture.erase(groceries) == [groceries, milk, carton, bread])

        #expect(try items(in: \.name) == [errands, recipe])
        #expect(try items(in: \.sealedName) == [errands, recipe])
        #expect(
            try fixture.erasedRows()
                == [
                    "sealedLists \(groceries.id.lowercased)", "sealedPhotos \(carton.id.lowercased)",
                    "sealedTasks \(milk.id.lowercased)", "sealedTasks \(bread.id.lowercased)",
                ].sorted()
        )
        // The note only refers to the list.
        #expect(try fixture.values("notes", recipe.id)?["listID"] == .null)
        #expect(try visible() == [errands, recipe])
    }

    @Test("Emptying the trash erases every item it's given, and nothing that isn't in the trash")
    func empty() throws {
        try fixture.moveToTrash(groceries, bread, recipe)
        #expect(try fixture.erase(groceries, bread, recipe, errands) == [groceries, milk, carton, bread, recipe])
        #expect(try items(in: \.name) == [errands])
        #expect(try items(in: \.sealedName) == [errands])
        #expect(try fixture.erase(groceries, errands).isEmpty)
    }

    @Test("An item moved out of a list before the list is erased survives", arguments: [true, false])
    func movedOut(onThisDevice: Bool) throws {
        try fixture.moveToTrash(groceries)
        if onThisDevice {
            try fixture.edit(
                #"UPDATE "tasks" SET "listID" = ? WHERE "id" = ?"#, [errands.id.lowercased, milk.id.lowercased]
            )
        } else {
            try fixture.fromSync("sealedTasks", milk.id, asIs: ["listID": errands.id.lowercased])
        }

        #expect(try fixture.erase(groceries) == [groceries, bread])
        #expect(try visible() == [errands, milk, carton, recipe])
    }

    @Test("An item that another device put back before it was erased here survives, with everything in it")
    func putBackMeanwhile() throws {
        try fixture.moveToTrash(groceries, bread)
        try fixture.fromSync("sealedLists", groceries.id, sealing: ["deletedAt": .null])

        #expect(try fixture.erase(groceries, bread) == [bread])
        #expect(try visible() == [groceries, errands, milk, carton, recipe])
    }

    @Test("An item this device couldn't open survives its list, and shows with no list once it opens")
    func neverOpened() throws {
        let eggs = SyncedItem("tasks", UUID())
        try fixture.fromSync(
            "sealedTasks", eggs.id, asIs: ["listID": groceries.id.lowercased, "title": "not sealed"]
        )
        try fixture.moveToTrash(groceries)

        #expect(try !fixture.erase(groceries).contains(eggs))
        try fixture.fromSync("sealedTasks", eggs.id, sealing: ["title": .text("Eggs")])

        #expect(try visible() == [errands, eggs, recipe])
        #expect(try fixture.values("tasks", eggs.id)?["listID"] == .null)
    }

    @Test("An item in the trash whose newest copy can't be opened yet survives, because it may be back")
    func newestCopyWaits() throws {
        try fixture.moveToTrash(milk)
        try fixture.fromSync("sealedTasks", milk.id, sealing: ["deletedAt": .null], asIs: ["title": "not sealed"])

        #expect(try fixture.erase(milk).isEmpty)
        try fixture.fromSync("sealedTasks", milk.id, sealing: ["title": .text("Oat milk")])

        #expect(try visible().isSuperset(of: [milk, carton]))
        #expect(try fixture.values("tasks", milk.id)?["title"] == .text("Oat milk"))
    }

    @Test(
        "A delete that skips the trash fails and changes nothing",
        arguments: [
            #"DELETE FROM "tasks" WHERE "title" = 'Milk'"#, #"DELETE FROM "tasks""#, #"DELETE FROM "lists""#,
        ]
    )
    func directDelete(sql: String) throws {
        let before = [try items(in: \.name), try items(in: \.sealedName)]
        try fixture.moveToTrash(milk)

        let error = #expect(throws: DatabaseError.self) { try fixture.edit(sql) }

        #expect(error?.message == "A synced row can't be deleted. Move it to the trash instead")
        #expect(try [items(in: \.name), items(in: \.sealedName)] == before)
        #expect(try fixture.values("tasks", bread.id)?["listID"] == .text(groceries.id.lowercased))
        #expect(try fixture.erasedRows().isEmpty)
    }

    // MARK: - Reading

    @Test("A screen that lists tasks notices when their list goes to the trash", .timeLimit(.minutes(1)))
    func observation() async throws {
        let tasks = ValueObservation.tracking { db in
            try VisibleTask.order(by: \.title).fetchAll(db)
        }
        var values = tasks.values(in: fixture.database).makeAsyncIterator()
        #expect(try await values.next()?.map(\.title) == ["Bread", "Milk"])

        try await fixture.database.write { try MirrorFixture.mirror.moveToTrash([groceries], in: $0) }
        #expect(try await values.next()?.isEmpty == true)
    }

    @Test("An item in a table that doesn't sync is refused, and nothing in the same write is saved")
    func unknownTable() throws {
        for table in ["keyBackup", "Tasks", "sealedTasks"] {
            #expect(throws: SyncSchemaError.undescribedTable(table)) {
                try fixture.moveToTrash(milk, SyncedItem(table, UUID()))
            }
        }
        #expect(try trash().isEmpty)
    }

    // MARK: - Helpers

    /// Adds an item as the owner does.
    private func add(_ item: SyncedItem, _ values: KeyValuePairs<String, String>) throws {
        let columns = ["id"] + values.map(\.key)
        try fixture.edit(
            """
            INSERT INTO \(item.table.quoted) (\(columns.map(\.quoted).joined(separator: ", ")))
            VALUES (\(columns.map { _ in "?" }.joined(separator: ", ")))
            """,
            StatementArguments([item.id.lowercased] + values.map(\.value))
        )
    }

    /// The items the owner sees.
    private func visible() throws -> Set<SyncedItem> {
        try items(in: \.visibleName)
    }

    /// The items in the trash.
    private func trash() throws -> Set<SyncedItem> {
        try items(in: \.name, where: #""deletedAt" IS NOT NULL"#)
    }

    /// The items in one of each synced table's copies, or in its view.
    private func items(
        in source: KeyPath<SyncedTable, String>, where condition: String = "TRUE"
    ) throws -> Set<SyncedItem> {
        try fixture.database.read { db in
            try MirrorFixture.mirror.tables.reduce(into: []) { items, table in
                let ids = try UUID.fetchAll(
                    db, sql: #"SELECT "id" FROM \#(table[keyPath: source].quoted) WHERE \#(condition)"#
                )
                items.formUnion(ids.map { SyncedItem(table.name, $0) })
            }
        }
    }
}

/// A task, as a module would read one from its table.
@Table("tasks")
private struct TaskRow {
    let id: UUID
    let deletedAt: Date?
}

/// A task the owner sees, as a module would read one from the table's view.
@Table("visibleTasks")
private struct VisibleTask {
    let id: UUID
    let title: String
}
