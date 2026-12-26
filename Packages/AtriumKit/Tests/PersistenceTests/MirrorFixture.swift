import Foundation
import GRDB
import SQLiteData
import Sealing
import Testing

@testable import Persistence

/// Atrium's database for a test, opened the way the app opens it, with five synced tables:
/// - `lists`, with a title
/// - `tasks`, each in a list or none (`listID`), with a title and a done flag
/// - `notes`, with a column of each kind a synced table can have. Each refers to a list or none, but isn't in it.
/// - `links`, each of which refers to two lists
/// - `photos`, each part of a task, a note, both or neither
///
/// `edit(_:_:)` writes as the owner does, and `fromSync(_:_:)` as Atrium's sync engine will when it saves a
/// change from another device.
struct MirrorFixture {
    static let mirror = SealedMirror([
        SyncedTable("lists", sealing: ["title"]),
        SyncedTable("tasks", sealing: ["title", "isDone"], belongsTo: ["listID": "lists"]),
        SyncedTable(
            "notes",
            sealing: ["title", "body", "isPinned", "score", "thumbnail", "color", "extra"],
            refersTo: ["listID": "lists"]
        ),
        SyncedTable("links", sealing: ["label"], refersTo: ["fromID": "lists", "toID": "lists"]),
        SyncedTable("photos", sealing: ["caption"], belongsTo: ["taskID": "tasks", "noteID": "notes"]),
    ])

    /// The fixture's tables, as a module's migration would create them.
    static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("Test: create lists, tasks, notes, links and photos") { db in
            try db.execute(
                sql: """
                    CREATE TABLE "lists" (
                        "id" TEXT PRIMARY KEY NOT NULL ON CONFLICT REPLACE DEFAULT (uuid()),
                        "title" TEXT NOT NULL DEFAULT '',
                        "deletedAt" TEXT
                    ) STRICT;
                    CREATE TABLE "sealedLists" (
                        "id" TEXT PRIMARY KEY NOT NULL ON CONFLICT REPLACE DEFAULT (uuid()),
                        "title" TEXT,
                        "deletedAt" TEXT
                    ) STRICT;

                    CREATE TABLE "tasks" (
                        "id" TEXT PRIMARY KEY NOT NULL ON CONFLICT REPLACE DEFAULT (uuid()),
                        "listID" TEXT REFERENCES "lists"("id") ON DELETE SET NULL,
                        "title" TEXT NOT NULL DEFAULT '',
                        "isDone" INTEGER NOT NULL DEFAULT 0,
                        "deletedAt" TEXT
                    ) STRICT;
                    CREATE INDEX "tasks_listID" ON "tasks"("listID");
                    CREATE TABLE "sealedTasks" (
                        "id" TEXT PRIMARY KEY NOT NULL ON CONFLICT REPLACE DEFAULT (uuid()),
                        "listID" TEXT,
                        "title" TEXT,
                        "isDone" TEXT,
                        "deletedAt" TEXT
                    ) STRICT;
                    CREATE INDEX "sealedTasks_listID" ON "sealedTasks"("listID");

                    CREATE TABLE "notes" (
                        "id" TEXT PRIMARY KEY NOT NULL ON CONFLICT REPLACE DEFAULT (uuid()),
                        "listID" TEXT REFERENCES "lists"("id") ON DELETE SET NULL,
                        "title" TEXT NOT NULL DEFAULT '',
                        "body" TEXT,
                        "isPinned" INTEGER NOT NULL DEFAULT 0,
                        "score" REAL,
                        "thumbnail" BLOB,
                        "color" TEXT DEFAULT 'blue',
                        "extra" ANY,
                        "deletedAt" TEXT
                    ) STRICT;
                    CREATE INDEX "notes_listID" ON "notes"("listID");
                    CREATE TABLE "sealedNotes" (
                        "id" TEXT PRIMARY KEY NOT NULL ON CONFLICT REPLACE DEFAULT (uuid()),
                        "listID" TEXT,
                        "title" TEXT,
                        "body" TEXT,
                        "isPinned" TEXT,
                        "score" TEXT,
                        "thumbnail" TEXT,
                        "color" TEXT,
                        "extra" TEXT,
                        "deletedAt" TEXT
                    ) STRICT;
                    CREATE INDEX "sealedNotes_listID" ON "sealedNotes"("listID");

                    CREATE TABLE "links" (
                        "id" TEXT PRIMARY KEY NOT NULL ON CONFLICT REPLACE DEFAULT (uuid()),
                        "fromID" TEXT REFERENCES "lists"("id") ON DELETE SET NULL,
                        "toID" TEXT REFERENCES "lists"("id") ON DELETE SET NULL,
                        "label" TEXT NOT NULL DEFAULT '',
                        "deletedAt" TEXT
                    ) STRICT;
                    CREATE INDEX "links_fromID" ON "links"("fromID");
                    CREATE INDEX "links_toID" ON "links"("toID");
                    CREATE TABLE "sealedLinks" (
                        "id" TEXT PRIMARY KEY NOT NULL ON CONFLICT REPLACE DEFAULT (uuid()),
                        "fromID" TEXT,
                        "toID" TEXT,
                        "label" TEXT,
                        "deletedAt" TEXT
                    ) STRICT;

                    CREATE TABLE "photos" (
                        "id" TEXT PRIMARY KEY NOT NULL ON CONFLICT REPLACE DEFAULT (uuid()),
                        "taskID" TEXT REFERENCES "tasks"("id") ON DELETE SET NULL,
                        "noteID" TEXT REFERENCES "notes"("id") ON DELETE SET NULL,
                        "caption" TEXT NOT NULL DEFAULT '',
                        "deletedAt" TEXT
                    ) STRICT;
                    CREATE INDEX "photos_taskID" ON "photos"("taskID");
                    CREATE INDEX "photos_noteID" ON "photos"("noteID");
                    CREATE TABLE "sealedPhotos" (
                        "id" TEXT PRIMARY KEY NOT NULL ON CONFLICT REPLACE DEFAULT (uuid()),
                        "taskID" TEXT,
                        "noteID" TEXT,
                        "caption" TEXT,
                        "deletedAt" TEXT
                    ) STRICT;
                    """
            )
        }
        return migrator
    }

    /// The keys, which another device with the same key would seal with too.
    let keyring = Keyring(current: .generate())
    /// The keys Atrium's database has: `keyring`, or none until a test gives it.
    let keys: SealingKeys
    let database: any DatabaseWriter

    /// Opens a new temporary database.
    ///
    /// - Parameter withKey: Whether this device has the key yet.
    init(withKey: Bool = true) throws {
        let keys = SealingKeys(withKey ? keyring : nil)
        self.keys = keys
        database = try withDependencies {
            $0.context = .test
        } operation: {
            try AtriumDatabase.open(
                at: URL(filePath: "/unused/in/tests.sqlite"),
                keys: keys,
                migrator: Self.migrator,
                mirror: Self.mirror
            )
        }
    }

    // MARK: - Writing

    /// Writes as the owner does, through the app.
    func edit(_ sql: String, _ arguments: StatementArguments = StatementArguments()) throws {
        try database.write { try $0.execute(sql: sql, arguments: arguments) }
    }

    func moveToTrash(_ items: SyncedItem..., at date: Date = Date()) throws {
        try database.write { try Self.mirror.moveToTrash(items, at: date, in: $0) }
    }

    func putBack(_ items: SyncedItem...) throws {
        try database.write { try Self.mirror.putBack(items, in: $0) }
    }

    @discardableResult
    func erase(_ items: SyncedItem...) throws -> Set<SyncedItem> {
        try database.write { try Self.mirror.erase(items, in: $0) }
    }

    /// Writes as the sync engine will when it saves changes from other devices. It leaves out what the engine will add
    /// to the change log.
    func fromSync(_ sql: String, _ arguments: StatementArguments = StatementArguments()) throws {
        try database.write { db in
            try WriteOrigin.$isSyncing.withValue(true) { try db.execute(sql: sql, arguments: arguments) }
        }
    }

    /// Erases a row of a sealed table as the sync engine will when it hears that another device erased it at `date`.
    /// This device may never have had the row, so it's listed as erased either way.
    func eraseFromSync(_ table: String, _ id: UUID, at date: Date = Date()) throws {
        try fromSync(
            """
            DELETE FROM \(table.quoted) WHERE "id" = :id;
            INSERT INTO "erasedRows" ("tableName", "id", "time") VALUES (:table, :id, :time)
            ON CONFLICT DO UPDATE SET "time" = excluded."time";
            """,
            ["table": table, "id": id.lowercased, "time": Self.otherDevicesTime(at: date)]
        )
    }

    /// Saves a row of a sealed table as the sync engine will when it comes from another device: it inserts a new
    /// row, and updates an existing one with the values given. The change log gets their edit times, as sent.
    ///
    /// - Parameters:
    ///   - table: The sealed table, such as `sealedTasks`.
    ///   - sealing: Values to seal first, as another device with the same key would.
    ///   - asIs: Values to save as they are, such as references and damaged values.
    ///   - date: When the other device edited them.
    func fromSync(
        _ table: String,
        _ id: UUID,
        sealing values: [String: PlainValue] = [:],
        asIs otherValues: [String: (any DatabaseValueConvertible)?] = [:],
        at date: Date = Date()
    ) throws {
        let time = try Self.otherDevicesTime(at: date)
        var row = otherValues
        for (column, value) in values {
            row[column] = try sealed(value, table, column, id)
        }
        let columns = row.keys.sorted()
        let assignments = columns.map { "\($0.quoted) = excluded.\($0.quoted)" }
        try fromSync(
            """
            INSERT INTO \(table.quoted) ("id", \(columns.map(\.quoted).joined(separator: ", ")))
            VALUES (?, \(columns.map { _ in "?" }.joined(separator: ", ")))
            ON CONFLICT ("id") DO UPDATE SET \(assignments.joined(separator: ", "));
            INSERT INTO "versions" ("tableName", "id", "columnName", "time", "base", "state")
            VALUES \(columns.map { _ in "(?, ?, ?, ?, '', 0)" }.joined(separator: ", "))
            ON CONFLICT DO UPDATE SET "time" = excluded."time", "base" = '', "state" = 0;
            """,
            StatementArguments([id.lowercased] + columns.map { row[$0] ?? nil })
                + StatementArguments(columns.flatMap { [table, id.lowercased, $0, time] })
        )
    }

    /// The time of an edit that another device made when its clock read `date`.
    static func otherDevicesTime(at date: Date) throws -> String {
        try #require(EditTime(now: date, random: 0xFFFF_FFFF_FFFF_FFFF, replacing: nil)).text
    }

    /// Marks everything the owner did as sent, as the sync engine will once the service has it.
    func markSent() throws {
        try fromSync(
            """
            UPDATE "versions" SET "base" = '', "state" = 0;
            UPDATE "erasedRows" SET "state" = 0;
            """
        )
    }

    /// Opens the rows that wait, as Atrium does when the key arrives.
    @discardableResult
    func openWaitingRows() throws -> Int {
        try database.write { try Self.mirror.openWaitingRows(in: $0) }
    }

    /// `value`, sealed for a field of a sealed table, as another device with the same key would seal it.
    func sealed(_ value: PlainValue, _ table: String, _ column: String, _ id: UUID) throws -> String {
        try keyring.seal(value, at: FieldAddress(table: table, column: column, row: id))
    }

    // MARK: - Reading

    /// The values of the row of `table` whose ID is `id`, by column, or `nil` if there's no such row.
    func values(_ table: String, _ id: UUID) throws -> [String: PlainValue]? {
        let row = try database.read { db in
            try Row.fetchOne(db, sql: "SELECT * FROM \(table.quoted) WHERE \"id\" = ?", arguments: [id.lowercased])
        }
        return row.map { row in
            Dictionary(uniqueKeysWithValues: zip(row.columnNames, row.databaseValues.map(PlainValue.init)))
        }
    }

    /// The values of the row of the sealed table `table` whose ID is `id`, with its sealed values opened as
    /// another device would open them, or `nil` if there's no such row. A sealed column that holds no sealed
    /// value fails the test.
    func opened(_ table: String, _ id: UUID) throws -> [String: PlainValue]? {
        guard var values = try values(table, id) else { return nil }
        let description = try #require(Self.mirror.tables.first { $0.sealedName == table })
        for column in description.sealedColumns {
            let sealed: String? = if case .text(let text)? = values[column] { text } else { nil }
            values[column] = try keyring.open(
                try #require(sealed, "\(table).\(column) holds no sealed value"),
                at: FieldAddress(table: table, column: column, row: id)
            )
        }
        return values
    }

    /// The rows waiting to be opened, as "sealed table, ID", sorted.
    func waitingRows() throws -> [String] {
        try rows(listedIn: "unopenedRows")
    }

    /// The rows listed as erased, as "sealed table, ID", sorted.
    func erasedRows() throws -> [String] {
        try rows(listedIn: "erasedRows")
    }

    private func rows(listedIn list: String) throws -> [String] {
        try database.read { db in
            try String.fetchAll(
                db,
                sql: #"SELECT "tableName" || ' ' || "id" FROM \#(list.quoted) ORDER BY "tableName", "id""#
            )
        }
    }

    func count(_ table: String) throws -> Int {
        try database.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM \(table.quoted)") ?? 0 }
    }

    // MARK: - Watching writes

    /// Starts logging every insert, update and delete on `table`, with whether `atrium_is_syncing()` said Atrium
    /// was syncing at the time. `writes(to:)` reads the log.
    func logWrites(to table: String) throws {
        try database.write { db in
            try db.execute(
                sql: #"CREATE TEMPORARY TABLE IF NOT EXISTS "writeLog" ("tableName" TEXT, "event" TEXT, "syncing" INT)"#
            )
            for event in ["INSERT", "UPDATE", "DELETE"] {
                try db.execute(
                    sql: """
                        CREATE TEMPORARY TRIGGER "log_\(table)_\(event)" AFTER \(event) ON \(table.quoted)
                        BEGIN
                        INSERT INTO "writeLog" VALUES ('\(table)', '\(event)', atrium_is_syncing());
                        END
                        """
                )
            }
        }
    }

    /// The writes logged on `table` since `logWrites(to:)`, in order, as "INSERT", or "INSERT while
    /// syncing" if Atrium was syncing.
    func writes(to table: String) throws -> [String] {
        // The log is temporary, so only the connection that writes can see it.
        try database.write { db in
            try String.fetchAll(
                db,
                sql: """
                    SELECT "event" || iif("syncing", ' while syncing', '') FROM "writeLog"
                    WHERE "tableName" = ? ORDER BY rowid
                    """,
                arguments: [table]
            )
        }
    }
}

extension UUID {
    /// The ID as SQLiteData stores it: lowercase text.
    var lowercased: String {
        uuidString.lowercased()
    }
}

extension String {
    /// The name, quoted for SQL.
    var quoted: String {
        quotedDatabaseIdentifier
    }
}
