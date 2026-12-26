import Foundation
import GRDB
import SQLiteData
import Sealing
import Testing

@testable import Persistence

/// The folder the two halves of the drill share, if `make restore-drill` runs them.
private let drillFolder = ProcessInfo.processInfo.environment["ATRIUM_RESTORE_DRILL"].map {
    URL(filePath: $0, directoryHint: .isDirectory)
}

/// `make restore-drill`: a device with 50,000 made-up items is backed up and its database deleted. Then another process
/// gets everything back from the file and the recovery code.
///
/// Each half runs in a process of its own, so nothing in memory helps the second.
@Suite("The restore drill", .serialized, .enabled(if: drillFolder != nil))
@MainActor
struct RestoreDrill {
    let folder: URL
    let file: URL
    let codeFile: URL
    /// What the first process had, as `dump(_:)` writes it.
    let expectedFile: URL

    init() throws {
        folder = try #require(drillFolder)
        file = folder.appending(path: "Atrium.backup")
        codeFile = folder.appending(path: "recovery-code.txt")
        expectedFile = folder.appending(path: "expected.jsonl")
    }

    @Test("50,000 items are backed up within 10 seconds, without holding up the main thread")
    func backUp() async throws {
        try? FileManager.default.removeItem(at: folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let device = try Device(at: folder.appending(path: "Atrium.sqlite"))
        try await device.manager.makeFirstKey()
        let code = RecoveryCode.generate()
        try await device.manager.saveRecoveryCode(code)
        try code.formatted.write(to: codeFile, atomically: true, encoding: .utf8)
        try await measure("Filling Atrium") { try await device.database.write(fill) }
        try await device.database.read(dump).write(to: expectedFile)

        let backup = try await measure("Backing up") { try await device.backup.write(to: file) }
        let size = try #require(try file.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        print("The backup is \(size.formatted(.byteCount(style: .file)))")
        #expect(backup.time < .seconds(10))
        #expect(backup.mainThreadBlocked < .milliseconds(250))

        try device.delete()
    }

    @Test("The file and the recovery code bring every item back exactly, without holding up the main thread")
    func restore() async throws {
        let device = try Device(at: folder.appending(path: "Restored.sqlite"))
        let code = try RecoveryCode(typed: String(contentsOf: codeFile, encoding: .utf8))
        let keys = try await measure("Getting the keys back") {
            let lockedCopy = try #require(try await KeyBackup.read(fromBackupAt: file))
            try await device.manager.recover(with: code, from: lockedCopy)
        }
        let restore = try await measure("Restoring") { try await device.backup.restore(from: file) }
        for part in [keys, restore] { #expect(part.mainThreadBlocked < .milliseconds(250)) }

        let restored = try await device.database.read(dump).split(separator: UInt8(ascii: "\n"))
        let expected = try Data(contentsOf: expectedFile).split(separator: UInt8(ascii: "\n"))
        let different = zip(restored, expected).filter { $0 != $1 }.count
        print("Compared \(expected.count.formatted()) rows. \(different) differ.")
        #expect(expected.count > 300_000)
        #expect(restored.count == expected.count)
        #expect(different == 0)
        guard case .complete = try await device.manager.refresh().backup else {
            Issue.record("The locked copy of the keys isn't back")
            return
        }

        try device.delete()
    }

    // MARK: - The device

    /// Atrium's database in a file, as the app opens it, with a key store of its own.
    private struct Device {
        let url: URL
        let database: any DatabaseWriter
        let manager: KeyManager
        let backup: Backup

        init(at url: URL) throws {
            self.url = url
            let keys = SealingKeys()
            let database = try withDependencies {
                $0.context = .live
            } operation: {
                try AtriumDatabase.open(
                    at: url, keys: keys, migrator: MirrorFixture.migrator, mirror: MirrorFixture.mirror)
            }
            self.database = database
            manager = KeyManager(
                store: InMemoryKeyStore(), database: database, keys: keys, mirror: MirrorFixture.mirror)
            backup = Backup(database: database, keys: keys, mirror: MirrorFixture.mirror)
        }

        func delete() throws {
            try database.close()
            for suffix in ["", "-wal", "-shm"] {
                try? FileManager.default.removeItem(atPath: url.path(percentEncoded: false) + suffix)
            }
            #expect(!FileManager.default.fileExists(atPath: url.path(percentEncoded: false)))
        }
    }

    /// Adds 50,000 items, then trashes, erases and edits some of them. Everything before the last edits is marked as
    /// sent.
    private nonisolated func fill(_ db: Database) throws {
        let mirror = MirrorFixture.mirror
        let lists = (0..<500).map { _ in UUID() }
        let tasks = (0..<35_000).map { _ in UUID() }
        let notes = (0..<10_000).map { _ in UUID() }

        let addList = try db.makeStatement(sql: #"INSERT INTO "lists" ("id", "title") VALUES (?, ?)"#)
        for (index, id) in lists.enumerated() {
            try addList.execute(arguments: [id.lowercased, text(index, words: 2)])
        }
        let addTask = try db.makeStatement(
            sql: #"INSERT INTO "tasks" ("id", "listID", "title", "isDone") VALUES (?, ?, ?, ?)"#)
        for (index, id) in tasks.enumerated() {
            let list = index.isMultiple(of: 5) ? nil : lists[index % lists.count].lowercased
            try addTask.execute(arguments: [id.lowercased, list, text(index, words: 5), index.isMultiple(of: 3)])
        }
        let addNote = try db.makeStatement(
            sql: """
                INSERT INTO "notes" ("id", "listID", "title", "body", "isPinned", "score", "thumbnail", "extra")
                VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                """)
        for (index, id) in notes.enumerated() {
            let blob = index.isMultiple(of: 10) ? Data(text(index, words: 40).utf8) : nil
            try addNote.execute(arguments: [
                id.lowercased, lists[index % lists.count].lowercased, text(index, words: 4), text(index, words: 150),
                index, Double(index) / 4, blob, index.isMultiple(of: 2) ? index : "\(index)",
            ])
        }
        let addLink = try db.makeStatement(sql: #"INSERT INTO "links" ("fromID", "toID", "label") VALUES (?, ?, ?)"#)
        for index in 0..<1500 {
            let (from, to) = (lists[index % lists.count], lists[(index * 7 + 1) % lists.count])
            try addLink.execute(arguments: [from.lowercased, to.lowercased, text(index, words: 1)])
        }
        let addPhoto = try db.makeStatement(
            sql: #"INSERT INTO "photos" ("taskID", "noteID", "caption") VALUES (?, ?, ?)"#)
        for index in 0..<3000 {
            try addPhoto.execute(arguments: [
                tasks[index * 11].lowercased, notes[index * 3].lowercased, text(index, words: 8),
            ])
        }

        let trashedTasks = tasks.prefix(2000).map { SyncedItem("tasks", $0) }
        try mirror.moveToTrash(lists.prefix(20).map { SyncedItem("lists", $0) } + trashedTasks, in: db)
        try mirror.erase(lists.prefix(5).map { SyncedItem("lists", $0) } + trashedTasks.prefix(500), in: db)
        try db.execute(
            sql: """
                UPDATE "versions" SET "base" = '', "state" = 0;
                UPDATE "erasedRows" SET "state" = 0;
                """)
        let rename = try db.makeStatement(sql: #"UPDATE "tasks" SET "title" = ? WHERE "id" = ?"#)
        for (index, id) in tasks.suffix(3000).enumerated() {
            try rename.execute(arguments: [text(index, words: 6), id.lowercased])
        }
        try mirror.erase(trashedTasks.suffix(300), in: db)
    }

    /// Made-up text, the same each time.
    private nonisolated func text(_ index: Int, words count: Int) -> String {
        let words = [
            "amber", "basalt", "café", "drizzle", "ember", "fjord", "gravel", "harbor", "\"iris\"", "juniper", "kelp",
            "lantern", "meadow", "nutmeg", "orchard", "pebble", "quartz", "ripple", "saffron", "tundra", "🥞", "velvet",
            "willow", "zephyr\n",
        ]
        return (0..<count).map { words[(index &* 31 &+ $0 &* ($0 &+ index % 13)) % words.count] }
            .joined(separator: " ") + " \(index)"
    }

    /// Every value that a restore must bring back, readable and sealed, as a line of JSON for each row, in a fixed order.
    private nonisolated func dump(_ db: Database) throws -> Data {
        let mirror = MirrorFixture.mirror.tables
        let tables = [
            ("erasedRows", ["tableName", "id"]), ("versions", ["tableName", "id", "columnName"]),
            ("unopenedRows", ["tableName", "id"]),
        ]
        var lines = Data()
        for (table, order) in tables + mirror.flatMap({ [($0.name, ["id"]), ($0.sealedName, ["id"])] }) {
            let values = try db.columns(in: table).map { column in
                let name = column.name.quoted
                let value = "iif(typeof(\(name)) = 'blob', json_object('hex', lower(hex(\(name)))), \(name))"
                return "'\(column.name)', \(column.type == "BLOB" ? "json(\(value))" : name)"
            }
            let rows = try String.fetchCursor(
                db,
                sql: """
                    SELECT json_object('table', '\(table)', \(values.joined(separator: ", "))) FROM \(table.quoted)
                    ORDER BY \(order.map(\.quoted).joined(separator: ", "))
                    """)
            while let row = try rows.next() { lines.append(contentsOf: (row + "\n").utf8) }
        }
        return lines
    }

    // MARK: - Measuring

    /// Runs `work`, prints how long it took and the longest that the main thread was blocked meanwhile, and returns both.
    @discardableResult
    private func measure(
        _ name: String, _ work: () async throws -> Void
    ) async rethrows -> (time: Duration, mainThreadBlocked: Duration) {
        // It asks the main thread to answer, over and over. The longest wait for an answer is the longest it was blocked.
        let watch = Task.detached {
            var longest = Duration.zero
            while !Task.isCancelled {
                longest = max(longest, await ContinuousClock().measure { await MainActor.run {} })
                try? await Task.sleep(for: .milliseconds(1))
            }
            return longest
        }
        defer { watch.cancel() }
        let start = ContinuousClock.now
        try await work()
        let time = ContinuousClock.now - start
        watch.cancel()
        let blocked = await watch.value
        print(
            "\(name) took \(time.formatted(.units(allowed: [.seconds], fractionalPart: .show(length: 2)))).",
            "The main thread was blocked for \(blocked.formatted(.units(allowed: [.milliseconds]))) at most.")
        return (time, blocked)
    }
}
