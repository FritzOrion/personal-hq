import GRDB

/// Atrium's synced tables, the triggers that keep each sealed table in step with its plaintext table (ADR 0017),
/// and the trash (`Trash.swift`).
///
/// `AtriumDatabase.open(at:keys:migrator:mirror:)` checks every description against the database, then creates
/// the triggers on the connection that writes:
/// - **The owner's edits** to a plaintext table are sealed into its sealed table: a new row whole, and a
///   changed row only in the columns that changed. The other columns keep their ciphertext and their edit time
///   (`ChangeLog`), so edits still merge field by field. Without the key, the edit fails rather than sync unsealed.
/// - **Changes from other devices** to a sealed table are opened into its plaintext table. That isn't an edit,
///   so nothing is sent back.
/// - **Erasing a row** deletes both copies, and lists the row in `erasedRows`. Only an item in the trash can be
///   erased, or one that another device erased. Any other delete fails.
///
/// The triggers never erase the rows that refer to an erased one. A task that outlives its list shows no list, and
/// its sealed row keeps the list's ID. If the list comes back, the task returns to it.
///
/// A row that can't be opened waits in a local list (`unopenedRows`) instead of failing the sync, and its last
/// good plaintext copy stays. That happens when:
/// - the key hasn't reached this device yet
/// - a value was changed or damaged, or was sealed by a newer Atrium
/// - a value isn't what its column takes, such as text in a number column, or NULL where NULL isn't allowed
/// - its parent hasn't arrived, or is waiting too
///
/// `openWaitingRows(in:)` opens the rows that wait, parents first.
///
/// App code writes only the plaintext tables, and reads them and their views. Every process that writes to
/// Atrium's database must open it with `AtriumDatabase.open(at:keys:migrator:mirror:)`: a connection without the
/// triggers would save edits that never sync.
public struct SealedMirror: Sendable {
    /// The synced tables, each after the tables it refers to.
    public let tables: [SyncedTable]

    public init(_ tables: [SyncedTable]) {
        self.tables = tables
    }

    /// The local list of rows waiting to be opened, by sealed table and ID. It never syncs.
    static let unopenedRows = "unopenedRows"

    /// The rows erased for good, by sealed table and ID. An item whose list is here opens with no list. An item
    /// whose list is neither here nor in its own table waits for it to arrive.
    ///
    /// Deleting a sealed row lists it here, and inserting it again takes it off, so no row is in both. The sync
    /// engine will also list rows this device never had, when it hears that they were erased (ADR 0024).
    ///
    /// Each row holds the erase's edit time (`time`), the edits its author had seen (`seen`, a JSON object from column to
    /// edit time) and whether the sync service has it (`state`, a `ChangeLog.State`).
    static let erasedRows = "erasedRows"

    /// Checks every description against the database, then creates the triggers and the views.
    ///
    /// The triggers are temporary: they exist only on `db`'s connection, which must be the one that writes.
    /// Atrium creates them afresh each time it opens the database, so they always match this version's code.
    func install(in db: Database) throws {
        for table in try resolve(in: db) {
            for trigger in table.triggers {
                try db.execute(sql: trigger)
            }
        }
        for table in tables {
            try table.installVisibleView(in: db)
        }
    }

    /// Opens the rows that wait, table by table in the order of `tables`, so parents open first, all in
    /// `db`'s transaction.
    ///
    /// Run it whenever a waiting row might now open: when the key arrives, and after each page of changes
    /// from other devices. A row that opens leaves the list, and one that still can't stays. Opening isn't an
    /// edit, so nothing is sealed again or sent back.
    ///
    /// Thousands of rows can wait, such as on a new device whose key arrived late, and opening them takes
    /// seconds. `openWaitingRows(in:batchSize:)` does it in batches instead, so edits don't wait that long.
    ///
    /// - Parameter db: A connection with the triggers: one in a write to the database that
    ///   `AtriumDatabase.open(at:keys:migrator:mirror:)` returned.
    /// - Returns: How many rows opened.
    @discardableResult
    public func openWaitingRows(in db: Database) throws -> Int {
        try openWaitingRows(in: db, from: WaitingRowsCursor(), limit: .max).opened
    }

    /// Opens the rows that wait, parents first, in batches of up to `batchSize` rows. Each batch is a write of
    /// its own, so an edit waits for one batch at most, not for the whole pass.
    ///
    /// Rows that start to wait during the pass may wait for the next one. Cancelling the task stops the pass
    /// between batches.
    ///
    /// - Parameter database: The database that `AtriumDatabase.open(at:keys:migrator:mirror:)` returned.
    /// - Returns: How many rows opened.
    @discardableResult
    public func openWaitingRows(in database: any DatabaseWriter, batchSize: Int = 250) async throws -> Int {
        precondition(batchSize > 0, "A batch holds at least one row")
        var cursor: WaitingRowsCursor? = WaitingRowsCursor()
        var opened = 0
        while let start = cursor {
            try Task.checkCancellation()
            let batch = try await database.write { db in
                try openWaitingRows(in: db, from: start, limit: batchSize)
            }
            opened += batch.opened
            cursor = batch.next
        }
        return opened
    }

    /// Tries up to `limit` waiting rows, from `start` on.
    ///
    /// - Returns: How many rows opened, and where the next batch starts, or `nil` once every table is done.
    func openWaitingRows(
        in db: Database,
        from start: WaitingRowsCursor,
        limit: Int
    ) throws -> (opened: Int, next: WaitingRowsCursor?) {
        let tables = try resolve(in: db)
        return try WriteOrigin.$isReopening.withValue(true) {
            var opened = 0
            var tried = 0
            var cursor = start
            while cursor.table < tables.count {
                let table = tables[cursor.table]
                let ids = try String.fetchAll(
                    db,
                    sql: """
                        SELECT "id" FROM \(Self.unopenedRows.quotedDatabaseIdentifier)
                        WHERE "tableName" = ? AND (? IS NULL OR "id" > ?)
                        ORDER BY "id" LIMIT ?
                        """,
                    arguments: [table.sealed, cursor.afterID, cursor.afterID, limit - tried]
                )
                if let last = ids.last {
                    // One statement, reused for every row (ADR 0017).
                    let open = try db.makeStatement(sql: table.openRow(id: "?"))
                    for id in ids {
                        try open.execute(arguments: [id])
                        opened += db.changesCount
                    }
                    tried += ids.count
                    cursor.afterID = last
                }
                // A full batch may have stopped partway through this table.
                if tried == limit { return (opened, cursor) }
                cursor = WaitingRowsCursor(table: cursor.table + 1)
            }
            return (opened, nil)
        }
    }
}

/// Where a pass over the waiting rows has got to: the table, by its place in `SealedMirror.tables`, and
/// the last ID tried there. Each batch starts after the last row the one before it tried, so a row that
/// still can't open is tried once per pass.
struct WaitingRowsCursor: Equatable, Sendable {
    var table = 0
    var afterID: String?
}
