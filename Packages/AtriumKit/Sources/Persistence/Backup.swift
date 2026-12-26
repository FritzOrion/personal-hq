import Compression
import Foundation
import GRDB
import Sealing

/// Writes everything that syncs to one encrypted file, and restores it (ADR 0024). With the file and the recovery code,
/// a new device gets everything back. The format is in `docs/privacy/encryption-format.md` ("Backups").
///
/// A restored device is one that was offline since the backup was made. So a backup copies the sealed tables and the
/// records of edits and erases exactly, and restoring saves them as if they came from another device: the mirror's
/// triggers open each row, or list it as waiting if its key isn't there.
///
/// With only the file and the code:
/// 1. `KeyBackup.read(fromBackupAt:)` gives the locked copy of the keys.
/// 2. `KeyManager.recover(with:from:)` unlocks it and stores the keys.
/// 3. `restore(from:)` restores the file.
///
/// The work runs off the main thread, so any actor can call this. A failure to read or write the file or the database is
/// thrown as it is, and its description can name the file. Everything else is a `BackupError`.
public struct Backup: Sendable {
    private let database: any DatabaseWriter
    private let keys: SealingKeys
    private let mirror: SealedMirror

    /// - Parameter database: The database that `AtriumDatabase.open(at:keys:migrator:mirror:)` returned, opened with
    ///   `keys` and `mirror`.
    public init(database: any DatabaseWriter, keys: SealingKeys, mirror: SealedMirror) {
        self.database = database
        self.keys = keys
        self.mirror = mirror
    }

    /// The tables in a backup, in the order they're written and restored. Everything Atrium needs to carry on syncing is
    /// in one of them.
    ///
    /// The erased rows come first, so an item whose list was erased opens with no list instead of waiting for it.
    /// Parents come before what refers to them. Every column must be text or an integer: SQLite's JSON rounds a real,
    /// and turns a blob into NULL.
    var tables: [String] {
        [SealedMirror.erasedRows] + mirror.tables.map(\.sealedName) + [ChangeLog.versions]
    }

    // MARK: - Writing

    /// Writes a backup to `file`, in place of what was there. Edits can go on meanwhile, and aren't in it.
    ///
    /// It writes beside `file` first and moves the result into place, so if it fails, what was there stays as it was.
    /// If the system ends Atrium partway, a hidden file stays in the folder.
    ///
    /// - Throws: `BackupError.noKey` if no key is on this device yet.
    @concurrent
    public func write(to file: URL) async throws {
        guard let keyring = keys.keyring else { throw BackupError.noKey }
        let unfinished = file.deletingLastPathComponent()
            .appending(path: ".\(file.lastPathComponent).\(UUID().uuidString)", directoryHint: .notDirectory)
        do {
            // One read is one snapshot of the database.
            try await database.read { try write($0, to: unfinished, sealingWith: keyring) }
            guard rename(unfinished.path(percentEncoded: false), file.path(percentEncoded: false)) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        } catch {
            try? FileManager.default.removeItem(at: unfinished)
            throw error
        }
    }

    private func write(_ db: Database, to file: URL, sealingWith keyring: Keyring) throws {
        let lockedCopy = try KeyBackup.read(from: db)
        // A key that the recovery code unlocks, so the file and the code are enough. The current key can be one the code
        // doesn't lock yet (`KeyState.Backup.incomplete`).
        let lockedIDs = (try? lockedCopy?.lockedKeys.get().keyIDs) ?? []
        let key = lockedIDs.lazy.compactMap { keyring.keys(withID: $0).first }.first ?? keyring.current
        let header = BackupHeader(key: key, lockedCopy: lockedCopy?.inBackup)

        try header.bytes.write(to: file)
        let output = try FileHandle(forWritingTo: file)
        defer { try? output.close() }
        try output.seekToEnd()

        var sealer = BackupSealer(header, key: key)
        let deflate = try OutputFilter(.compress, using: .zlib) { data in
            if let data { try output.write(contentsOf: sealer.seal(data)) }
        }
        var lines = Data()
        for table in tables {
            let columns = try db.columns(in: table, in: "main").map(\.name)
            lines.append(try JSONEncoder().encode(BackupTable(table: table, columns: columns)) + [.lineFeed])
            let values = columns.map(\.quotedDatabaseIdentifier).joined(separator: ", ")
            let rows = try String.fetchCursor(
                db, sql: "SELECT json_array(\(values)) FROM \(table.quotedDatabaseIdentifier)")
            while let row = try rows.next() {
                lines.append(contentsOf: row.utf8)
                lines.append(.lineFeed)
                if lines.count >= Self.batchLength {
                    try deflate.write(lines)
                    lines.removeAll(keepingCapacity: true)
                }
            }
        }
        try deflate.write(lines)
        try deflate.finalize()
        try output.write(contentsOf: sealer.finish())
        // It takes the place of an older backup next. Without this, a power cut could leave neither.
        try output.synchronize()
    }

    // MARK: - Restoring

    /// Restores the backup at `file` into an empty Atrium, all of it or none.
    ///
    /// The header's locked copy of the keys goes into the database too, unless the one there was made later. The keys
    /// themselves are never stored.
    ///
    /// - Throws: `BackupError`: `.notABackup`, `.newerVersion` or `.damaged` for a file it can't restore, `.missingKey` if
    ///   the backup's key isn't on this device, and `.notEmpty` if Atrium holds anything.
    @concurrent
    public func restore(from file: URL) async throws {
        try await database.write { db in
            try WriteOrigin.$isSyncing.withValue(true) { try restore(file, into: db) }
        }
    }

    private func restore(_ file: URL, into db: Database) throws {
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        let header = try BackupHeader(startOf: input)
        for table in tables + [SealedMirror.unopenedRows] {
            let hasRows = try Bool.fetchOne(
                db, sql: "SELECT EXISTS (SELECT 1 FROM \(table.quotedDatabaseIdentifier))")
            guard hasRows == false else { throw BackupError.notEmpty }
        }

        var opener = try BackupOpener(header, keyring: keys.keyring)
        try input.seek(toOffset: UInt64(header.bytes.count))
        // It reads a chunk ahead, because the last one opens only as the last. A file that ends after its header has one
        // empty chunk, which doesn't open.
        var next: Data? = try input.read(upToCount: BackupOpener.chunkLength) ?? Data()
        let inflate = try InputFilter(.decompress, using: .zlib) { _ -> Data? in
            guard let chunk = next else { return nil }
            // Without the pool, every chunk stays in memory until the restore ends.
            next = try autoreleasepool { try input.read(upToCount: BackupOpener.chunkLength) }
            return try opener.open(chunk, isLast: next == nil)
        }

        var insert: Statement?
        var text = Data()
        while let more = try inflate.readData(ofLength: Self.batchLength) {
            text.append(more)
            while let end = text.firstIndex(of: .lineFeed) {
                let line = text[..<end]
                if line.first == UInt8(ascii: "{") {
                    insert = try self.insert(into: JSONDecoder().decode(BackupTable.self, from: line), db)
                } else {
                    guard let insert else { throw BackupError.damaged }
                    try insert.execute(arguments: [String(decoding: line, as: UTF8.self)])
                }
                text = text[(end + 1)...]
            }
            text = Data(text)
        }

        if let lockedCopy = header.lockedCopy.map(KeyBackup.init) {
            let current = try KeyBackup.read(from: db)
            if current.map({ $0.madeAt <= lockedCopy.madeAt }) ?? true { try lockedCopy.save(in: db) }
        }
    }

    /// The statement that inserts a row of `table`, given as its line of JSON. A column that isn't in the backup, because
    /// an older Atrium made it, takes its default.
    ///
    /// - Throws: `BackupError.newerVersion` for a table or a column this version doesn't have.
    private func insert(into table: BackupTable, _ db: Database) throws -> Statement {
        guard tables.contains(table.table),
            Set(table.columns).isSubset(of: try db.columns(in: table.table, in: "main").map(\.name))
        else { throw BackupError.newerVersion }
        let columns = table.columns.map(\.quotedDatabaseIdentifier).joined(separator: ", ")
        let values = table.columns.indices.map { "?1 ->> \($0)" }.joined(separator: ", ")
        return try db.makeStatement(
            sql: "INSERT INTO \(table.table.quotedDatabaseIdentifier) (\(columns)) VALUES (\(values))")
    }

    /// About how many bytes of lines are compressed or decompressed at a time.
    private static let batchLength = 1 << 18
}

/// The line that starts a table inside a backup. Its rows follow, each an array of the values of `columns`.
private struct BackupTable: Codable {
    let table: String
    let columns: [String]
}

extension KeyBackup {
    /// The locked copy of the keys in the backup at `file`, or `nil` if there was no recovery code when it was made.
    /// Reading it needs no key.
    ///
    /// - Throws: `BackupError.notABackup`, `.newerVersion` or `.damaged` if the file doesn't start as a backup does.
    @concurrent
    public static func read(fromBackupAt file: URL) async throws -> KeyBackup? {
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        return try BackupHeader(startOf: input).lockedCopy.map(KeyBackup.init)
    }

    fileprivate init(_ copy: BackupHeader.LockedCopy) {
        self.init(text: copy.text, madeAt: Date(timeIntervalSince1970: Double(copy.madeAt) / 1000))
    }

    /// The copy as a backup's header holds it, or `nil` if its text is damaged so badly that it wouldn't fit there.
    fileprivate var inBackup: BackupHeader.LockedCopy? {
        let milliseconds = (madeAt.timeIntervalSince1970 * 1000).rounded()
        return BackupHeader.LockedCopy(text: text, madeAt: Int64(min(max(milliseconds, 0), 9_999_999_999_999)))
    }
}

extension BackupHeader {
    /// Reads the header at the start of a file, and no more of it than a header can fill. The owner may pick a huge file
    /// that isn't a backup.
    init(startOf file: FileHandle) throws {
        try self.init(startOf: file.read(upToCount: Self.maximumLength) ?? Data())
    }
}

extension UInt8 {
    fileprivate static let lineFeed = UInt8(ascii: "\n")
}
