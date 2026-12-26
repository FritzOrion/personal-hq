import Foundation
import GRDB
import Testing

@testable import Persistence

@Suite("Checking synced tables against the database")
struct MirrorSchemaTests {
    @Test("A schema that follows the rules passes, and gets eleven triggers for each synced table")
    func valid() throws {
        let database = try check(SchemaCase.lists, SchemaCase.tasks, against: SchemaCase.validSQL)
        let triggers = try database.read { db in
            try String.fetchAll(db, sql: #"SELECT "name" FROM "sqlite_temp_schema" WHERE "type" = 'trigger'"#)
        }
        let onPlaintext = [
            "keepID", "refuseDelete", "sealInsert", "sealUpdate", "sealDelete", "openedInsert", "openedUpdate",
        ]
        let onSealed = ["openInsert", "openUpdate", "erase", "comeBack"]
        let expected = ["lists", "tasks"].flatMap { table in
            onPlaintext.map { "atrium_\(table)_\($0)" }
                + onSealed.map { "atrium_\(SyncedTable.sealedName(of: table))_\($0)" }
        }
        #expect(triggers.sorted() == expected.sorted())
    }

    @Test("A schema that doesn't match its descriptions stops Atrium opening the database", arguments: SchemaCase.all)
    func invalid(_ schema: SchemaCase) throws {
        #expect(schema.sql != SchemaCase.validSQL || schema.tables != [SchemaCase.lists, SchemaCase.tasks])
        #expect(throws: schema.error) {
            try check(schema.tables, against: schema.sql)
        }
    }

    @Test(
        "Without its lists of waiting rows and erased rows, and its change log, Atrium won't start",
        arguments: ["unopenedRows", "erasedRows", "versions"]
    )
    func missingList(list: String) throws {
        let database = try DatabaseQueue(configuration: AtriumDatabase.configuration(keys: SealingKeys()))
        try AtriumDatabase.persistenceMigrator.migrate(database)
        try database.write { try $0.execute(sql: #"\#(SchemaCase.validSQL) DROP TABLE "\#(list)""#) }
        #expect(throws: SyncSchemaError.missingTable(list)) {
            try database.write { try SealedMirror([SchemaCase.lists, SchemaCase.tasks]).install(in: $0) }
        }
    }

    @Test("A column may be named like a keyword, in quotes")
    func keywordNames() throws {
        let sql = """
            CREATE TABLE "lists" (
                "id" TEXT PRIMARY KEY NOT NULL, "check" TEXT DEFAULT 'CHECK (x)', "deletedAt" TEXT
            ) STRICT;
            CREATE TABLE "sealedLists" ("id" TEXT PRIMARY KEY NOT NULL, "check" TEXT, "deletedAt" TEXT) STRICT;
            """
        try check(SyncedTable("lists", sealing: ["check"]), against: sql)
    }

    @Test(
        "A foreign key may name its parent in another case, and leave out the parent's key",
        arguments: [#"REFERENCES "Lists""#, #"REFERENCES lists("ID")"#]
    )
    func referenceSpelling(spelling: String) throws {
        let sql = SchemaCase.validSQL
            .replacingOccurrences(of: #"REFERENCES "lists"("id")"#, with: spelling)
        #expect(sql != SchemaCase.validSQL)
        try check(SchemaCase.lists, SchemaCase.tasks, against: sql)
    }

    @Test("A table that doesn't sync may refer to a synced one, if nothing stops the synced row being deleted")
    func localTables() throws {
        let sql = """
            CREATE TABLE "reminders" (
                "id" INTEGER PRIMARY KEY,
                "taskID" TEXT NOT NULL REFERENCES "tasks"("id") ON DELETE CASCADE,
                "afterID" INTEGER REFERENCES "reminders"("id") ON DELETE CASCADE,
                "soundID" INTEGER REFERENCES "sounds"("id") ON DELETE RESTRICT
            );
            CREATE TABLE "sounds" ("id" INTEGER PRIMARY KEY);
            CREATE TABLE "recentLists" ("listID" TEXT REFERENCES "lists"("id") ON DELETE SET NULL);
            """
        try check(SchemaCase.lists, SchemaCase.tasks, against: SchemaCase.validSQL + sql)
    }

    @Test("An error names the table and column it's about")
    func descriptions() {
        #expect(SyncSchemaError.checkConstraint(table: "tasks").description == "tasks has a CHECK constraint")
        #expect(
            SyncSchemaError.defaultDoesntFit(table: "tasks", column: "isDone").description
                == "tasks.isDone's default isn't a value the column takes"
        )
        #expect(
            SyncSchemaError.columnsDontMatch(table: "tasks", missing: ["title"], extra: ["note"]).description
                == #"tasks's columns don't match its description: missing ["title"], extra ["note"]"#
        )
    }

    // MARK: - Helpers

    /// A new database with Atrium's own tables and `sql`'s, after checking `tables` against it.
    @discardableResult
    private func check(_ tables: SyncedTable..., against sql: String) throws -> DatabaseQueue {
        try check(tables, against: sql)
    }

    @discardableResult
    private func check(_ tables: [SyncedTable], against sql: String) throws -> DatabaseQueue {
        let database = try DatabaseQueue(configuration: AtriumDatabase.configuration(keys: SealingKeys()))
        try AtriumDatabase.persistenceMigrator.migrate(database)
        try database.write { db in
            try db.execute(sql: sql)
            try SealedMirror(tables).install(in: db)
        }
        return database
    }
}

/// A schema that breaks one of Atrium's rules for synced tables, and the error it gives.
struct SchemaCase: Sendable, CustomTestStringConvertible {
    let label: String
    let sql: String
    let tables: [SyncedTable]
    let error: SyncSchemaError

    var testDescription: String { label }

    /// `validSQL` with `original` replaced or `extra` added, described as `lists` and `tasks` unless `tables` says
    /// otherwise.
    init(
        _ label: String,
        replacing original: String = "",
        with replacement: String = "",
        adding extra: String = "",
        tables: [SyncedTable] = [lists, tasks],
        _ error: SyncSchemaError
    ) {
        self.label = label
        let sql = original.isEmpty ? Self.validSQL : Self.validSQL.replacingOccurrences(of: original, with: replacement)
        self.sql = sql + extra
        self.tables = tables
        self.error = error
    }

    /// Lists and their tasks, following every rule. Each case changes one thing.
    static let validSQL = """
        CREATE TABLE "lists" ("id" TEXT PRIMARY KEY NOT NULL, "deletedAt" TEXT, "title" TEXT NOT NULL DEFAULT '') STRICT;
        CREATE TABLE "sealedLists" ("id" TEXT PRIMARY KEY NOT NULL, "deletedAt" TEXT, "title" TEXT) STRICT;
        CREATE TABLE "tasks" (
            "id" TEXT PRIMARY KEY NOT NULL,
            "deletedAt" TEXT,
            "listID" TEXT REFERENCES "lists"("id") ON DELETE SET NULL,
            "isDone" INTEGER NOT NULL DEFAULT 0
        ) STRICT;
        CREATE INDEX "tasks_listID" ON "tasks"("listID");
        CREATE TABLE "sealedTasks" (
            "id" TEXT PRIMARY KEY NOT NULL,
            "deletedAt" TEXT,
            "listID" TEXT,
            "isDone" TEXT
        ) STRICT;
        """
    static let lists = SyncedTable("lists", sealing: ["title"])
    static let tasks = SyncedTable("tasks", sealing: ["isDone"], belongsTo: ["listID": "lists"])

    static let all = badDescriptions + badTables + badColumns + badReferences

    /// Descriptions that are wrong on their own.
    static let badDescriptions = [
        SchemaCase(
            "a table name with a space",
            tables: [SyncedTable("my lists", sealing: ["title"])],
            .invalidName("my lists")
        ),
        SchemaCase(
            "a column name with a quote",
            tables: [SyncedTable("lists", sealing: [#"ti"tle"#])],
            .invalidName(#"ti"tle"#)
        ),
        SchemaCase(
            "a reference name that isn't plain",
            tables: [lists, SyncedTable("tasks", sealing: ["isDone"], belongsTo: ["list ID": "lists"])],
            .invalidName("list ID")
        ),
        SchemaCase(
            "a table described twice",
            tables: [lists, tasks, lists],
            .duplicateTable("lists")
        ),
        SchemaCase(
            "a table described twice, in another case",
            tables: [lists, SyncedTable("Lists", sealing: ["title"])],
            .duplicateTable("Lists")
        ),
        SchemaCase(
            "a table named like another's sealed table",
            tables: [lists, SyncedTable("sealedLists", sealing: ["title"])],
            .duplicateTable("sealedLists")
        ),
        SchemaCase(
            "a table named like another's view",
            tables: [lists, SyncedTable("visibleLists", sealing: ["title"])],
            .duplicateTable("visibleLists")
        ),
        SchemaCase(
            "a column described twice",
            tables: [SyncedTable("lists", sealing: ["title", "Title"])],
            .duplicateColumn(table: "lists", column: "Title")
        ),
        SchemaCase(
            "the ID described as a sealed column",
            tables: [SyncedTable("lists", sealing: ["id", "title"])],
            .duplicateColumn(table: "lists", column: "id")
        ),
        SchemaCase(
            "a reference that's also a sealed column",
            tables: [lists, SyncedTable("tasks", sealing: ["listID"], belongsTo: ["listID": "lists"])],
            .duplicateColumn(table: "tasks", column: "listID")
        ),
        SchemaCase(
            "a description that names deletedAt",
            tables: [SyncedTable("lists", sealing: ["title", "deletedAt"])],
            .duplicateColumn(table: "lists", column: "deletedAt")
        ),
        SchemaCase(
            "a reference named deletedAt",
            tables: [lists, SyncedTable("tasks", sealing: ["isDone"], refersTo: ["deletedAt": "lists"])],
            .duplicateColumn(table: "tasks", column: "deletedAt")
        ),
        SchemaCase(
            "a reference that both belongs and refers",
            tables: [
                lists,
                SyncedTable(
                    "tasks", sealing: ["isDone"], belongsTo: ["listID": "lists"], refersTo: ["listID": "lists"]),
            ],
            .duplicateColumn(table: "tasks", column: "listID")
        ),
        SchemaCase(
            "a child described before its parent",
            tables: [tasks, lists],
            .parentNotDescribedFirst(table: "tasks", column: "listID", parent: "lists")
        ),
        SchemaCase(
            "a table that refers to itself",
            tables: [SyncedTable("lists", sealing: ["title"], belongsTo: ["parentID": "lists"])],
            .parentNotDescribedFirst(table: "lists", column: "parentID", parent: "lists")
        ),
        SchemaCase(
            "a reference that spells its parent in another case",
            tables: [lists, SyncedTable("tasks", sealing: ["isDone"], belongsTo: ["listID": "Lists"])],
            .parentNotDescribedFirst(table: "tasks", column: "listID", parent: "Lists")
        ),
        SchemaCase(
            "a reference to a sealed table",
            tables: [lists, SyncedTable("tasks", sealing: ["isDone"], belongsTo: ["listID": "sealedLists"])],
            .parentNotDescribedFirst(table: "tasks", column: "listID", parent: "sealedLists")
        ),
    ]

    static let badTables = [
        SchemaCase(
            "a described table that doesn't exist",
            tables: [lists, tasks, SyncedTable("notes", sealing: ["body"])],
            .missingTable("notes")
        ),
        SchemaCase(
            "a sealed table that doesn't exist",
            replacing: #"CREATE TABLE "sealedLists""#,
            with: #"CREATE TABLE "otherLists""#,
            .missingTable("sealedLists")
        ),
        SchemaCase(
            "a plaintext table that isn't STRICT",
            replacing: #""title" TEXT NOT NULL DEFAULT '') STRICT;"#,
            with: #""title" TEXT NOT NULL DEFAULT '');"#,
            .notStrict("lists")
        ),
        SchemaCase(
            "a sealed table that isn't STRICT",
            replacing: #""title" TEXT) STRICT;"#,
            with: #""title" TEXT);"#,
            .notStrict("sealedLists")
        ),
        SchemaCase(
            "a CHECK on a plaintext column",
            replacing: #""isDone" INTEGER NOT NULL DEFAULT 0"#,
            with: #""isDone" INTEGER NOT NULL DEFAULT 0 CHECK ("isDone" IN (0, 1))"#,
            .checkConstraint(table: "tasks")
        ),
        SchemaCase(
            "a CHECK on a plaintext table",
            replacing: #""isDone" INTEGER NOT NULL DEFAULT 0"#,
            with: #""isDone" INTEGER NOT NULL DEFAULT 0, CONSTRAINT "done" check ("isDone" >= 0)"#,
            .checkConstraint(table: "tasks")
        ),
        SchemaCase(
            "a CHECK on a sealed table",
            replacing: #""title" TEXT) STRICT;"#,
            with: #""title" TEXT CHECK (length("title") > 0)) STRICT;"#,
            .checkConstraint(table: "sealedLists")
        ),
        SchemaCase(
            "an undescribed sealed table",
            replacing: #"CREATE TABLE "lists""#,
            with: #"CREATE TABLE "sealedThings" ("id" TEXT PRIMARY KEY) STRICT; CREATE TABLE "lists""#,
            .undescribedSealedTable("sealedThings")
        ),
        SchemaCase(
            "an undescribed sealed table, in another case",
            replacing: #"CREATE TABLE "lists""#,
            with: #"CREATE TABLE "SealedThings" ("id" TEXT PRIMARY KEY) STRICT; CREATE TABLE "lists""#,
            .undescribedSealedTable("SealedThings")
        ),
    ]

    static let badColumns = [
        SchemaCase(
            "an extra plaintext column",
            replacing: #""title" TEXT NOT NULL DEFAULT '') STRICT;"#,
            with: #""title" TEXT NOT NULL DEFAULT '', "color" TEXT) STRICT;"#,
            .columnsDontMatch(table: "lists", missing: [], extra: ["color"])
        ),
        SchemaCase(
            "a sealed column that's missing",
            replacing: #""title" TEXT) STRICT;"#,
            with: #""name" TEXT) STRICT;"#,
            .columnsDontMatch(table: "sealedLists", missing: ["title"], extra: ["name"])
        ),
        SchemaCase(
            "a plaintext table with no deletedAt",
            replacing: #""deletedAt" TEXT, "title" TEXT NOT NULL"#,
            with: #""title" TEXT NOT NULL"#,
            .columnsDontMatch(table: "lists", missing: ["deletedAt"], extra: [])
        ),
        SchemaCase(
            "a sealed table with no deletedAt",
            replacing: #""deletedAt" TEXT, "title" TEXT) STRICT;"#,
            with: #""title" TEXT) STRICT;"#,
            .columnsDontMatch(table: "sealedLists", missing: ["deletedAt"], extra: [])
        ),
        SchemaCase(
            "a plaintext deletedAt that isn't text",
            replacing: #""deletedAt" TEXT, "title" TEXT NOT NULL"#,
            with: #""deletedAt" REAL, "title" TEXT NOT NULL"#,
            .invalidDeletedAt(table: "lists")
        ),
        SchemaCase(
            "a plaintext deletedAt that can't be NULL",
            replacing: #""deletedAt" TEXT, "title" TEXT NOT NULL"#,
            with: #""deletedAt" TEXT NOT NULL DEFAULT '', "title" TEXT NOT NULL"#,
            .invalidDeletedAt(table: "lists")
        ),
        SchemaCase(
            "a plaintext deletedAt with a default",
            replacing: #""deletedAt" TEXT, "title" TEXT NOT NULL"#,
            with: #""deletedAt" TEXT DEFAULT CURRENT_TIMESTAMP, "title" TEXT NOT NULL"#,
            .invalidDeletedAt(table: "lists")
        ),
        SchemaCase(
            "a sealed deletedAt that can't be NULL",
            replacing: #""deletedAt" TEXT, "title" TEXT) STRICT;"#,
            with: #""deletedAt" TEXT NOT NULL, "title" TEXT) STRICT;"#,
            .invalidSealedColumn(table: "sealedLists", column: "deletedAt")
        ),
        SchemaCase(
            "a generated column",
            replacing: #""title" TEXT NOT NULL DEFAULT '') STRICT;"#,
            with: #""title" TEXT NOT NULL DEFAULT '', "upper" TEXT AS (upper("title"))) STRICT;"#,
            .columnsDontMatch(table: "lists", missing: [], extra: ["upper"])
        ),
        SchemaCase(
            "an ID that isn't text",
            replacing: #""lists" ("id" TEXT PRIMARY KEY NOT NULL"#,
            with: #""lists" ("id" INTEGER PRIMARY KEY NOT NULL"#,
            .invalidPrimaryKey(table: "lists")
        ),
        SchemaCase(
            "a primary key on another column",
            replacing: #""sealedLists" ("id" TEXT PRIMARY KEY NOT NULL, "deletedAt" TEXT, "title" TEXT)"#,
            with: #""sealedLists" ("id" TEXT NOT NULL, "deletedAt" TEXT, "title" TEXT PRIMARY KEY)"#,
            .invalidPrimaryKey(table: "sealedLists")
        ),
        SchemaCase(
            "a primary key of two columns",
            replacing: #""lists" ("id" TEXT PRIMARY KEY NOT NULL, "deletedAt" TEXT, "title" TEXT NOT NULL DEFAULT '')"#,
            with: """
                "lists" (
                    "id" TEXT NOT NULL, "deletedAt" TEXT, "title" TEXT NOT NULL DEFAULT '', PRIMARY KEY ("id", "title")
                )
                """,
            .invalidPrimaryKey(table: "lists")
        ),
        SchemaCase(
            "a UNIQUE column",
            replacing: #""title" TEXT NOT NULL DEFAULT ''"#,
            with: #""title" TEXT NOT NULL DEFAULT '' UNIQUE"#,
            .uniquenessConstraint(table: "lists")
        ),
        SchemaCase(
            "a unique index",
            replacing: #""title" TEXT) STRICT;"#,
            with: #""title" TEXT) STRICT; CREATE UNIQUE INDEX "sealedListsTitle" ON "sealedLists"("title");"#,
            .uniquenessConstraint(table: "sealedLists")
        ),
        SchemaCase(
            "a NOT NULL column with no default",
            replacing: #""isDone" INTEGER NOT NULL DEFAULT 0"#,
            with: #""isDone" INTEGER NOT NULL"#,
            .noDefault(table: "tasks", column: "isDone")
        ),
        SchemaCase(
            "a default of the wrong type",
            replacing: #""isDone" INTEGER NOT NULL DEFAULT 0"#,
            with: #""isDone" INTEGER NOT NULL DEFAULT 'no'"#,
            .defaultDoesntFit(table: "tasks", column: "isDone")
        ),
        SchemaCase(
            "a default that's NULL in a NOT NULL column",
            replacing: #""isDone" INTEGER NOT NULL DEFAULT 0"#,
            with: #""isDone" INTEGER NOT NULL DEFAULT (1 + NULL)"#,
            .defaultDoesntFit(table: "tasks", column: "isDone")
        ),
        SchemaCase(
            "a sealed column that isn't text",
            replacing: #""isDone" TEXT"#,
            with: #""isDone" BLOB"#,
            .invalidSealedColumn(table: "sealedTasks", column: "isDone")
        ),
        SchemaCase(
            "a sealed column that can't be NULL",
            replacing: #""isDone" TEXT"#,
            with: #""isDone" TEXT NOT NULL"#,
            .invalidSealedColumn(table: "sealedTasks", column: "isDone")
        ),
        SchemaCase(
            "a sealed column with a default",
            replacing: #""isDone" TEXT"#,
            with: #""isDone" TEXT DEFAULT ''"#,
            .invalidSealedColumn(table: "sealedTasks", column: "isDone")
        ),
    ]

    static let badReferences = [
        SchemaCase(
            "a reference with no index",
            replacing: #"CREATE INDEX "tasks_listID" ON "tasks"("listID");"#,
            .unindexedReference(table: "tasks", column: "listID")
        ),
        SchemaCase(
            "a reference that comes second in its index",
            replacing: #"ON "tasks"("listID")"#,
            with: #"ON "tasks"("isDone", "listID")"#,
            .unindexedReference(table: "tasks", column: "listID")
        ),
        SchemaCase(
            "a reference whose index leaves out some rows",
            replacing: #"ON "tasks"("listID")"#,
            with: #"ON "tasks"("listID") WHERE "isDone" = 0"#,
            .unindexedReference(table: "tasks", column: "listID")
        ),
        SchemaCase(
            "a reference that isn't text",
            replacing: #""listID" TEXT REFERENCES"#,
            with: #""listID" BLOB REFERENCES"#,
            .invalidReference(table: "tasks", column: "listID")
        ),
        SchemaCase(
            "a reference that can't be NULL",
            replacing: #""listID" TEXT REFERENCES"#,
            with: #""listID" TEXT NOT NULL REFERENCES"#,
            .invalidReference(table: "tasks", column: "listID")
        ),
        SchemaCase(
            "a reference with a default",
            replacing: #""listID" TEXT REFERENCES"#,
            with: #""listID" TEXT DEFAULT 'inbox' REFERENCES"#,
            .invalidReference(table: "tasks", column: "listID")
        ),
        SchemaCase(
            "a reference with no foreign key",
            replacing: #""listID" TEXT REFERENCES "lists"("id") ON DELETE SET NULL"#,
            with: #""listID" TEXT"#,
            .invalidReference(table: "tasks", column: "listID")
        ),
        SchemaCase(
            "a reference that's deleted with its parent",
            replacing: "ON DELETE SET NULL",
            with: "ON DELETE CASCADE",
            .invalidReference(table: "tasks", column: "listID")
        ),
        SchemaCase(
            "a reference that stops its parent being deleted",
            replacing: " ON DELETE SET NULL",
            with: "",
            .invalidReference(table: "tasks", column: "listID")
        ),
        SchemaCase(
            "a reference to another column of its parent",
            replacing: #"REFERENCES "lists"("id")"#,
            with: #"REFERENCES "lists"("title")"#,
            .invalidReference(table: "tasks", column: "listID")
        ),
        SchemaCase(
            "a reference with two foreign keys",
            replacing: #""isDone" INTEGER NOT NULL DEFAULT 0"#,
            with: #""isDone" INTEGER NOT NULL DEFAULT 0, FOREIGN KEY ("listID") REFERENCES "lists" ON DELETE SET NULL"#,
            .invalidReference(table: "tasks", column: "listID")
        ),
        SchemaCase(
            "a foreign key on a sealed column",
            replacing: #""isDone" INTEGER NOT NULL DEFAULT 0"#,
            with: #""isDone" INTEGER NOT NULL DEFAULT 0 REFERENCES "lists"("id") ON DELETE SET NULL"#,
            .undescribedForeignKey(table: "tasks", column: "isDone")
        ),
        SchemaCase(
            "a sealed table's reference that isn't text",
            replacing: #""listID" TEXT,"#,
            with: #""listID" BLOB,"#,
            .invalidSealedColumn(table: "sealedTasks", column: "listID")
        ),
        SchemaCase(
            "a sealed table's reference that can't be NULL",
            replacing: #""listID" TEXT,"#,
            with: #""listID" TEXT NOT NULL,"#,
            .invalidSealedColumn(table: "sealedTasks", column: "listID")
        ),
        SchemaCase(
            "a sealed table's reference with a foreign key",
            replacing: #""listID" TEXT,"#,
            with: #""listID" TEXT REFERENCES "sealedLists"("id") ON DELETE SET NULL,"#,
            .sealedForeignKey(table: "sealedTasks", column: "listID")
        ),
        SchemaCase(
            "a sealed table with a foreign key on another column",
            replacing: #""isDone" TEXT"#,
            with: #""isDone" TEXT REFERENCES "lists"("id")"#,
            .sealedForeignKey(table: "sealedTasks", column: "isDone")
        ),
        SchemaCase(
            "a table that doesn't sync, whose foreign key stops a synced row being deleted",
            adding: #"CREATE TABLE "reminders" ("taskID" TEXT REFERENCES "Tasks"("id"));"#,
            .blockingForeignKey(table: "reminders", column: "taskID")
        ),
        SchemaCase(
            "a table that doesn't sync, whose foreign key clears a column that can't be NULL",
            adding: #"CREATE TABLE "reminders" ("taskID" TEXT NOT NULL REFERENCES "tasks"("id") ON DELETE SET NULL);"#,
            .blockingForeignKey(table: "reminders", column: "taskID")
        ),
        SchemaCase(
            "a table that doesn't sync, whose foreign key stops a sealed row being deleted",
            adding: #"CREATE TABLE "uploads" ("taskID" TEXT REFERENCES "sealedTasks"("id") ON DELETE RESTRICT);"#,
            .blockingForeignKey(table: "uploads", column: "taskID")
        ),
        SchemaCase(
            "a foreign key that stops a row being deleted along with a synced one",
            adding: """
                CREATE TABLE "sounds" ("reminderID" INTEGER REFERENCES "reminders"("id"));
                CREATE TABLE "reminders" (
                    "id" INTEGER PRIMARY KEY, "taskID" TEXT REFERENCES "tasks"("id") ON DELETE CASCADE
                );
                """,
            .blockingForeignKey(table: "sounds", column: "reminderID")
        ),
    ]
}

@Suite("Finding CHECK constraints in a table's SQL")
struct CreateTableSQLTests {
    @Test(
        "CHECK as a keyword counts",
        arguments: [
            #"CREATE TABLE t ("n" INTEGER CHECK ("n" > 0))"#,
            #"CREATE TABLE t (n INTEGER, CONSTRAINT positive check(n > 0))"#,
            "CREATE TABLE t (n INTEGER,\nCheck\t(n > 0))",
            // After each kind of text that's skipped, so each must end where SQLite ends it.
            #"CREATE TABLE t ("it's" TEXT, n INTEGER CHECK (n > 0))"#,
            "CREATE TABLE t (n TEXT DEFAULT 'it''s' CHECK (n <> ''))",
            "CREATE TABLE t ([n] TEXT, `m` TEXT CHECK (m <> ''))",
            "CREATE TABLE t (n INTEGER -- positive\nCHECK (n > 0))",
            "CREATE TABLE t (n INTEGER /* 2 * 3 */ CHECK (n > 0))",
        ]
    )
    func check(sql: String) {
        #expect(CreateTableSQL.hasCheckConstraint(sql))
    }

    @Test(
        "CHECK in quotes, in a comment or inside a longer word doesn't count",
        arguments: [
            #"CREATE TABLE t ("check" TEXT)"#,
            "CREATE TABLE t ([check] TEXT, `check` TEXT)",
            #"CREATE TABLE t (n TEXT DEFAULT 'CHECK (n > 0)')"#,
            #"CREATE TABLE t (n TEXT DEFAULT 'it''s CHECK')"#,
            #"CREATE TABLE t ("say ""check""" TEXT)"#,
            "CREATE TABLE t (n TEXT) -- CHECK (n > 0)",
            "CREATE TABLE t (n /* CHECK (n > 0) */ TEXT)",
            "CREATE TABLE t (n /* 2 * 3, CHECK (n > 0) */ TEXT)",
            "CREATE TABLE t (isChecked INTEGER, checks TEXT, check_1 TEXT, é_check TEXT)",
            "CREATE TABLE t (n TEXT DEFAULT 'unterminated CHECK",
        ]
    )
    func noCheck(sql: String) {
        #expect(!CreateTableSQL.hasCheckConstraint(sql))
    }

    @Test("Words are read the way SQLite reads names")
    func words() {
        #expect(
            CreateTableSQL.words(in: #"CREATE TABLE "t" (é1 TEXT, x$y BLOB DEFAULT X'00') -- done"#)
                == ["CREATE", "TABLE", "é1", "TEXT", "x$y", "BLOB", "DEFAULT", "X"]
        )
    }
}
