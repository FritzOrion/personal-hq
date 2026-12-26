import GRDB

/// The SQL that keeps a sealed table in step with its plaintext table (`SealedMirror`), and records the owner's edits to
/// it (`ChangeLog`).
///
/// The names in it come from checked descriptions, so they're plain, and they're quoted anyway.
///
/// What runs while Atrium saves a change from another device must never fail. Atrium's sync engine (ADR 0024)
/// will save a page of changes in one transaction, so one failure would block the whole page. So:
/// - Opening a row first rules out everything the plaintext table could refuse (`openRow(id:)`).
/// - No table can keep an erased row from being deleted. The launch check refuses a foreign key that would.
/// - No statement uses `OR IGNORE` or `OR REPLACE`. Inside a trigger, SQLite swaps those for the conflict
///   policy of the statement that fired it, and an upsert's update makes that `ABORT`. An upsert clause
///   (`ON CONFLICT … DO …`) belongs to its own statement, so the triggers use those.
extension MirroredTable {
    /// The statements that create the triggers:
    /// - on the plaintext table: keep each row's ID; refuse a delete that skips the trash; record and seal the owner's
    ///   inserts, updates and erases; and take a row that opened off the waiting list.
    /// - on the sealed table: open the inserts and updates that come from other devices; clear up after an erased
    ///   row, and list it as erased; and give a row that comes back its children again.
    ///
    /// SQLite runs the triggers for one event in no fixed order, but the statements in a trigger in the order they're
    /// written. So an edit is recorded and sealed by one trigger.
    var triggers: [String] {
        [
            keepID, refuseDelete, sealInsert, sealUpdate, sealDelete, opened(on: "INSERT"), opened(on: "UPDATE"),
            openFromSync(on: "INSERT"), openFromSync(on: "UPDATE"), erase, comeBack,
        ]
    }

    /// Opens the sealed row whose ID is `id`, an SQL expression, into the plaintext table.
    ///
    /// It writes the row only if every sealed value opens to something its column takes, and it can tell what
    /// became of every parent:
    /// - One with a plaintext copy is kept.
    /// - One that was erased opens as NULL. The sealed row keeps its ID, in case it comes back.
    /// - One that's neither hasn't arrived or hasn't opened, so the row waits for it.
    ///
    /// A missing value takes the column's default. A row it writes leaves the waiting list (`opened(on:)`), and
    /// a row it skips stays on it.
    ///
    /// It never fails. Its conditions rule out a value of the wrong type, a NULL where none is allowed and
    /// a missing parent, and `MirroredTable(checking:children:in:)` rules out the rest: a default that doesn't fit
    /// its column, a `CHECK`, a uniqueness constraint, and a foreign key that isn't a reference.
    func openRow(id: String) -> String {
        let row = #""sealed""#
        // Joining each parent's plaintext copy serves both its value and its condition with one lookup.
        let parents = references.map { reference in
            let parent = quoted("parent_\(reference.column)")
            let parentID = "\(row).\(quoted(reference.column))"
            let isErased = isErased(parentID, from: SyncedTable.sealedName(of: reference.parent))
            return (
                id: "\(parent).\"id\"",
                join: "LEFT JOIN \(quoted(reference.parent)) AS \(parent) ON \(parent).\"id\" = \(parentID)",
                isSettled: "(\(parentID) IS NULL OR \(parent).\"id\" IS NOT NULL OR \(isErased))"
            )
        }
        let values =
            ["\(row).\"id\""]
            + parents.map(\.id)
            + sealedColumns.map { column in
                let value = "\(row).\(quoted(column.name))"
                return """
                    CASE WHEN \(value) IS NULL THEN \(column.missingValue) \
                    ELSE atrium_open(\(value), \(address(column.name, of: row))) END
                    """
            }
        let valuesOpen = sealedColumns.map { column in
            "atrium_opens(\(row).\(quoted(column.name)), \(address(column.name, of: row)), \(literal(column.accepts)))"
        }
        let from = ["\(quoted(sealed)) AS \(row)"] + parents.map(\.join)
        let conditions = ["\(row).\"id\" = \(id)"] + valuesOpen + parents.map(\.isSettled)
        return """
            INSERT INTO \(quoted(plain)) (\(columnList))
            SELECT \(values.joined(separator: ",\n"))
            FROM \(from.joined(separator: "\n"))
            WHERE \(conditions.joined(separator: "\nAND "))
            ON CONFLICT ("id") DO UPDATE SET \(takeEveryValue)
            """
    }

    // MARK: - Triggers on the plaintext table

    /// Refuses to change a row's ID. The sealed copy would keep the old one, and the two would drift apart.
    private var keepID: String {
        """
        CREATE TEMPORARY TRIGGER \(triggerName("keepID", on: plain))
        BEFORE UPDATE OF "id" ON \(quoted(plain))
        FOR EACH ROW WHEN NEW."id" IS NOT OLD."id"
        BEGIN
        SELECT RAISE(ABORT, 'A synced row''s ID can''t change');
        END
        """
    }

    /// Refuses to delete a row unless Atrium is erasing it from the trash, or another device erased it.
    private var refuseDelete: String {
        """
        CREATE TEMPORARY TRIGGER \(triggerName("refuseDelete", on: plain))
        BEFORE DELETE ON \(quoted(plain))
        FOR EACH ROW WHEN \(isLocalEdit) AND NOT atrium_is_erasing()
        BEGIN
        SELECT RAISE(ABORT, 'A synced row can''t be deleted. Move it to the trash instead');
        END
        """
    }

    /// Records and seals a new row whole. If a sealed copy with its ID is waiting to be opened, the new row replaces it,
    /// and it stops waiting.
    ///
    /// It's recorded first, because the rest changes what the record depends on: sealing an erased row takes it off
    /// the list of erased rows (`comeBack`), and then it stops waiting.
    private var sealInsert: String {
        let values =
            ["NEW.\"id\""]
            + references.map { "NEW.\(quoted($0.column))" }
            + sealedColumns.map { seal($0.name) }
        return """
            CREATE TEMPORARY TRIGGER \(triggerName("sealInsert", on: plain))
            AFTER INSERT ON \(quoted(plain))
            FOR EACH ROW WHEN \(isLocalEdit)
            BEGIN
            \(recordEdit(replacing: timeErased(id: "NEW.\"id\"")) { _ in "TRUE" });
            INSERT INTO \(quoted(sealed)) (\(columnList))
            VALUES (\(values.joined(separator: ",\n")))
            ON CONFLICT ("id") DO UPDATE SET \(takeEveryValue);
            \(leaveWaitingList(id: "NEW.\"id\""));
            END
            """
    }

    /// Records and writes only the values that changed, sealed, and leaves the rest of the sealed row as it is:
    /// - Sealing the same value again would give new ciphertext, which would sync as an edit. That field's edit
    ///   time would move, and could overrule another device's edit to it.
    /// - While a newer copy from another device waits to be opened, the plaintext row is older than the sealed
    ///   one. Copying values the owner didn't change would undo the other device's edits.
    /// - When a parent is erased, the sealed row keeps its ID. "No list" isn't what the owner chose for each
    ///   item, and without the ID the items couldn't return with their list.
    private var sealUpdate: String {
        let anyChanged = syncedColumns.map(hasChanged)
        let assignments =
            references.map { ifChanged($0.column, write: "NEW.\(quoted($0.column))") }
            + sealedColumns.map { ifChanged($0.name, write: seal($0.name)) }
        return """
            CREATE TEMPORARY TRIGGER \(triggerName("sealUpdate", on: plain))
            AFTER UPDATE ON \(quoted(plain))
            FOR EACH ROW WHEN \(isLocalEdit) AND (\(anyChanged.joined(separator: " OR "))) AND NOT \(clearsReference)
            BEGIN
            \(recordEdit(replacing: "''", where: hasChanged));
            UPDATE \(quoted(sealed)) SET \(assignments.joined(separator: ",\n"))
            WHERE "id" = NEW."id";
            END
            """
    }

    /// Records the owner's erase of a row, and deletes its sealed copy (`erase` does the rest). The erase lists the last
    /// edit of each of the row's fields, and is later than all of them.
    ///
    /// `SealedMirror.erase(_:in:)` never erases a row that waits, so the owner had seen every edit it lists.
    private var sealDelete: String {
        """
        CREATE TEMPORARY TRIGGER \(triggerName("sealDelete", on: plain))
        AFTER DELETE ON \(quoted(plain))
        FOR EACH ROW WHEN \(isLocalEdit)
        BEGIN
        INSERT INTO \(erasedList) ("tableName", "id", "time", "seen", "state")
        SELECT \(literal(sealed)), OLD."id", atrium_edit_time(coalesce(max("time"), '')),
            json_group_object("columnName", "time"), \(ChangeLog.State.unsent.rawValue)
        FROM \(versions) WHERE "tableName" = \(literal(sealed)) AND "id" = OLD."id";
        DELETE FROM \(quoted(sealed)) WHERE "id" = OLD."id";
        END
        """
    }

    /// Takes a row off the waiting list once it opens. While Atrium syncs or reopens rows, a write to a plaintext
    /// table is a row that opened, unless its parent was erased. That row can still be waiting for another
    /// reason, such as a damaged value.
    private func opened(on event: String) -> String {
        let opens = "(atrium_is_syncing() OR atrium_is_reopening())"
        return """
            CREATE TEMPORARY TRIGGER \(triggerName("opened\(event.capitalized)", on: plain))
            AFTER \(event) ON \(quoted(plain))
            FOR EACH ROW WHEN \(event == "UPDATE" ? "\(opens) AND NOT \(clearsReference)" : opens)
            BEGIN
            \(leaveWaitingList(id: "NEW.\"id\""));
            END
            """
    }

    // MARK: - Triggers on the sealed table

    /// Opens a row that came from another device. The row goes on the waiting list first, and leaves it when it
    /// opens (`opened(on:)`).
    private func openFromSync(on event: String) -> String {
        """
        CREATE TEMPORARY TRIGGER \(triggerName("open\(event.capitalized)", on: sealed))
        AFTER \(event) ON \(quoted(sealed))
        FOR EACH ROW WHEN atrium_is_syncing()
        BEGIN
        INSERT INTO \(waitingList) ("tableName", "id") VALUES (\(literal(sealed)), NEW."id") ON CONFLICT DO NOTHING;
        \(openRow(id: "NEW.\"id\""));
        END
        """
    }

    /// Clears up after a row that was erased, here or on another device: its plaintext copy, its place on the waiting
    /// list and the records of its edits. It lists the row as erased, so the rows that refer to it stop waiting for it.
    /// A row the owner erased here is listed already (`sealDelete`).
    private var erase: String {
        """
        CREATE TEMPORARY TRIGGER \(triggerName("erase", on: sealed))
        AFTER DELETE ON \(quoted(sealed))
        FOR EACH ROW
        BEGIN
        DELETE FROM \(quoted(plain)) WHERE "id" = OLD."id";
        \(leaveWaitingList(id: "OLD.\"id\""));
        DELETE FROM \(versions) WHERE "tableName" = \(literal(sealed)) AND "id" = OLD."id";
        INSERT INTO \(erasedList) ("tableName", "id") VALUES (\(literal(sealed)), OLD."id") ON CONFLICT DO NOTHING;
        END
        """
    }

    /// Takes an erased row that comes back off the list of erased rows. The sealed rows that refer to it start to
    /// wait, so the next pass over the waiting rows gives them their parent again.
    private var comeBack: String {
        let waitAgain = children.map { child in
            """
            INSERT INTO \(waitingList) ("tableName", "id")
            SELECT \(literal(child.sealed)), "id" FROM \(quoted(child.sealed)) WHERE \(quoted(child.column)) = NEW."id"
            ON CONFLICT DO NOTHING;
            """
        }
        return """
            CREATE TEMPORARY TRIGGER \(triggerName("comeBack", on: sealed))
            AFTER INSERT ON \(quoted(sealed))
            FOR EACH ROW WHEN \(isErased("NEW.\"id\"", from: sealed))
            BEGIN
            DELETE FROM \(erasedList) WHERE "tableName" = \(literal(sealed)) AND "id" = NEW."id";
            \(waitAgain.joined(separator: "\n"))
            END
            """
    }

    // MARK: - Recording edits

    /// Records the owner's edit to each field of `NEW` that it changed: its edit time, and what it replaced on screen.
    ///
    /// What it replaced is the field's last edit, except that:
    /// - If that edit hasn't been sent, it's what that one replaced, because the sync service never heard of the one in
    ///   between.
    /// - If the row waits to be opened, it's nothing, because the owner saw an older copy of it.
    ///
    /// Either way, the edit is later than the last one.
    ///
    /// - Parameters:
    ///   - replaced: SQL for the edit time of what the edit replaced, for a field with no last edit.
    ///   - isChanged: SQL for whether the edit changed a column.
    private func recordEdit(replacing replaced: String, where isChanged: (String) -> String) -> String {
        let fields = syncedColumns.map { "(\(literal($0)), \(isChanged($0)))" }
        let unsent = ChangeLog.State.unsent.rawValue
        return """
            INSERT INTO \(versions) ("tableName", "id", "columnName", "time", "base", "state")
            SELECT \(literal(sealed)), NEW."id", "column1", atrium_edit_time(\(replaced)), \(replaced), \(unsent)
            FROM (VALUES \(fields.joined(separator: ", "))) WHERE "column2"
            ON CONFLICT DO UPDATE SET
            "time" = atrium_edit_time("time"),
            "base" = CASE WHEN "state" = \(unsent) THEN "base" WHEN \(isWaiting("NEW.\"id\"")) THEN '' ELSE "time" END,
            "state" = \(unsent)
            """
    }

    /// The edit time of the erase of the row whose ID is `id`, an SQL expression, or empty text if it wasn't erased.
    private func timeErased(id: String) -> String {
        """
        coalesce((SELECT "time" FROM \(erasedList) WHERE "tableName" = \(literal(sealed)) AND "id" = \(id)), '')
        """
    }

    // MARK: - Parts

    /// Whether a write is the owner's own edit, not Atrium syncing or reopening rows (`WriteOrigin`).
    private var isLocalEdit: String {
        "NOT atrium_is_syncing() AND NOT atrium_is_reopening()"
    }

    /// Whether an update of the plaintext table is SQLite clearing a reference because its parent was erased
    /// (`ON DELETE SET NULL`). That's neither the owner's edit nor a row that opened.
    ///
    /// SQLite does it once the parent is gone. In any other update, the parent the row had is still there,
    /// because the foreign key keeps it so.
    private var clearsReference: String {
        let parentIsGone = references.map { reference in
            let parentID = "OLD.\(quoted(reference.column))"
            return """
                (\(parentID) IS NOT NULL AND NOT EXISTS (\
                SELECT 1 FROM \(quoted(reference.parent)) WHERE "id" = \(parentID)))
                """
        }
        return parentIsGone.isEmpty ? "FALSE" : "(\(parentIsGone.joined(separator: " OR ")))"
    }

    /// Every column except `id`: the references, then the sealed columns.
    private var syncedColumns: [String] {
        references.map(\.column) + sealedColumns.map(\.name)
    }

    /// All the columns, quoted and separated by commas.
    private var columnList: String {
        (["id"] + syncedColumns).map(quoted).joined(separator: ", ")
    }

    /// The `DO UPDATE` assignments of an upsert that takes every value of the row it tried to insert.
    private var takeEveryValue: String {
        syncedColumns.map { "\(quoted($0)) = excluded.\(quoted($0))" }.joined(separator: ", ")
    }

    /// Whether an update of the plaintext table changed `column`.
    private func hasChanged(_ column: String) -> String {
        "NEW.\(quoted(column)) IS NOT OLD.\(quoted(column))"
    }

    /// An assignment, in an update of the sealed row, that writes `value` to `column` if the owner changed
    /// it, and otherwise keeps what's there.
    private func ifChanged(_ column: String, write value: String) -> String {
        "\(quoted(column)) = CASE WHEN \(hasChanged(column)) THEN \(value) ELSE \(quoted(column)) END"
    }

    /// `NEW`'s value of `column`, sealed for its field.
    private func seal(_ column: String) -> String {
        "atrium_seal(NEW.\(quoted(column)), \(address(column, of: "NEW")))"
    }

    /// The table, column and row ID arguments that bind a value of `row` to its field. The table is the
    /// sealed one, whose name the sync service sees too (docs/privacy/encryption-format.md).
    private func address(_ column: String, of row: String) -> String {
        "\(literal(sealed)), \(literal(column)), \(row).\"id\""
    }

    /// Atrium's list of rows waiting to be opened.
    private var waitingList: String {
        quoted(SealedMirror.unopenedRows)
    }

    /// Atrium's list of erased rows.
    private var erasedList: String {
        quoted(SealedMirror.erasedRows)
    }

    /// Atrium's record of the last edit of each field.
    private var versions: String {
        quoted(ChangeLog.versions)
    }

    /// Whether the row of the sealed table whose ID is `id`, an SQL expression, waits to be opened.
    private func isWaiting(_ id: String) -> String {
        "EXISTS (SELECT 1 FROM \(waitingList) WHERE \"tableName\" = \(literal(sealed)) AND \"id\" = \(id))"
    }

    /// Whether the row of `sealedTable` whose ID is `id`, an SQL expression, was erased.
    private func isErased(_ id: String, from sealedTable: String) -> String {
        "EXISTS (SELECT 1 FROM \(erasedList) WHERE \"tableName\" = \(literal(sealedTable)) AND \"id\" = \(id))"
    }

    private func leaveWaitingList(id: String) -> String {
        "DELETE FROM \(waitingList) WHERE \"tableName\" = \(literal(sealed)) AND \"id\" = \(id)"
    }

    private func triggerName(_ name: String, on table: String) -> String {
        quoted("atrium_\(table)_\(name)")
    }

    private func quoted(_ name: String) -> String {
        name.quotedDatabaseIdentifier
    }

    private func literal(_ text: String) -> String {
        "'\(text.replacingOccurrences(of: "'", with: "''"))'"
    }
}
