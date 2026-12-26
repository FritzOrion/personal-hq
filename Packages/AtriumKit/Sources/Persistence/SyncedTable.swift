/// A table that syncs, described once. Atrium generates the triggers that keep its sealed copy in step from
/// this description, so a synced table can't miss one (ADR 0017).
///
/// Each synced table is a pair of tables with the same columns:
/// - **The plaintext table** (`name`, such as `tasks`) is the one the app reads and writes. It never leaves
///   the device.
/// - **The sealed table** (`sealedName`, such as `sealedTasks`) is the one that syncs. Each sealed column holds
///   a sealed value, so the sync service gets only ciphertext (ADR 0024).
///
/// In both, `id` is the primary key: a UUID, as text. `deletedAt` is when the owner moved the item to the trash,
/// or NULL (`SealedMirror.moveToTrash(_:at:in:)`). Every synced table has both, so a description never names them.
///
/// References to other synced tables, such as a task's list, sync as they are, so the triggers can look up the
/// row they name. The sync service sees which item refers to which, by ID, and nothing else about them. The
/// description says what each reference means:
/// - **The item belongs to its parent,** as a task belongs to a list. It's hidden while its parent is in the
///   trash, and erased with it.
/// - **The item only refers to its parent,** as a set names an exercise. Neither happens to it.
///
/// Either way the reference is optional, because an item can outlive its parent. In the plaintext table it has a
/// foreign key that clears it when the parent is erased (`ON DELETE SET NULL`). The sealed table has no foreign
/// keys, and keeps the ID.
///
/// App code lists items from the table's view (`visibleName`, such as `visibleTasks`), which leaves out what's in
/// the trash.
///
/// `SealedMirror` checks each description against the database when Atrium opens it.
public struct SyncedTable: Hashable, Sendable {
    /// The plaintext table, such as `tasks`.
    public let name: String
    /// The columns whose values are sealed before they sync: every column except `id` and the references. The last
    /// is `deletedAt`.
    public let sealedColumns: [String]
    /// The columns that name an item this one belongs to, such as a task's `listID`.
    public let belongsTo: [Reference]
    /// The columns that name an item this one only refers to, such as a set's `exerciseID`.
    public let refersTo: [Reference]

    /// A column that holds another synced row's ID goes in `belongsTo` or `refersTo`, with the plaintext table it
    /// points to. Atrium won't open the database if it's in neither.
    ///
    /// - Parameters:
    ///   - name: The plaintext table, such as `tasks`.
    ///   - sealedColumns: Every other column except `id` and `deletedAt`, such as `["title", "isDone"]`.
    ///   - belongsTo: The references to an item this one is part of, such as `["listID": "lists"]`. There can be
    ///     more than one.
    ///   - refersTo: The references to an item this one only names, such as `["exerciseID": "exercises"]`.
    public init(
        _ name: String,
        sealing sealedColumns: [String],
        belongsTo: KeyValuePairs<String, String> = [:],
        refersTo: KeyValuePairs<String, String> = [:]
    ) {
        self.name = name
        self.sealedColumns = sealedColumns + [Self.deletedAt]
        self.belongsTo = belongsTo.map { Reference(column: $0.key, parent: $0.value) }
        self.refersTo = refersTo.map { Reference(column: $0.key, parent: $0.value) }
    }

    /// The column that holds when the owner moved an item to the trash.
    static let deletedAt = "deletedAt"

    /// The sealed table: `sealed` followed by `name` with its first letter capitalized, such as
    /// `sealedTasks`.
    ///
    /// It's also the name the sync service sees, and part of every sealed value's address, so it never changes.
    public var sealedName: String {
        Self.sealedName(of: name)
    }

    /// The sealed table of the plaintext table `name`.
    static func sealedName(of name: String) -> String {
        prefixed("sealed", name)
    }

    /// The view of the items that aren't hidden by the trash: `visible` followed by `name` with its first letter
    /// capitalized, such as `visibleTasks`. It has the plaintext table's columns, in the order of the description.
    public var visibleName: String {
        Self.visibleName(of: name)
    }

    /// The view of the plaintext table `name`.
    static func visibleName(of name: String) -> String {
        prefixed("visible", name)
    }

    private static func prefixed(_ prefix: String, _ name: String) -> String {
        prefix + name.prefix(1).uppercased() + name.dropFirst()
    }

    /// The columns that hold the ID of a row in another synced table.
    var references: [Reference] {
        belongsTo + refersTo
    }

    /// Every column except `id`: the references, then the sealed columns.
    var syncedColumns: [String] {
        references.map(\.column) + sealedColumns
    }
}

extension SyncedTable {
    /// A column that holds the ID of a row in another synced table, such as a task's `listID`.
    public struct Reference: Hashable, Sendable {
        /// The column, such as `listID`.
        public let column: String
        /// The plaintext table the column points to, such as `lists`, spelled as its description spells it.
        public let parent: String
    }
}
