import Foundation
import GRDB

/// An item in a synced table, such as one task.
public struct SyncedItem: Hashable, Sendable {
    /// The plaintext table, such as `tasks`.
    public let table: String
    public let id: UUID

    public init(_ table: String, _ id: UUID) {
        self.table = table
        self.id = id
    }
}

/// The trash (ADR 0024). Deleting an item moves it here, and it stays until the owner erases it.
///
/// An item is in the trash while its `deletedAt` holds a date. Whatever belongs to it is hidden with it, all the
/// way down, and returns with it, though nothing is written to those items. An item inside that was trashed on its
/// own is an entry of its own.
///
/// To list the items the owner sees, read the table's view (`SyncedTable.visibleName`). To list the trash, read the
/// table where `deletedAt` isn't NULL.
///
/// Each of these takes several items and writes in the transaction of its `Database`. It passes over an item that
/// isn't there, which another device may have erased.
extension SealedMirror {
    /// Moves items to the trash. One that's already there keeps the date it was moved.
    ///
    /// - Throws: `SyncSchemaError.undescribedTable` if an item isn't in a synced table.
    public func moveToTrash(_ items: [SyncedItem], at date: Date = Date(), in db: Database) throws {
        for (table, ids) in try byTable(items) where !ids.isEmpty {
            let move = try db.makeStatement(
                sql: """
                    UPDATE \(table.name.quotedDatabaseIdentifier) SET "deletedAt" = ?
                    WHERE "id" = ? AND "deletedAt" IS NULL
                    """
            )
            for id in ids {
                try move.execute(arguments: [date, id.text])
            }
        }
    }

    /// Puts items back, so the owner sees each of them again, with what's inside it.
    ///
    /// If something an item belongs to is still hidden, such as a list in the trash, the item leaves it. The owner
    /// asked for this item, not for the rest of that list.
    ///
    /// - Throws: `SyncSchemaError.undescribedTable` if an item isn't in a synced table.
    public func putBack(_ items: [SyncedItem], in db: Database) throws {
        // Parents go first, so an item stays in a list that was put back with it, or that has just left something
        // hidden itself.
        for (table, ids) in try byTable(items) where !ids.isEmpty {
            let leaveWhatsHidden = table.belongsTo.map { reference in
                let column = reference.column.quotedDatabaseIdentifier
                return "\(column) = CASE WHEN \(table.showsParent(reference)) THEN \(column) END"
            }
            let assignments = [#""deletedAt" = NULL"#] + leaveWhatsHidden
            let putBack = try db.makeStatement(
                sql: """
                    UPDATE \(table.name.quotedDatabaseIdentifier) SET \(assignments.joined(separator: ", "))
                    WHERE "id" = ?
                    """
            )
            for id in ids {
                try putBack.execute(arguments: [id.text])
            }
        }
    }

    /// Erases items for good, with what the owner sees inside them. To empty the trash, pass the items it showed.
    ///
    /// Everything that belongs to an erased item goes with it, all the way down. These stay:
    /// - An item that isn't in the trash any more. Another device may have put it back.
    /// - An item inside that was trashed on its own. It stays in the trash.
    /// - An item whose newest copy waits to be opened, because it may hold something the owner hasn't seen.
    /// - An item that only refers to an erased one.
    ///
    /// Whatever stays loses its reference to what was erased.
    ///
    /// - Returns: The items it erased.
    /// - Throws: `SyncSchemaError.undescribedTable` if an item isn't in a synced table.
    @discardableResult
    public func erase(_ items: [SyncedItem], in db: Database) throws -> Set<SyncedItem> {
        var erased: [String: Set<UUID>] = [:]
        // Parents come first in `tables`, so by the time it reaches a table, it knows every parent that goes.
        for (table, chosen) in try byTable(items) {
            var ids: Set<UUID> = []
            func add(where condition: String, _ values: Set<UUID>) throws {
                guard !values.isEmpty else { return }
                let find = try db.makeStatement(
                    sql: """
                        SELECT "id" FROM \(table.name.quotedDatabaseIdentifier) AS "item" WHERE \(condition)
                        AND NOT EXISTS (
                            SELECT 1 FROM \(Self.unopenedRows.quotedDatabaseIdentifier)
                            WHERE "tableName" = ? AND "id" = "item"."id"
                        )
                        """
                )
                for value in values {
                    ids.formUnion(try UUID.fetchAll(find, arguments: [value.text, table.sealedName]))
                }
            }
            try add(where: #""id" = ? AND "deletedAt" IS NOT NULL"#, chosen)
            for reference in table.belongsTo {
                try add(
                    where: #"\#(reference.column.quotedDatabaseIdentifier) = ? AND "deletedAt" IS NULL"#,
                    erased[reference.parent] ?? []
                )
            }
            erased[table.name] = ids
        }
        try WriteOrigin.$isErasing.withValue(true) {
            // What's inside goes first, or SQLite would clear its reference just before it's erased.
            for table in tables.reversed() {
                guard let ids = erased[table.name], !ids.isEmpty else { continue }
                let erase = try db.makeStatement(
                    sql: #"DELETE FROM \#(table.name.quotedDatabaseIdentifier) WHERE "id" = ?"#
                )
                for id in ids {
                    try erase.execute(arguments: [id.text])
                }
            }
        }
        return Set(erased.flatMap { table, ids in ids.map { SyncedItem(table, $0) } })
    }

    /// The IDs of `items` in each synced table, in the order of `tables`.
    private func byTable(_ items: [SyncedItem]) throws(SyncSchemaError) -> [(table: SyncedTable, ids: Set<UUID>)] {
        let ids = Dictionary(grouping: items, by: \.table)
        if let unknown = ids.keys.first(where: { name in !tables.contains { $0.name == name } }) {
            throw .undescribedTable(unknown)
        }
        return tables.map { ($0, Set((ids[$0.name] ?? []).map(\.id))) }
    }
}

extension SyncedTable {
    /// Creates the table's view of the items the owner sees: the ones that aren't in the trash and don't belong to
    /// anything hidden. Each view reads its parents' views, so that covers the whole way up.
    ///
    /// The view stays in the database, because every connection reads it. It's written again only when a new version
    /// of Atrium changes it.
    func installVisibleView(in db: Database) throws {
        let columns = (["id"] + syncedColumns).map(\.quotedDatabaseIdentifier)
        let conditions = [#""deletedAt" IS NULL"#] + belongsTo.map(showsParent)
        let view = """
            CREATE VIEW \(visibleName.quotedDatabaseIdentifier) AS
            SELECT \(columns.joined(separator: ", ")) FROM \(name.quotedDatabaseIdentifier)
            WHERE \(conditions.joined(separator: "\nAND "))
            """
        let current = try String.fetchOne(
            db,
            sql: #"SELECT "sql" FROM "main"."sqlite_schema" WHERE "type" = 'view' AND "name" = ?"#,
            arguments: [visibleName]
        )
        guard current != view else { return }
        try db.execute(sql: "DROP VIEW IF EXISTS \(visibleName.quotedDatabaseIdentifier); \(view)")
    }

    /// SQL for whether a row of this table belongs to nothing by `reference`, or to something the owner sees.
    ///
    /// It looks the parent up by its ID for each row. With a join, SQLite can't see through a view of a view, and
    /// builds the parent's whole view to find one item.
    fileprivate func showsParent(_ reference: Reference) -> String {
        let parentID = "\(name.quotedDatabaseIdentifier).\(reference.column.quotedDatabaseIdentifier)"
        let parents = SyncedTable.visibleName(of: reference.parent).quotedDatabaseIdentifier
        return "(\(parentID) IS NULL OR EXISTS (SELECT 1 FROM \(parents) WHERE \(parents).\"id\" = \(parentID)))"
    }
}

extension UUID {
    /// The ID as synced tables hold it, and as SQLiteData writes it: lowercase text.
    fileprivate var text: String {
        uuidString.lowercased()
    }
}
