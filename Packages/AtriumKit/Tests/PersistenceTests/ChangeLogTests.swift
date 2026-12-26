import Foundation
import GRDB
import Sealing
import Testing

@testable import Persistence

@Suite("The change log")
struct ChangeLogTests {
    /// What this device's clock reads when the items below are added: 25 December 2026, 00:00:00.123 UTC.
    static let now = Date(timeIntervalSince1970: 1_798_156_800.123)

    let fixture: MirrorFixture
    let groceries = SyncedItem("lists", UUID())
    /// A task in `groceries`.
    let milk = SyncedItem("tasks", UUID())
    /// A note that refers to `groceries`, but isn't in it.
    let recipe = SyncedItem("notes", UUID())

    init() throws {
        fixture = try MirrorFixture()
        try at(0) {
            try addGroceries()
            try fixture.edit(
                #"INSERT INTO "tasks" ("id", "listID", "title") VALUES (?, ?, 'Milk')"#,
                [milk.id.lowercased, groceries.id.lowercased]
            )
            try fixture.edit(
                #"INSERT INTO "notes" ("id", "listID", "title") VALUES (?, ?, 'Pancakes')"#,
                [recipe.id.lowercased, groceries.id.lowercased]
            )
        }
    }

    // MARK: - Edits

    @Test("A new item records every field as unsent, edited now, replacing nothing")
    func newItem() throws {
        let versions = try fixture.versions(of: recipe)
        #expect(
            Set(versions.keys) == [
                "listID", "title", "body", "isPinned", "score", "thumbnail", "color", "extra", "deletedAt",
            ]
        )
        for (column, version) in versions {
            #expect(version.time.hasPrefix("1798156800123-000000-"), "\(column)")
            #expect(version.base == "", "\(column)")
            #expect(version.state == .unsent, "\(column)")
        }
    }

    @Test("An edit records only the fields it changed")
    func changedFields() throws {
        try fixture.markSent()
        let before = try fixture.versions(of: recipe)

        try at(60) {
            try fixture.edit(#"UPDATE "notes" SET "title" = 'Pancakes', "body" = 'Mix', "score" = 4.5"#)
        }

        let after = try fixture.versions(of: recipe)
        #expect(after.filter { $0.value != before[$0.key] }.keys.sorted() == ["body", "score"])
        #expect(after.filter { $0.value.state == .unsent }.keys.sorted() == ["body", "score"])

        try fixture.edit(#"UPDATE "notes" SET "title" = "title""#)
        #expect(try fixture.versions(of: recipe) == after)
    }

    @Test("An edit names the edit it replaced, and keeps naming it until it's sent")
    func base() throws {
        try fixture.markSent()
        let sent = try title(of: milk)

        try at(60) { try rename(milk, "Oat milk") }
        let first = try title(of: milk)
        #expect(first.base == sent.time)
        #expect(first.time.hasPrefix("1798156860123-000000-"))

        // The service never heard of the first edit, so the second one replaces what the first one did.
        try at(120) { try rename(milk, "Soy milk") }
        let second = try title(of: milk)
        #expect(second.base == sent.time)
        #expect(second.time.hasPrefix("1798156920123-000000-"))

        try fixture.markSent()
        try at(180) { try rename(milk, "Rice milk") }
        #expect(try title(of: milk).base == second.time)
    }

    @Test("An item edited before it was ever sent still replaces nothing")
    func editedBeforeSent() throws {
        let added = try title(of: milk)
        try at(60) { try rename(milk, "Oat milk") }
        let edited = try title(of: milk)
        #expect(edited.base == "")
        #expect(edited.state == .unsent)
        #expect(edited.time > added.time)
    }

    @Test("With the clock set back, an edit is still later than the one it replaces")
    func clockSetBack() throws {
        var last = try title(of: milk)
        for name in ["Oat milk", "Soy milk", "Rice milk"] {
            try at(-3600) { try rename(milk, name) }
            let edit = try title(of: milk)
            #expect(edit.time > last.time)
            last = edit
        }
    }

    // MARK: - Items that wait to be opened

    @Test("An edit to an item that waits to be opened names nothing, because the owner saw an older copy")
    func waiting() throws {
        try fixture.markSent()
        // The other device's clock is an hour ahead.
        try fixture.fromSync("sealedTasks", milk.id, asIs: ["title": "not sealed"], at: Self.now + 3600)
        let unseen = try title(of: milk)

        for name in ["Oat milk", "Soy milk"] {
            try at(60) { try rename(milk, name) }
            let edit = try title(of: milk)
            #expect(edit.base == "")
            #expect(edit.state == .unsent)
            #expect(edit.time > unseen.time)
        }
    }

    @Test("An unsent edit still names what it replaced after a newer copy of its item starts to wait")
    func startsToWait() throws {
        try fixture.markSent()
        let sent = try title(of: milk)
        try at(60) { try rename(milk, "Oat milk") }

        // Another device moves the task to a list that hasn't arrived.
        try fixture.fromSync("sealedTasks", milk.id, asIs: ["listID": UUID().lowercased], at: Self.now + 90)
        try at(120) { try rename(milk, "Soy milk") }

        #expect(try title(of: milk).base == sent.time)
    }

    @Test("An item added over a copy that waits names nothing, and is later than what waits")
    func addedOverWaiting() throws {
        let errands = SyncedItem("lists", UUID())
        try fixture.fromSync("sealedLists", errands.id, asIs: ["title": "not sealed"], at: Self.now + 3600)
        let unseen = try title(of: errands)

        try at(60) {
            try fixture.edit(#"INSERT INTO "lists" ("id", "title") VALUES (?, 'Errands')"#, [errands.id.lowercased])
        }

        let versions = try fixture.versions(of: errands)
        #expect(versions.keys.sorted() == ["deletedAt", "title"])
        #expect(versions.values.allSatisfy { $0.base == "" && $0.state == .unsent })
        #expect(try title(of: errands).time > unseen.time)
    }

    // MARK: - Erases

    @Test("An erase lists the last edit of every field, and replaces their records, for each item inside too")
    func erase() throws {
        try at(60) { try rename(milk, "Oat milk") }
        try at(120) { try fixture.moveToTrash(groceries) }
        let (list, task, note) = try (editTimes(of: groceries), editTimes(of: milk), editTimes(of: recipe))
        #expect(list.keys.sorted() == ["deletedAt", "title"])
        #expect(task.keys.sorted() == ["deletedAt", "isDone", "listID", "title"])

        #expect(try at(180) { try fixture.erase(groceries) } == [groceries, milk])

        for (item, times) in [(groceries, list), (milk, task)] {
            let erase = try #require(try fixture.erased(item))
            #expect(try erase.seenTimes() == times)
            #expect(erase.time.hasPrefix("1798156980123-000000-"))
            #expect(erase.state == .unsent)
            #expect(try fixture.versions(of: item).isEmpty)
        }
        // The note only refers to the list, so it stays.
        #expect(try editTimes(of: recipe) == note)
    }

    @Test("With the clock set back, an erase is still later than every edit it lists")
    func eraseWithClockSetBack() throws {
        try at(60) { try rename(milk, "Oat milk") }
        try at(-3600) { try fixture.moveToTrash(milk) }
        let latest = try #require(try editTimes(of: milk).values.max())
        #expect(try latest == title(of: milk).time)

        try at(-3600) { _ = try fixture.erase(milk) }

        #expect(try #require(try fixture.erased(milk)).time > latest)
    }

    @Test("An item added again after it was erased names the erase, and is later than it", arguments: [true, false])
    func addedAgain(erasedHere: Bool) throws {
        try fixture.markSent()
        if erasedHere {
            try at(60) { try fixture.moveToTrash(groceries) }
            try at(3600) { _ = try fixture.erase(groceries) }
        } else {
            try fixture.eraseFromSync("sealedLists", groceries.id, at: Self.now + 3600)
        }
        let erase = try #require(try fixture.erased(groceries))
        #expect(erase.time.hasPrefix("1798160400123-000000-"))

        try at(120) { try addGroceries() }

        let versions = try fixture.versions(of: groceries)
        #expect(versions.keys.sorted() == ["deletedAt", "title"])
        for (column, version) in versions {
            #expect(version.base == erase.time, "\(column)")
            #expect(version.time > erase.time, "\(column)")
            #expect(version.state == .unsent, "\(column)")
        }
        #expect(try fixture.erased(groceries) == nil)
    }

    // MARK: - What isn't the owner's edit

    @Test("An item that loses its list because the list was erased records nothing", arguments: [true, false])
    func losesItsList(erasedHere: Bool) throws {
        try fixture.markSent()
        let before = try fixture.versions(of: recipe)

        if erasedHere {
            try fixture.moveToTrash(groceries)
            try fixture.erase(groceries)
        } else {
            try fixture.eraseFromSync("sealedLists", groceries.id)
        }

        #expect(try fixture.values("notes", recipe.id)?["listID"] == .null)
        #expect(try fixture.versions(of: recipe) == before)
    }

    @Test("An item put back out of a hidden list records that it left")
    func leavesHiddenList() throws {
        try fixture.moveToTrash(groceries)
        try fixture.markSent()
        let before = try fixture.versions(of: milk)

        try at(60) { try fixture.putBack(milk) }

        let after = try fixture.versions(of: milk)
        #expect(after.filter { $0.value != before[$0.key] }.keys.sorted() == ["listID"])
        #expect(after["listID"]?.base == before["listID"]?.time)
        #expect(after["listID"]?.state == .unsent)
    }

    @Test("Saving changes from other devices records nothing")
    func syncing() throws {
        let before = try fixture.changeLog()
        let errands = UUID().lowercased

        try fixture.fromSync(#"INSERT INTO "sealedLists" ("id") VALUES (?)"#, [errands])
        #expect(try fixture.count("lists") == 2)
        try fixture.fromSync(#"UPDATE "sealedLists" SET "title" = NULL WHERE "id" = ?"#, [groceries.id.lowercased])
        #expect(try fixture.values("lists", groceries.id)?["title"] == .text(""))
        #expect(try fixture.changeLog() == before)

        // The erase is listed, with nothing to send.
        try fixture.fromSync(#"DELETE FROM "sealedLists" WHERE "id" = ?"#, [errands])
        #expect(try fixture.count("lists") == 1)
        #expect(
            try fixture.erased(SyncedItem("lists", #require(UUID(uuidString: errands))))
                == ErasedRow(time: "", seen: "{}", state: .sent)
        )
    }

    @Test("Opening items that waited records nothing")
    func reopening() throws {
        fixture.keys.update(nil)
        let errands = UUID()
        try fixture.fromSync("sealedLists", errands, sealing: ["title": .text("Errands")])
        try fixture.fromSync("sealedTasks", milk.id, sealing: ["title": .text("Oat milk")])
        let before = try fixture.changeLog()

        fixture.keys.update(fixture.keyring)
        #expect(try fixture.openWaitingRows() == 2)

        #expect(try fixture.values("tasks", milk.id)?["title"] == .text("Oat milk"))
        #expect(try fixture.changeLog() == before)
    }

    // MARK: - Saves that fail

    @Test("Without the key, an edit fails and records nothing, but an erase works and is recorded")
    func withoutKey() throws {
        try fixture.moveToTrash(milk)
        try fixture.markSent()
        let before = try fixture.changeLog()
        fixture.keys.update(nil)

        #expect(throws: DatabaseError.self) { try rename(recipe, "Waffles") }
        #expect(throws: DatabaseError.self) { try fixture.edit(#"INSERT INTO "lists" DEFAULT VALUES"#) }
        #expect(try fixture.changeLog() == before)

        let times = try editTimes(of: milk)
        try fixture.erase(milk)
        let erase = try #require(try fixture.erased(milk))
        #expect(try erase.seenTimes() == times)
        #expect(erase.state == .unsent)
    }

    @Test(
        "A save fails rather than record a wrong time",
        arguments: ["yesterday", "9999999999999-999999-0123456789abcdef"]
    )
    func wrongTime(last: String) throws {
        try fixture.moveToTrash(milk)
        try fixture.fromSync(#"UPDATE "versions" SET "time" = ? WHERE "columnName" = 'title'"#, [last])
        let before = try fixture.changeLog()

        #expect(throws: DatabaseError.self) { try rename(milk, "Oat milk") }
        #expect(throws: DatabaseError.self) { try fixture.erase(milk) }

        #expect(try fixture.changeLog() == before)
        #expect(try fixture.values("tasks", milk.id)?["title"] == .text("Milk"))
        #expect(try fixture.opened("sealedTasks", milk.id)?["title"] == .text("Milk"))
    }

    @Test("An edit time replaces another edit time or empty text, and nothing else")
    func editTimeFunction() throws {
        try fixture.database.read { db throws in
            for value in ["NULL", "0", "1798156800123", "x'00'", "' '"] {
                #expect(throws: DatabaseError.self, "\(value)") {
                    try String.fetchOne(db, sql: "SELECT atrium_edit_time(\(value))")
                }
            }
            #expect(try String.fetchOne(db, sql: "SELECT atrium_edit_time('')") != nil)
        }
    }

    // MARK: - What will be sent

    @Test("Nothing that will be sent holds what the owner typed")
    func nothingReadable() throws {
        let words = ["Quibblewick", "Zandermoot", "Fennelspark", "Oxtongue"]
        let secret = SyncedItem("notes", UUID())
        let erased = SyncedItem("notes", UUID())
        for item in [secret, erased] {
            try fixture.edit(
                #"INSERT INTO "notes" ("id", "title", "body", "extra") VALUES (?, 'Quibblewick', 'Zandermoot', x'00')"#,
                [item.id.lowercased]
            )
            try rename(item, "Fennelspark")
            try fixture.edit(#"UPDATE "notes" SET "thumbnail" = CAST('Oxtongue' AS BLOB)"#)
        }
        try fixture.moveToTrash(erased)
        try fixture.erase(erased)

        let sealed = MirrorFixture.mirror.tables.map(\.sealedName)
        let sent = try fixture.text(in: sealed + ["versions", "erasedRows"])
        #expect(sent.contains(secret.id.lowercased))
        #expect(sent.contains(erased.id.lowercased))
        for word in words { #expect(!sent.contains(word), "\(word)") }
        // The same search finds them on this device, except the title that was replaced.
        let plaintext = try fixture.text(in: ["notes"])
        for word in words.dropFirst() { #expect(plaintext.contains(word), "\(word)") }
    }

    @Test("Every time, base and list of times is what the sync service accepts")
    func contract() throws {
        try rename(milk, "Oat milk")
        try fixture.markSent()
        try rename(milk, "Soy milk")
        try fixture.moveToTrash(groceries, recipe)
        try fixture.erase(recipe)

        // TIME in server/sync/src/request.ts. A list has no spaces, and no column twice.
        let time = /[0-9]{13}-[0-9]{6}-[0-9a-f]{16}/
        let list = /\{"[A-Za-z_]\w*":"[^" ]*"(,"[A-Za-z_]\w*":"[^" ]*")*\}/
        let versions = try [groceries, milk].flatMap { try fixture.versions(of: $0).values }
        #expect(versions.count == 6)
        for version in versions {
            #expect(version.time.wholeMatch(of: time) != nil, "\(version)")
            #expect(version.base.isEmpty || version.base.wholeMatch(of: time) != nil, "\(version)")
        }
        #expect(versions.contains { !$0.base.isEmpty })

        let erase = try #require(try fixture.erased(recipe))
        #expect(erase.time.wholeMatch(of: time) != nil)
        #expect(erase.seen.wholeMatch(of: list) != nil, "\(erase.seen)")
        #expect(try erase.seenTimes().count == 9)
        #expect(erase.seen.matches(of: time).count == 9)
    }

    @Test("Finding what to send reads only what the sync service doesn't have")
    func index() throws {
        let plan = try fixture.database.read { db in
            try Row.fetchAll(
                db,
                sql: #"EXPLAIN QUERY PLAN SELECT * FROM "versions" WHERE "state" <> 0 ORDER BY "tableName", "id""#
            )
        }
        #expect(plan.map { $0["detail"] as String } == ["SCAN versions USING INDEX versions_unsent"])
    }

    // MARK: - Helpers

    /// Writes with this device's clock `seconds` past `now`.
    private func at<Result>(_ seconds: TimeInterval, _ write: () throws -> Result) rethrows -> Result {
        try ChangeLog.$clock.withValue({ Self.now + seconds }, operation: write)
    }

    private func addGroceries() throws {
        try fixture.edit(#"INSERT INTO "lists" ("id", "title") VALUES (?, 'Groceries')"#, [groceries.id.lowercased])
    }

    /// Changes an item's title, as the owner does.
    private func rename(_ item: SyncedItem, _ title: String) throws {
        try fixture.edit(#"UPDATE \#(item.table.quoted) SET "title" = ? WHERE "id" = ?"#, [title, item.id.lowercased])
    }

    /// The last edit of an item's title.
    private func title(of item: SyncedItem) throws -> Version {
        try #require(try fixture.versions(of: item)["title"])
    }

    /// The time of the last edit of each of an item's fields.
    private func editTimes(of item: SyncedItem) throws -> [String: String] {
        try fixture.versions(of: item).mapValues(\.time)
    }
}

/// A field's last edit, as `versions` holds it.
private struct Version: Equatable {
    let time: String
    let base: String
    let state: ChangeLog.State?
}

/// An erase, as `erasedRows` holds it.
private struct ErasedRow: Equatable {
    let time: String
    let seen: String
    let state: ChangeLog.State?

    /// The time of each edit the erase lists, by column.
    func seenTimes() throws -> [String: String] {
        try JSONDecoder().decode([String: String].self, from: Data(seen.utf8))
    }
}

extension MirrorFixture {
    /// The last edit of each of an item's fields, by column.
    fileprivate func versions(of item: SyncedItem) throws -> [String: Version] {
        let rows = try rows(#"SELECT * FROM "versions" WHERE "tableName" = ? AND "id" = ?"#, about: item)
        return Dictionary(
            uniqueKeysWithValues: rows.map { row in
                (row["columnName"], Version(time: row["time"], base: row["base"], state: .init(rawValue: row["state"])))
            }
        )
    }

    /// An item's erase, or `nil` if it isn't listed as erased.
    fileprivate func erased(_ item: SyncedItem) throws -> ErasedRow? {
        try rows(#"SELECT * FROM "erasedRows" WHERE "tableName" = ? AND "id" = ?"#, about: item).first.map { row in
            ErasedRow(time: row["time"], seen: row["seen"], state: .init(rawValue: row["state"]))
        }
    }

    private func rows(_ sql: String, about item: SyncedItem) throws -> [Row] {
        try database.read { db in
            try Row.fetchAll(db, sql: sql, arguments: [SyncedTable.sealedName(of: item.table), item.id.lowercased])
        }
    }

    /// Every row the change log holds.
    fileprivate func changeLog() throws -> [Row] {
        try database.read { db in
            try Row.fetchAll(db, sql: #"SELECT * FROM "versions""#)
                + Row.fetchAll(db, sql: #"SELECT * FROM "erasedRows""#)
        }
    }

    /// Every value in these tables, with blobs read as text.
    fileprivate func text(in tables: [String]) throws -> String {
        try database.read { db in
            try tables.flatMap { table in
                try Row.fetchAll(db, sql: "SELECT * FROM \(table.quoted)").flatMap { row in
                    row.databaseValues.map { value in
                        switch value.storage {
                        case .blob(let data): String(decoding: data, as: UTF8.self)
                        default: value.description
                        }
                    }
                }
            }
            .joined(separator: "\n")
        }
    }
}
