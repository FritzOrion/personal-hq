import Foundation
import GRDB
import SQLiteData
import Sealing
import Testing

@testable import Persistence

@Suite("Opening Atrium's database")
final class AtriumDatabaseTests {
    let folder: URL
    let file: URL

    init() throws {
        folder = FileManager.default.temporaryDirectory
            .appending(path: "AtriumDatabaseTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        file = folder.appending(path: "Atrium.sqlite")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: folder)
    }

    /// Opens the database at `file`, as the app does.
    private func openLive(
        keys: SealingKeys = SealingKeys(),
        migrator: DatabaseMigrator = DatabaseMigrator(),
        mirror: SealedMirror = SealedMirror([])
    ) throws -> any DatabaseWriter {
        try withDependencies {
            $0.context = .live
        } operation: {
            try AtriumDatabase.open(at: file, keys: keys, migrator: migrator, mirror: mirror)
        }
    }

    @Test("The app's database is the file it names, and each migration runs once")
    func opensTheFile() throws {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("Create things") { db in
            try db.execute(sql: #"CREATE TABLE "things" ("id" INTEGER PRIMARY KEY)"#)
            try db.execute(sql: #"INSERT INTO "things" DEFAULT VALUES"#)
        }
        _ = try openLive(migrator: migrator)
        let database = try openLive(migrator: migrator)

        #expect(database.path == file.path(percentEncoded: false))
        #expect(try database.read { try Int.fetchOne($0, sql: #"SELECT count(*) FROM "things""#) } == 1)
    }

    @Test("Tests and previews get a temporary database, never the file", arguments: [DependencyContext.test, .preview])
    func temporaryElsewhere(context: DependencyContext) throws {
        let database = try withDependencies {
            $0.context = context
        } operation: {
            try AtriumDatabase.open(
                at: file, keys: SealingKeys(), migrator: DatabaseMigrator(), mirror: SealedMirror([]))
        }
        #expect(database.path != file.path(percentEncoded: false))
        #expect(!FileManager.default.fileExists(atPath: file.path(percentEncoded: false)))
    }

    @Test("Rows that waited for the key open once the key manager finds it, after the database opens")
    func opensWaitingRows() async throws {
        let keyring = Keyring(current: .generate())
        let list = UUID()
        let address = try FieldAddress(table: "sealedLists", column: "title", row: list)
        let title = try keyring.seal(.text("Groceries"), at: address)
        do {
            let database = try openLive(migrator: MirrorFixture.migrator, mirror: MirrorFixture.mirror)
            try await database.write { db in
                try WriteOrigin.$isSyncing.withValue(true) {
                    try db.execute(
                        sql: #"INSERT INTO "sealedLists" ("id", "title") VALUES (?, ?)"#,
                        arguments: [list.lowercased, title]
                    )
                }
            }
            #expect(try await database.read { try Int.fetchOne($0, sql: #"SELECT count(*) FROM "lists""#) } == 0)
            #expect(try await database.read { try Int.fetchOne($0, sql: #"SELECT count(*) FROM "unopenedRows""#) } == 1)
        }

        // At the next launch the database opens first, and the rows still wait.
        let keys = SealingKeys()
        let database = try openLive(keys: keys, migrator: MirrorFixture.migrator, mirror: MirrorFixture.mirror)
        #expect(try await database.read { try Int.fetchOne($0, sql: #"SELECT count(*) FROM "unopenedRows""#) } == 1)

        // Then the key manager finds the key and opens them in the background.
        let manager = KeyManager(
            store: InMemoryKeyStore([StoredKey(key: keyring.current, madeAt: Date())]),
            database: database, keys: keys, mirror: MirrorFixture.mirror)
        try await manager.refresh()
        await manager.waitUntilWaitingRowsOpened()

        #expect(
            try await database.read { try String.fetchOne($0, sql: #"SELECT "title" FROM "lists""#) } == "Groceries")
        #expect(try await database.read { try Int.fetchOne($0, sql: #"SELECT count(*) FROM "unopenedRows""#) } == 0)
    }

    @Test("A schema that doesn't match its synced tables' descriptions stops the database opening")
    func checksTheSchema() throws {
        #expect(throws: SyncSchemaError.missingTable("lists")) {
            try openLive(mirror: MirrorFixture.mirror)
        }
    }

    @Test("A view that an older Atrium made is replaced, and one that's up to date is left alone")
    func updatesViews() throws {
        let keys = SealingKeys(Keyring(current: .generate()))
        let list = UUID()
        var old = MirrorFixture.mirror.tables
        old[1] = SyncedTable("tasks", sealing: ["title", "isDone"], refersTo: ["listID": "lists"])
        let oldDatabase = try openLive(keys: keys, migrator: MirrorFixture.migrator, mirror: SealedMirror(old))
        try oldDatabase.write { db in
            try db.execute(sql: #"INSERT INTO "lists" ("id") VALUES (?)"#, arguments: [list.lowercased])
            try db.execute(sql: #"INSERT INTO "tasks" ("listID") VALUES (?)"#, arguments: [list.lowercased])
            try SealedMirror(old).moveToTrash([SyncedItem("lists", list)], in: db)
        }
        #expect(try oldDatabase.read { try Row.fetchAll($0, sql: #"SELECT * FROM "visibleTasks""#) }.count == 1)

        // The new version says that a task belongs to its list, and gives tasks a color.
        var new = MirrorFixture.mirror.tables
        new[1] = SyncedTable("tasks", sealing: ["title", "isDone", "color"], belongsTo: ["listID": "lists"])
        var migrator = MirrorFixture.migrator
        migrator.registerMigration("Add colors") { db in
            try db.execute(sql: #"ALTER TABLE "tasks" ADD COLUMN "color" TEXT"#)
            try db.execute(sql: #"ALTER TABLE "sealedTasks" ADD COLUMN "color" TEXT"#)
        }
        let newDatabase = try openLive(keys: keys, migrator: migrator, mirror: SealedMirror(new))
        #expect(try newDatabase.read { try Row.fetchAll($0, sql: #"SELECT "color" FROM "visibleTasks""#) }.isEmpty)

        let version = try newDatabase.read { try Int.fetchOne($0, sql: "PRAGMA schema_version") }
        let reopened = try openLive(keys: keys, migrator: migrator, mirror: SealedMirror(new))
        #expect(try reopened.read { try Int.fetchOne($0, sql: "PRAGMA schema_version") } == version)
    }

    @Test("A database from before the change log keeps its rows, and records edits and erases of them from then on")
    func updatesChangeLog() throws {
        let keys = SealingKeys(Keyring(current: .generate()))
        let (list, task, erased, waiting) = (UUID(), UUID(), UUID(), UUID())
        // What an older Atrium left: a list with a task in it, a list that was erased and one that waits.
        do {
            let old = try DatabaseQueue(
                path: file.path(percentEncoded: false), configuration: AtriumDatabase.configuration(keys: keys))
            try AtriumDatabase.persistenceMigrator.migrate(old, upTo: "Persistence: create erasedRows")
            try MirrorFixture.migrator.migrate(old)
            try old.write { db in
                try db.execute(sql: #"INSERT INTO "lists" ("id") VALUES (?)"#, arguments: [list.lowercased])
                try db.execute(sql: #"INSERT INTO "sealedLists" ("id") VALUES (?)"#, arguments: [list.lowercased])
                for table in ["tasks", "sealedTasks"] {
                    try db.execute(
                        sql: #"INSERT INTO \#(table.quoted) ("id", "listID") VALUES (?, ?)"#,
                        arguments: [task.lowercased, list.lowercased])
                }
                for (table, id) in [("erasedRows", erased), ("unopenedRows", waiting)] {
                    try db.execute(
                        sql: #"INSERT INTO \#(table.quoted) VALUES ('sealedLists', ?)"#, arguments: [id.lowercased])
                }
            }
        }

        let database = try openLive(keys: keys, migrator: MirrorFixture.migrator, mirror: MirrorFixture.mirror)

        func erases() throws -> [Row] {
            try database.read { try Row.fetchAll($0, sql: #"SELECT * FROM "erasedRows""#) }
        }
        let before: Row = ["tableName": "sealedLists", "id": erased.lowercased, "time": "", "seen": "{}", "state": 0]
        #expect(try erases() == [before])
        #expect(try database.read { try Row.fetchAll($0, sql: #"SELECT * FROM "unopenedRows""#) }.count == 1)

        try database.write { db in
            try db.execute(sql: #"UPDATE "lists" SET "title" = 'Groceries'"#)
        }
        let edits = try database.read { try Row.fetchAll($0, sql: #"SELECT * FROM "versions""#) }
        #expect(edits.map { $0["columnName"] as String } == ["title"])
        #expect(edits.map { $0["base"] as String } == [""])

        try database.write { db in
            try MirrorFixture.mirror.moveToTrash([SyncedItem("lists", list)], in: db)
            try MirrorFixture.mirror.erase([SyncedItem("lists", list)], in: db)
        }
        #expect(try Set(erases().map { $0["id"] as String }) == Set([erased, list, task].map(\.lowercased)))
    }

    @Test("Each time the database opens, its connections share new random digits for their edit times")
    func randomDigits() async throws {
        var digits: [Set<Substring>] = []
        for _ in 0..<2 {
            let database = try openLive()
            let sql = "SELECT atrium_edit_time('')"
            let written = try await database.write { try String.fetchOne($0, sql: sql) }
            // Reads run at the same time, so they use several of the pool's connections.
            let times = try await withThrowingTaskGroup(of: String?.self) { group in
                for _ in 0..<8 { group.addTask { try await database.read { try String.fetchOne($0, sql: sql) } } }
                return try await group.reduce(into: [written]) { $0.append($1) }
            }
            #expect(times.count == 9)
            digits.append(Set(try times.map { try #require($0).suffix(16) }))
        }
        #expect(digits.map(\.count) == [1, 1])
        #expect(digits[0] != digits[1])
    }

    @Test("Every connection can seal and open, and sees a key that arrives later")
    func everyConnection() async throws {
        let keys = SealingKeys()
        let database = try openLive(keys: keys)
        let row = UUID()
        let keyring = Keyring(current: .generate())
        let sealed = try keyring.seal(.text("Hello"), at: FieldAddress(table: "sealedNotes", column: "title", row: row))
        let openSQL = "SELECT atrium_open(?, 'sealedNotes', 'title', ?)"

        #expect(
            try await database.read { try String.fetchOne($0, sql: openSQL, arguments: [sealed, row.uuidString]) }
                == nil)
        await #expect(throws: DatabaseError.self) {
            try await database.write { db in
                try db.execute(sql: "SELECT atrium_seal('Hi', 'sealedNotes', 'title', ?)", arguments: [row.uuidString])
            }
        }

        keys.update(keyring)
        // Reads run at the same time, so they use several of the pool's connections.
        try await withThrowingTaskGroup(of: String?.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    try await database.read {
                        try String.fetchOne($0, sql: openSQL, arguments: [sealed, row.uuidString])
                    }
                }
            }
            for try await opened in group {
                #expect(opened == "Hello")
            }
        }
        let sealedByWriter = try await database.write { db in
            try String.fetchOne(
                db, sql: "SELECT atrium_seal('Hi', 'sealedNotes', 'title', ?)", arguments: [row.uuidString])
        }
        #expect(sealedByWriter?.hasPrefix("hq1.\(keyring.current.id).") == true)
    }

    @Test("Statements on many connections stay correct while the keys change")
    func keysChangeUnderLoad() async throws {
        let keyring = Keyring(current: .generate())
        let keys = SealingKeys(keyring)
        let database = try openLive(keys: keys)
        let row = UUID()
        let sealed = try keyring.seal(.text("Hello"), at: FieldAddress(table: "sealedNotes", column: "title", row: row))

        let results = try await withThrowingTaskGroup(of: [String?].self) { group in
            group.addTask {
                for _ in 0..<2_000 {
                    keys.update(nil)
                    keys.update(keyring)
                }
                return []
            }
            for _ in 0..<4 {
                group.addTask {
                    var opened: [String?] = []
                    for _ in 0..<250 {
                        opened.append(
                            try await database.read { db in
                                try String.fetchOne(
                                    db, sql: "SELECT atrium_open(?, 'sealedNotes', 'title', ?)",
                                    arguments: [sealed, row.uuidString])
                            }
                        )
                    }
                    return opened
                }
            }
            return try await group.reduce(into: []) { $0 += $1 }
        }
        #expect(results.count == 1_000)
        #expect(results.allSatisfy { $0 == nil || $0 == "Hello" })
    }
}
