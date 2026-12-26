/// Why Atrium's descriptions of its synced tables don't match the database (`SealedMirror`).
///
/// Each one is a bug in Atrium, where a migration and a description disagree, so Atrium won't open the database
/// until it's fixed. The descriptions name only tables and columns, never values, so they're safe to log.
public enum SyncSchemaError: Error, Equatable, Sendable, CustomStringConvertible {
    /// A table or column name that isn't plain: ASCII letters, digits and underscores, not starting with a
    /// digit.
    case invalidName(String)
    /// Two descriptions of the same table, or one named like another's sealed table or view.
    case duplicateTable(String)
    /// A column described twice, or a description that names `id` or `deletedAt`, which every synced table has.
    case duplicateColumn(table: String, column: String)
    /// A reference to a table that isn't described, by that exact name, before this one. Rows open one table
    /// at a time, in the order of the descriptions, and a row opens after its parent. So parents come first,
    /// and a table can't refer to itself.
    case parentNotDescribedFirst(table: String, column: String, parent: String)
    /// A described table, or one of Atrium's lists of waiting and erased rows, that isn't in the database.
    case missingTable(String)
    /// A synced table that isn't `STRICT`. In a `STRICT` table every value has its column's type, which is
    /// what Atrium checks when it opens a value.
    case notStrict(String)
    /// A synced table with a `CHECK` constraint. Synced rows merge field by field, so the merged row can break a
    /// `CHECK` that each device's edits kept. Saving it would fail, and block the changes that came with it.
    /// Check values in Swift instead.
    case checkConstraint(table: String)
    /// The table's columns aren't exactly `id`, the references and the sealed columns, `deletedAt` among them.
    case columnsDontMatch(table: String, missing: [String], extra: [String])
    /// The primary key isn't the `id` column alone, as text.
    case invalidPrimaryKey(table: String)
    /// A plaintext column that's `NOT NULL` with no default, so it has nothing to take when a synced row has
    /// no value for it, such as a row saved before the column existed.
    case noDefault(table: String, column: String)
    /// A plaintext column whose default isn't a value the column takes, such as text in an `INTEGER` column,
    /// or NULL in a `NOT NULL` one. A synced row with no value for the column takes the default.
    case defaultDoesntFit(table: String, column: String)
    /// A plaintext `deletedAt` that isn't text that can be NULL, with no default. A new item would start in the
    /// trash, or couldn't leave it.
    case invalidDeletedAt(table: String)
    /// A column in the sealed table that isn't text that can be NULL, with no default.
    case invalidSealedColumn(table: String, column: String)
    /// A foreign key in a sealed table. An item can arrive before the list it belongs to, or after that list
    /// was erased, so a sealed table can't require the list to be there.
    case sealedForeignKey(table: String, column: String)
    /// A plaintext reference that isn't text that can be NULL, with no default and one foreign key, to its
    /// parent's `id`, that clears it when the parent is deleted (`ON DELETE SET NULL`).
    case invalidReference(table: String, column: String)
    /// A plaintext reference that no index starts with, so erasing an item would read this whole table.
    case unindexedReference(table: String, column: String)
    /// A foreign key on a plaintext column that isn't a described reference.
    case undescribedForeignKey(table: String, column: String)
    /// A foreign key in a table that doesn't sync, which can stop a synced row from being deleted. When another
    /// device erased the item, saving that would fail, and block the changes that came with it. The key needs
    /// `ON DELETE CASCADE`, or `ON DELETE SET NULL` on a column that can be NULL.
    case blockingForeignKey(table: String, column: String)
    /// A uniqueness constraint other than the primary key. Synced rows merge field by field, so nothing can
    /// keep a value unique.
    case uniquenessConstraint(table: String)
    /// A sealed table that no description covers, so nothing would keep it in step.
    case undescribedSealedTable(String)
    /// An item in a table that no description covers (`SyncedItem`), so it has no trash.
    case undescribedTable(String)

    public var description: String {
        switch self {
        case .invalidName(let name):
            "\"\(name)\" isn't a plain table or column name"
        case .duplicateTable(let table):
            "\(table) is described twice"
        case .duplicateColumn(let table, let column):
            "\(table).\(column) is described twice, or is a column every synced table has"
        case .parentNotDescribedFirst(let table, let column, let parent):
            "\(table).\(column) refers to \(parent), which isn't described before it"
        case .missingTable(let table):
            "\(table) isn't in the database"
        case .notStrict(let table):
            "\(table) isn't a STRICT table"
        case .checkConstraint(let table):
            "\(table) has a CHECK constraint"
        case .columnsDontMatch(let table, let missing, let extra):
            "\(table)'s columns don't match its description: missing \(missing), extra \(extra)"
        case .invalidPrimaryKey(let table):
            "\(table)'s primary key isn't its text ID column"
        case .noDefault(let table, let column):
            "\(table).\(column) is NOT NULL with no default"
        case .defaultDoesntFit(let table, let column):
            "\(table).\(column)'s default isn't a value the column takes"
        case .invalidDeletedAt(let table):
            "\(table).deletedAt isn't text that can be NULL, with no default"
        case .invalidSealedColumn(let table, let column):
            "\(table).\(column) isn't text that can be NULL, with no default"
        case .sealedForeignKey(let table, let column):
            "\(table).\(column) has a foreign key, and a sealed table can't have one"
        case .invalidReference(let table, let column):
            "\(table).\(column) isn't an optional text reference to its parent's ID, cleared when the parent is deleted"
        case .unindexedReference(let table, let column):
            "\(table).\(column) is a reference with no index"
        case .undescribedForeignKey(let table, let column):
            "\(table).\(column) has a foreign key but isn't a described reference"
        case .blockingForeignKey(let table, let column):
            "\(table).\(column) has a foreign key that can stop a synced row from being deleted"
        case .uniquenessConstraint(let table):
            "\(table) has a uniqueness constraint besides its primary key"
        case .undescribedSealedTable(let table):
            "\(table) isn't covered by any synced table's description"
        case .undescribedTable(let table):
            "\(table) isn't a synced table"
        }
    }
}
