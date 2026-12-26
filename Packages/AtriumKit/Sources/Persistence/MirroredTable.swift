import GRDB
import Sealing

/// A synced table as the database defines it, checked against its description. The triggers and the
/// statement that opens a row are generated from it (`MirroredTable+SQL.swift`).
struct MirroredTable {
    /// A column of another synced table that holds the ID of a row in this one.
    struct Child {
        /// The other table's sealed table.
        let sealed: String
        let column: String
    }

    /// A column whose values are sealed.
    struct SealedColumn {
        let name: String
        /// SQL for the value the plaintext column takes when a synced row has none for it, such as a row
        /// saved before the column existed: the column's default, or NULL.
        let missingValue: String
        /// The storage classes the plaintext column takes, as SQLite's `typeof()` names them, separated by
        /// spaces. A value of any other class waits instead of being opened into it.
        let accepts: String
    }

    /// The plaintext table, such as `tasks`.
    let plain: String
    /// The sealed table, such as `sealedTasks`.
    let sealed: String
    let references: [SyncedTable.Reference]
    let children: [Child]
    let sealedColumns: [SealedColumn]
}

// MARK: - Checking the descriptions

extension SealedMirror {
    /// Checks the descriptions, then each pair of tables in the database, and returns the tables parents
    /// first.
    ///
    /// - Throws: `SyncSchemaError` if a description is invalid or doesn't match the database.
    func resolve(in db: Database) throws -> [MirroredTable] {
        try checkDescriptions()
        for table in [Self.unopenedRows, Self.erasedRows, ChangeLog.versions]
        where try !db.tableExists(table, in: "main") {
            throw SyncSchemaError.missingTable(table)
        }
        try checkEverySealedTableIsDescribed(in: db)
        let mirroredTables = try tables.map { try MirroredTable(checking: $0, children: children(of: $0), in: db) }
        try checkNothingStopsAnErase(in: db)
        return mirroredTables
    }

    /// The columns of other tables that refer to `parent`.
    private func children(of parent: SyncedTable) -> [MirroredTable.Child] {
        tables.flatMap { table in
            table.references.filter { $0.parent == parent.name }
                .map { MirroredTable.Child(sealed: table.sealedName, column: $0.column) }
        }
    }

    /// Checks what the descriptions say on their own. SQLite ignores the case of names, so this does too, except
    /// in a reference. That names its parent exactly, because `unopenedRows` and `erasedRows` list tables by name.
    private func checkDescriptions() throws(SyncSchemaError) {
        var plainTables: Set<String> = []
        var allTables: Set<String> = []
        for table in tables {
            for name in [table.name] + table.syncedColumns where !FieldAddress.isPlainName(name) {
                throw .invalidName(name)
            }
            var columns: Set = ["id"]
            for column in table.syncedColumns where !columns.insert(column.lowercased()).inserted {
                throw .duplicateColumn(table: table.name, column: column)
            }
            for reference in table.references where !plainTables.contains(reference.parent) {
                throw .parentNotDescribedFirst(table: table.name, column: reference.column, parent: reference.parent)
            }
            for name in [table.name, table.sealedName, table.visibleName]
            where !allTables.insert(name.lowercased()).inserted {
                throw .duplicateTable(name)
            }
            plainTables.insert(table.name)
        }
    }

    /// Checks that a description covers every table whose name starts with `sealed`, so a synced table can't
    /// lose its triggers by being left out.
    private func checkEverySealedTableIsDescribed(in db: Database) throws {
        let described = Set(tables.map { $0.sealedName.lowercased() })
        let sealedTables = try String.fetchAll(
            db,
            sql: #"SELECT "name" FROM "main"."sqlite_schema" WHERE "type" = 'table' AND "name" LIKE 'sealed%'"#
        )
        for table in sealedTables.sorted() where !described.contains(table.lowercased()) {
            throw SyncSchemaError.undescribedSealedTable(table)
        }
    }

    /// Checks that no table that doesn't sync can stop a synced row from being deleted, with a foreign key to that
    /// row or to one that's deleted along with it. The synced tables' own keys are checked already.
    private func checkNothingStopsAnErase(in db: Database) throws {
        let keys = try Row.fetchAll(
            db,
            sql: """
                SELECT "child"."name" AS "child", "key"."from" AS "column", lower("key"."table") AS "parent",
                    "key"."on_delete" AS "action", "column"."notnull" AS "isNotNull"
                FROM "main"."sqlite_schema" AS "child"
                JOIN pragma_foreign_key_list("child"."name", 'main') AS "key"
                JOIN pragma_table_info("child"."name", 'main') AS "column"
                    ON "column"."name" = "key"."from" COLLATE NOCASE
                WHERE "child"."type" = 'table'
                ORDER BY "child"."name", "key"."id", "key"."seq"
                """
        )
        var parents = tables.flatMap { [$0.name.lowercased(), $0.sealedName.lowercased()] }
        var seen = Set(parents)
        while let parent = parents.popLast() {
            for key in keys where key["parent"] == parent {
                let child: String = key["child"]
                switch key["action"] as String {
                case "CASCADE":
                    if seen.insert(child.lowercased()).inserted { parents.append(child.lowercased()) }
                case "SET NULL" where !key["isNotNull"]:
                    break
                default:
                    throw SyncSchemaError.blockingForeignKey(table: child, column: key["column"])
                }
            }
        }
    }
}

// MARK: - Checking each table

extension MirroredTable {
    /// Checks both tables that `table` describes.
    ///
    /// - Throws: `SyncSchemaError` if either doesn't match the description.
    init(checking table: SyncedTable, children: [Child], in db: Database) throws {
        let plainInfo = try Self.checkedColumns(of: table.name, describedBy: table, in: db)
        let sealedInfo = try Self.checkedColumns(of: table.sealedName, describedBy: table, in: db)
        try Self.checkForeignKeys(of: table, in: db)
        // `checkedColumns` found every described column in both tables, so the lookups here succeed.
        for name in table.syncedColumns where sealedInfo[name]?.isOptionalText != true {
            throw SyncSchemaError.invalidSealedColumn(table: table.sealedName, column: name)
        }
        guard plainInfo[SyncedTable.deletedAt]?.isOptionalText == true else {
            throw SyncSchemaError.invalidDeletedAt(table: table.name)
        }
        for reference in table.references where plainInfo[reference.column]?.isOptionalText != true {
            throw SyncSchemaError.invalidReference(table: table.name, column: reference.column)
        }
        try Self.checkIndexes(of: table, in: db)

        plain = table.name
        sealed = table.sealedName
        references = table.references
        self.children = children
        sealedColumns = try table.sealedColumns.map { name in
            guard let plainColumn = plainInfo[name], !plainColumn.isNotNull || plainColumn.defaultSQL != nil else {
                throw SyncSchemaError.noDefault(table: table.name, column: name)
            }
            // The default comes from the database's own schema, and is a constant expression.
            let missingValue = plainColumn.defaultSQL.map { "(\($0))" } ?? "NULL"
            let missingValueClass = try String.fetchOne(db, sql: "SELECT typeof(\(missingValue))")
            guard let missingValueClass, plainColumn.accepts.contains(missingValueClass) else {
                throw SyncSchemaError.defaultDoesntFit(table: table.name, column: name)
            }
            return SealedColumn(
                name: name,
                missingValue: missingValue,
                accepts: plainColumn.accepts.joined(separator: " ")
            )
        }
    }

    /// The table's columns by name, after checking that the table is `STRICT` with no `CHECK` constraint,
    /// has exactly the described columns with the text `id` as its primary key, and has no other uniqueness
    /// constraint.
    private static func checkedColumns(
        of name: String,
        describedBy table: SyncedTable,
        in db: Database
    ) throws -> [String: ColumnInfo] {
        guard try db.tableExists(name, in: "main") else { throw SyncSchemaError.missingTable(name) }
        let isStrict = try Bool.fetchOne(
            db,
            sql: #"SELECT "strict" FROM pragma_table_list(?) WHERE "schema" = 'main'"#,
            arguments: [name]
        )
        guard isStrict == true else { throw SyncSchemaError.notStrict(name) }
        let createTable = try String.fetchOne(
            db,
            sql: #"SELECT "sql" FROM "main"."sqlite_schema" WHERE "type" = 'table' AND "name" = ? COLLATE NOCASE"#,
            arguments: [name]
        )
        guard !CreateTableSQL.hasCheckConstraint(createTable ?? "") else {
            throw SyncSchemaError.checkConstraint(table: name)
        }

        let columns = try db.columns(in: name, in: "main")
        let found = Set(columns.map(\.name))
        let described = Set(["id"] + table.syncedColumns)
        guard found == described else {
            throw SyncSchemaError.columnsDontMatch(
                table: name,
                missing: described.subtracting(found).sorted(),
                extra: found.subtracting(described).sorted()
            )
        }
        let byName = Dictionary(columns.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        guard try db.primaryKey(name, in: "main").columns == ["id"], byName["id"]?.isText == true else {
            throw SyncSchemaError.invalidPrimaryKey(table: name)
        }
        let indexes = try db.indexes(on: name, in: "main")
        guard !indexes.contains(where: { $0.isUnique && $0.origin != .primaryKeyConstraint }) else {
            throw SyncSchemaError.uniquenessConstraint(table: name)
        }
        return byName
    }

    /// Checks that the sealed table has no foreign key. In the plaintext table, checks that each reference has
    /// one, of its own, to its parent's `id`, which clears the reference when the parent is deleted, and that
    /// no other column has one.
    private static func checkForeignKeys(of table: SyncedTable, in db: Database) throws {
        if let key = try foreignKeys(of: table.sealedName, in: db).first {
            throw SyncSchemaError.sealedForeignKey(table: table.sealedName, column: key["from"])
        }
        let foreignKeys = try foreignKeys(of: table.name, in: db)
        let references = table.references.map(\.column)
        for key in foreignKeys where !references.contains(key["from"]) {
            throw SyncSchemaError.undescribedForeignKey(table: table.name, column: key["from"])
        }
        for reference in table.references {
            let keys = foreignKeys.filter { $0["from"] == reference.column }
            guard keys.count == 1, let key = keys.first,
                foreignKeys.filter({ $0["id"] == key["id"] as Int }).count == 1,
                (key["table"] as String).lowercased() == reference.parent.lowercased(),
                ((key["to"] as String?) ?? "id").lowercased() == "id",
                key["on_delete"] == "SET NULL"
            else { throw SyncSchemaError.invalidReference(table: table.name, column: reference.column) }
        }
    }

    /// Checks that each plaintext reference has an index that starts with it. To erase a row, SQLite looks up what
    /// refers to it, and without an index it reads the whole table for each row erased.
    private static func checkIndexes(of table: SyncedTable, in db: Database) throws {
        let indexed = try String.fetchSet(
            db,
            sql: """
                SELECT lower("column"."name") FROM pragma_index_list(?, 'main') AS "index"
                JOIN pragma_index_info("index"."name", 'main') AS "column"
                WHERE "column"."seqno" = 0 AND "column"."name" IS NOT NULL AND NOT "index"."partial"
                """,
            arguments: [table.name]
        )
        for reference in table.references where !indexed.contains(reference.column.lowercased()) {
            throw SyncSchemaError.unindexedReference(table: table.name, column: reference.column)
        }
    }

    /// The columns of every foreign key in the table `name`.
    private static func foreignKeys(of name: String, in db: Database) throws -> [Row] {
        try Row.fetchAll(
            db,
            sql: """
                SELECT "id", "table", "from", "to", "on_delete"
                FROM pragma_foreign_key_list(?, 'main')
                ORDER BY "id", "seq"
                """,
            arguments: [name]
        )
    }
}

extension ColumnInfo {
    fileprivate var isText: Bool {
        type.uppercased() == "TEXT"
    }

    /// Whether the column is text that can be NULL, with no default.
    fileprivate var isOptionalText: Bool {
        isText && !isNotNull && defaultSQL == nil
    }

    /// The column's default as SQL, or `nil` if it has none. `DEFAULT NULL` counts as none.
    fileprivate var defaultSQL: String? {
        guard let defaultValueSQL, defaultValueSQL.uppercased() != "NULL" else { return nil }
        return defaultValueSQL
    }

    /// The storage classes a column of a `STRICT` table stores, as `typeof()` names them. A `REAL` column
    /// stores an integer as a real, so it takes both.
    fileprivate var accepts: [String] {
        let classes =
            switch type.uppercased() {
            case "INT", "INTEGER": ["integer"]
            case "REAL": ["real", "integer"]
            case "TEXT": ["text"]
            case "BLOB": ["blob"]
            default: ["integer", "real", "text", "blob"]  // ANY, the only other type a STRICT table allows
            }
        return isNotNull ? classes : classes + ["null"]
    }
}
