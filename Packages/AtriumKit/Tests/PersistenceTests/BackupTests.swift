import Foundation
import GRDB
import SQLiteData
import Sealing
import Testing

@testable import Persistence

@Suite("Backups")
final class BackupTests {
    /// When the recovery code was made: 25 December 2026, 00:00:00.123 UTC.
    static let codeMadeAt = Date(timeIntervalSince1970: 1_798_156_800.123)

    /// Holds nothing but backups, so a test can see every file that writing one leaves.
    let folder: URL
    let file: URL

    init() throws {
        folder = FileManager.default.temporaryDirectory
            .appending(path: "BackupTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        file = folder.appending(path: "Atrium.backup")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: folder)
    }

    // MARK: - A round trip

    @Test("A restored device has every sealed value and every record exactly, and shows the same items")
    func roundTrip() async throws {
        let device = try MirrorFixture()
        let items = try Items(in: device)
        try await device.backup.write(to: file)

        let restored = try device.another()
        try await restored.backup.restore(from: file)

        #expect(try restored.contents(restored.backup.tables) == device.contents(device.backup.tables))
        #expect(try restored.contents(MirrorFixture.plainTables) == device.contents(MirrorFixture.plainTables))
        #expect(try restored.waitingRows() == device.waitingRows())

        // And not because both are empty or wrong.
        #expect(try restored.values("notes", items.everyKind.id) == items.everyKindOfValue)
        #expect(try restored.values("tasks", items.milk.id)?["listID"] == .text(items.groceries.id.lowercased))
        #expect(try restored.values("tasks", items.trashed.id)?["deletedAt"] != .null)
        #expect(try restored.values("notes", items.outlived.id)?["listID"] == .null)
        #expect(try restored.values("sealedNotes", items.outlived.id)?["listID"] == .text(items.erased.id.lowercased))
        #expect(try restored.erasedRows() == ["sealedLists \(items.erased.id.lowercased)"])
        #expect(try restored.waitingRows() == items.waiting.map { "sealedTasks \($0.id.lowercased)" }.sorted())
        #expect(try restored.unsent(items.milk) == ["title"])
    }

    @Test("Everything in a backup is text or an integer, which its JSON holds exactly")
    func columnTypes() throws {
        let device = try MirrorFixture()
        for table in device.backup.tables {
            let types = try device.database.read { db in try db.columns(in: table).map { $0.type.uppercased() } }
            #expect(!types.isEmpty)
            #expect(types.allSatisfy { ["TEXT", "INTEGER"].contains($0) }, "\(table)")
        }
    }

    @Test("Text and integers that are hard to write as JSON come back exactly")
    func hardValues() async throws {
        let device = try MirrorFixture()
        let texts = [
            "", "\"\\/\u{8}\u{C}\n\r\t", "\u{0}before\u{0}after\u{0}",
            "\u{1}\u{1F}\u{7F}\u{85}\u{2028}\u{2029}\u{FEFF}", "e\u{301} é 👩‍👩‍👧‍👦 \u{10FFFF}", "null", "1", "[1,2]",
            "{\"table\":\"sealedLists\",\"columns\":[]}",
        ]
        for text in texts {
            try device.fromSync("sealedLists", UUID(), asIs: ["title": text])
        }
        for (index, state) in [Int64.min, .max, 1 << 53 + 1, 0].enumerated() {
            try device.fromSync(
                #"INSERT INTO "versions" VALUES ('sealedLists', ?, 'title', '', '', ?)"#, ["\(index)", state])
        }
        try await device.backup.write(to: file)
        let restored = try device.another()
        try await restored.backup.restore(from: file)

        #expect(try restored.contents(restored.backup.tables) == device.contents(device.backup.tables))
        #expect(try restored.count("sealedLists") == texts.count)
    }

    @Test("An edit after restoring is later than the restored one, and names it as what it replaced")
    func editAfterRestoring() async throws {
        let device = try MirrorFixture()
        let list = UUID()
        // The device that made the backup had a clock an hour ahead.
        try ChangeLog.$clock.withValue({ Date() + 3600 }) {
            try device.edit(#"INSERT INTO "lists" ("id", "title") VALUES (?, 'Groceries')"#, [list.lowercased])
        }
        try device.markSent()
        let sent = try #require(try device.version("sealedLists", list, "title"))
        try await device.backup.write(to: file)
        let restored = try device.another()
        try await restored.backup.restore(from: file)
        #expect(try restored.unsent(SyncedItem("lists", list)) == [])

        try restored.edit(#"UPDATE "lists" SET "title" = 'Food'"#)

        let edit = try #require(try restored.version("sealedLists", list, "title"))
        #expect(edit["time"] as String > sent["time"])
        #expect(edit["base"] as String == sent["time"])
        #expect(try restored.unsent(SyncedItem("lists", list)) == ["title"])
    }

    @Test("Edits made while a backup is written are in it whole or not at all")
    func editsMeanwhile() async throws {
        let device = try MirrorFixture()
        let (list, photo) = (UUID(), UUID())
        try device.edit(#"INSERT INTO "lists" ("id", "title") VALUES (?, '0')"#, [list.lowercased])
        try device.edit(#"INSERT INTO "photos" ("id", "caption") VALUES (?, '0')"#, [photo.lowercased])
        // Enough to keep the backup busy between the first table and the last.
        try await device.database.write { db in
            for _ in 0..<2000 { try db.execute(sql: #"INSERT INTO "tasks" ("title") VALUES ('Task')"#) }
        }

        // Each edit gives the list and the photo, which are in different tables, the same number.
        let database = device.database
        let editing = Task.detached {
            var number = 0
            while !Task.isCancelled {
                number += 1
                try await database.write { [number] db in
                    try db.execute(sql: #"UPDATE "lists" SET "title" = ?"#, arguments: ["\(number)"])
                    try db.execute(sql: #"UPDATE "photos" SET "caption" = ?"#, arguments: ["\(number)"])
                }
            }
        }
        // Until an edit is made while one is written, which is nearly always the first time.
        var wasEdited = false
        for _ in 0..<50 where !wasEdited {
            let before = try device.values("lists", list)
            try await device.backup.write(to: file)
            wasEdited = try device.values("lists", list) != before
        }
        editing.cancel()
        _ = await editing.result
        #expect(wasEdited)

        let restored = try device.another()
        try await restored.backup.restore(from: file)
        let title = try #require(try restored.values("lists", list)?["title"])
        #expect(try restored.values("photos", photo)?["caption"] == title)
    }

    // MARK: - Files that aren't whole

    @Test("A backup that was cut, changed, reordered or added to is refused, and changes nothing")
    func damaged() async throws {
        let device = try MirrorFixture()
        try device.addLongLists()
        try await device.backup.write(to: file)
        let backup = try Data(contentsOf: file)
        let headerLength = try BackupHeader(startOf: backup).bytes.count
        let starts = Array(stride(from: headerLength, to: backup.count, by: BackupOpener.chunkLength))
        try #require(starts.count == 4)
        let restored = try device.another()

        for start in starts {
            for length in [start - 1, start, start + 1, start + 17] {
                try await expectRefused(backup.prefix(length), by: restored, "cut to \(length)")
            }
        }
        try await expectRefused(backup.dropLast(), by: restored, "without the last byte")

        for index in starts.flatMap({ [$0, $0 + 100_000, $0 - 1] }) + [backup.count - 1] {
            var changed = backup
            changed[index] ^= 0x01
            try await expectRefused(changed, by: restored, "byte \(index) changed")
        }

        let chunks = starts.map { backup[$0...].prefix(BackupOpener.chunkLength) }
        let orders = [
            [1, 0, 2, 3], [0, 2, 1, 3], [0, 0, 1, 2, 3], [0, 1, 2, 3, 3], [1, 2, 3], [0, 2, 3], [0, 1, 2],
        ]
        for order in orders {
            let reordered = order.reduce(into: backup.prefix(headerLength)) { $0.append(chunks[$1]) }
            try await expectRefused(reordered, by: restored, "chunks \(order)")
        }

        for extra in [Data([0]), Data(count: 16), Data(count: 2 * BackupOpener.chunkLength), backup] {
            try await expectRefused(backup + extra, by: restored, "\(extra.count) bytes added")
        }

        #expect(restored.keys.keyring?.current == device.keyring.current)

        // The whole one restores, on the same device.
        try backup.write(to: file)
        try await restored.backup.restore(from: file)
        #expect(try restored.contents(restored.backup.tables) == device.contents(device.backup.tables))
    }

    @Test("A backup whose header was cut or changed anywhere is refused, and changes nothing")
    func damagedHeader() async throws {
        let device = try MirrorFixture()
        try device.saveLockedCopy()
        _ = try Items(in: device)
        try await device.backup.write(to: file)
        let backup = try Data(contentsOf: file)
        let restored = try device.another()
        for index in 0..<(try BackupHeader(startOf: backup).bytes.count) {
            try await expectRefused(backup.prefix(index), by: restored, "cut to \(index)")
            var changed = backup
            changed[index] ^= 0x01
            try await expectRefused(changed, by: restored, "byte \(index) changed")
        }
    }

    /// Checks that `device`, which is empty, refuses to restore these bytes and stays empty.
    private func expectRefused(_ contents: Data, by device: MirrorFixture, _ damage: String) async throws {
        try contents.write(to: file)
        await #expect(throws: BackupError.self, "\(damage)") { try await device.backup.restore(from: file) }
        #expect(try device.everything().values.allSatisfy(\.isEmpty), "\(damage)")
    }

    @Test("Contents that no Atrium writes are refused, and change nothing, even sealed with the right key")
    func foreignContents() async throws {
        let device = try MirrorFixture()
        let list = #"{"table":"sealedLists","columns":["id","title"]}"# + "\n" + #"["0f8f","hq1.x"]"# + "\n"
        for (contents, isAllowed) in [
            (list, true), (#"["0f8f","hq1.x"]"# + "\n", false), (list + "[1\n", false), (list + "{}\n", false),
        ] {
            let header = BackupHeader(key: device.keyring.current, lockedCopy: nil)
            var sealer = BackupSealer(header, key: device.keyring.current)
            let body = try (Data(contents.utf8) as NSData).compressed(using: .zlib) as Data
            try (header.bytes + sealer.seal(body) + sealer.finish()).write(to: file)
            let restored = try device.another()
            if isAllowed {
                try await restored.backup.restore(from: file)
                #expect(try restored.count("sealedLists") == 1)
            } else {
                await #expect(throws: (any Error).self, "\(contents)") { try await restored.backup.restore(from: file) }
                #expect(try restored.everything().values.allSatisfy(\.isEmpty), "\(contents)")
            }
        }
    }

    @Test("The error says what's wrong with the file")
    func errors() async throws {
        let device = try MirrorFixture()
        try await device.backup.write(to: file)
        let backup = try Data(contentsOf: file)
        let files: [(Data, BackupError)] = [
            (Data("Dear diary".utf8), .notABackup), (Data(), .notABackup),
            (Data("ab2".utf8) + backup.dropFirst(3), .newerVersion),
            (backup.dropLast(), .damaged), (backup.prefix(40), .damaged),
        ]
        let restored = try device.another()
        for (contents, error) in files {
            try contents.write(to: file)
            await #expect(throws: error) { try await restored.backup.restore(from: file) }
        }
        let missing = folder.appending(path: "nothing here")
        await #expect(throws: CocoaError.self) { try await restored.backup.restore(from: missing) }
    }

    @Test("Only the start of a file is read to see if it's a backup")
    func readsOnlyTheStart() throws {
        try Data(repeating: 0x20, count: 100_000).write(to: file)
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        #expect(throws: BackupError.notABackup) { try BackupHeader(startOf: input) }
        #expect(try input.offset() == 4096)
    }

    // MARK: - Where it restores

    @Test("Restoring twice is the same as restoring once")
    func twice() async throws {
        let device = try MirrorFixture()
        try device.saveLockedCopy()
        _ = try Items(in: device)
        try await device.backup.write(to: file)
        let restored = try device.another()
        try await restored.backup.restore(from: file)
        let once = try restored.everything()

        await #expect(throws: BackupError.notEmpty) { try await restored.backup.restore(from: file) }
        #expect(try restored.everything() == once)
    }

    @Test(
        "An Atrium that holds anything stays as it is",
        arguments: [
            #"INSERT INTO "sealedPhotos" ("id") VALUES ('0f8fad5b-d9cb-469f-a165-70867728950e')"#,
            #"INSERT INTO "erasedRows" ("tableName", "id") VALUES ('sealedLists', 'x')"#,
            #"INSERT INTO "unopenedRows" ("tableName", "id") VALUES ('sealedLists', 'x')"#,
            #"INSERT INTO "versions" VALUES ('sealedLists', 'x', 'title', '', '', 0)"#,
        ])
    func notEmpty(sql: String) async throws {
        let device = try MirrorFixture()
        _ = try Items(in: device)
        try await device.backup.write(to: file)
        let restored = try device.another()
        try restored.fromSync(sql)
        let before = try restored.everything()

        await #expect(throws: BackupError.notEmpty) { try await restored.backup.restore(from: file) }
        #expect(try restored.everything() == before)
    }

    // MARK: - Keys

    @Test("With only the file and the recovery code, a new device gets everything back")
    func fileAndCode() async throws {
        let device = try MirrorFixture()
        let code = try device.saveLockedCopy()
        _ = try Items(in: device)
        try await device.backup.write(to: file)

        let newDevice = try MirrorFixture(withKey: false)
        let store = InMemoryKeyStore()
        let manager = KeyManager(
            store: store, database: newDevice.database, keys: newDevice.keys, mirror: MirrorFixture.mirror)
        let empty = try newDevice.everything()
        await #expect(throws: BackupError.missingKey(device.keyring.current.id)) {
            try await newDevice.backup.restore(from: file)
        }
        let lockedCopy = try #require(try await KeyBackup.read(fromBackupAt: file))
        await #expect(throws: KeyManagerError.lockedKeys(.wrongCode)) {
            try await manager.recover(with: .generate(), from: lockedCopy)
        }
        #expect(try store.keys().isEmpty)
        #expect(try newDevice.everything() == empty)

        try await manager.recover(with: code, from: lockedCopy)
        try await newDevice.backup.restore(from: file)

        #expect(try newDevice.everything() == device.everything())
        #expect(try newDevice.count("notes") == 2)
        #expect(try await manager.refresh().backup == .complete(madeAt: Self.codeMadeAt))
    }

    @Test("A backup made before there was a recovery code opens with the key")
    func noCode() async throws {
        let device = try MirrorFixture()
        _ = try Items(in: device)
        try await device.backup.write(to: file)
        #expect(try await KeyBackup.read(fromBackupAt: file) == nil)

        let restored = try device.another()
        try await restored.backup.restore(from: file)
        #expect(try restored.everything() == device.everything())
    }

    @Test("While the code doesn't lock the current key, the file and the code still bring back what they can")
    func incompleteLockedCopy() async throws {
        // An older key arrives after the code was made. It seals new values, and the code doesn't lock it.
        let device = try MirrorFixture()
        let code = try device.saveLockedCopy()
        let (before, after) = (UUID(), UUID())
        try device.edit(#"INSERT INTO "lists" ("id", "title") VALUES (?, 'Before')"#, [before.lowercased])
        let older = ContentKey.generate()
        device.keys.update(Keyring(current: older, previous: [device.keyring.current]))
        try device.edit(#"INSERT INTO "lists" ("id", "title") VALUES (?, 'After')"#, [after.lowercased])
        try await device.backup.write(to: file)

        let newDevice = try MirrorFixture(withKey: false)
        let lockedCopy = try #require(try await KeyBackup.read(fromBackupAt: file))
        newDevice.keys.update(Keyring(current: try lockedCopy.lockedKeys.get().unlock(with: code)[0]))
        try await newDevice.backup.restore(from: file)
        #expect(try newDevice.values("lists", before)?["title"] == .text("Before"))
        #expect(try newDevice.waitingRows() == ["sealedLists \(after.lowercased)"])

        // The other key arrives later, through iCloud Keychain.
        newDevice.keys.update(Keyring(current: older, previous: [device.keyring.current]))
        try newDevice.openWaitingRows()
        #expect(try newDevice.everything() == device.everything())
    }

    @Test("The locked copy that was made later stays", arguments: [-1.0, 0, 1])
    func laterLockedCopy(seconds: Double) async throws {
        let device = try MirrorFixture()
        try device.saveLockedCopy()
        try await device.backup.write(to: file)
        let restored = try device.another()
        let there = KeyBackup(text: "hqr1.there", madeAt: Self.codeMadeAt + seconds)
        try await restored.database.write { try there.save(in: $0) }

        try await restored.backup.restore(from: file)

        let expected = seconds > 0 ? there : try device.lockedCopy()
        #expect(try restored.lockedCopy() == expected)
    }

    @Test("A locked copy with a wrong date is still backed up, and one that's no copy at all doesn't stop a backup")
    func strangeLockedCopies() async throws {
        let device = try MirrorFixture()
        _ = try Items(in: device)
        for (date, kept) in [(-5.0, 0.0), (.infinity, 9_999_999_999.999)] {
            let copy = KeyBackup(text: "hqr2.newer", madeAt: Date(timeIntervalSince1970: date))
            try await device.database.write { try copy.save(in: $0) }
            try await device.backup.write(to: file)
            let read = try await KeyBackup.read(fromBackupAt: file)
            #expect(read == KeyBackup(text: "hqr2.newer", madeAt: Date(timeIntervalSince1970: kept)))
        }

        try await device.database.write { try KeyBackup(text: "two\nlines", madeAt: Date()).save(in: $0) }
        try await device.backup.write(to: file)
        #expect(try await KeyBackup.read(fromBackupAt: file) == nil)
        let restored = try device.another()
        try await restored.backup.restore(from: file)
        #expect(try restored.contents(restored.backup.tables) == device.contents(device.backup.tables))
    }

    // MARK: - Versions of Atrium

    @Test("A backup from before a table and a column existed restores, and the column takes its default")
    func olderBackup() async throws {
        let device = try MirrorFixture()
        let items = try Items(in: device)
        try await device.backup.write(to: file)

        let newer = try NewerAtrium(column: true, table: true, keys: device.keys)
        try await newer.backup.restore(from: file)

        let colors = try await newer.database.read { try String.fetchSet($0, sql: #"SELECT "color" FROM "tasks""#) }
        #expect(colors == ["green"])
        let milk = try await newer.database.read { db in
            try String.fetchOne(
                db, sql: #"SELECT "title" FROM "tasks" WHERE "id" = ?"#, arguments: [items.milk.id.lowercased])
        }
        #expect(milk == "Oat milk")
    }

    @Test(
        "A backup with a table or a column this version doesn't have is refused, not cut down",
        arguments: [(true, false), (false, true)]
    )
    func newerBackup(column: Bool, table: Bool) async throws {
        let device = try MirrorFixture()
        let newer = try NewerAtrium(column: column, table: table, keys: device.keys)
        try await newer.database.write { try $0.execute(sql: #"INSERT INTO "lists" DEFAULT VALUES"#) }
        try await newer.backup.write(to: file)
        let empty = try device.everything()

        await #expect(throws: BackupError.newerVersion) { try await device.backup.restore(from: file) }
        #expect(try device.everything() == empty)
    }

    /// From `scripts/sealing-reference.py`, written from docs/privacy/encryption-format.md. It's the backup in that
    /// page's test vectors, and `0123-4567-89AB-CDEF-GHJK-MNPQ-RSWX` is its recovery code.
    static let independentBackup = """
        YWIxLjkxNzBlNDFmLndNSEN3OFRGeHNmSXljckx6TTNPejlEUjB0UFUxZGJYMk5uYTI5emQzdDg9CmhxcjEuOTE3MGU0MWYub0tHaW82U2xw\
        cWVvcWFxcjVDejRDaUZ2WWVORzdtdXd4MXpkY2dpclBYTW9xeHFhRTRjM1VkUmlhK24xN2Ivdk1NSFlLbG5obFRDdE81M0gKMTc5ODE1Njgw\
        MDEyMwpw2EMp0E/+tj6/AHgzvqLzgmT2LvnfWkdo5zM732KpX5YPzluCBR9Nr3yaGTrXp+oYthtsAeZB9tWTuCq2xd24jr0CYrt0Pe1PboEh\
        WITYvhYp+CuDSD9j3x4iwkiWBirUi7B0WqayleYfLUR9UBbZp/75Zi9GkSzTdFVMv/LAF0sy3sWBYPWh37MmNAofJAYuW4jf3GYJwuCFm004\
        1dD/8VODfKcrivYlvt7WQRdn4qL/5ATwWcbW5W6eRP3pViIGVnyGz0mowrADOLoVwUGt0TCcKNbJaJTBSnlWHKFPHLcJRKTaLqsWP2nRz5NV\
        nvpKXjoCWlzKszXjsTR15EacHgWrtQp0mJY/Emvn7+OAWczyY4ag94/qbSR16gPpfNs2IYY75fbOGbVkvvdYAtgrMlqKkOi4jQd/ycPjPza8\
        JQ1YqHxtNR4fbBb5xKz3KAnIlyWBEBluxojfqGC4baTomqxImQLrh8Ii9qmu9AU0BnluMABQ2fSL7WmYSsJ19wyjv5ht57OJVdoXB2r8ymFE\
        W3GJjLIyeam5Qr8rM0q9AgjiMBwrzXB0VXFj3aAvTOli6nHg07kYfvRodikb1bpCxf3/Z4zNQ/yfeOOuYGJAv0oFcO3okfV3OD7N7pQODJbi\
        4qQRq7Y82GlIZ94RvdEAv71+aOdVm1sy2mMeUEy+C2GO+jeEhvR4w9MDkdhExPaI8u3c/qa60OQz+gv+bY6XZO6Nf4OGs/RezVFeMDyaIL9M\
        0paBLxZGS+acJYC2BviBvGvCUBaqsrqcVIdqrZxHg3MKI/vQjcBs29TkxjHrJLs=
        """

    @Test("A backup that an independent implementation made restores with its recovery code")
    func independent() async throws {
        try #require(Data(base64Encoded: Self.independentBackup)).write(to: file)
        let device = try MirrorFixture(withKey: false)
        let store = InMemoryKeyStore()
        let manager = KeyManager(
            store: store, database: device.database, keys: device.keys, mirror: MirrorFixture.mirror)
        let lockedCopy = try #require(try await KeyBackup.read(fromBackupAt: file))
        #expect(lockedCopy.madeAt == Self.codeMadeAt)
        try await manager.recover(
            with: try RecoveryCode(typed: "0123-4567-89AB-CDEF-GHJK-MNPQ-RSWX"), from: lockedCopy)
        try await device.backup.restore(from: file)

        let groceries = try #require(UUID(uuidString: "0f8fad5b-d9cb-469f-a165-70867728950e"))
        let errands = try #require(UUID(uuidString: "7c9e6679-7425-40de-944b-e07fc1f90ae7"))
        let milk = try #require(UUID(uuidString: "16fd2706-8baf-433b-82eb-8c7fada847da"))
        let stamps = try #require(UUID(uuidString: "886313e1-3b8a-5372-9b90-0c9aee199e5d"))
        #expect(try device.values("lists", groceries)?["title"] == .text("Café ☕"))
        #expect(
            try device.values("tasks", milk) == [
                "id": .text(milk.lowercased), "listID": .text(groceries.lowercased), "title": .text("Milk"),
                "isDone": .integer(1), "deletedAt": .null,
            ])
        #expect(try device.values("tasks", stamps)?["title"] == .text("Stamps"))
        #expect(try device.values("tasks", stamps)?["listID"] == .null)
        #expect(try device.waitingRows() == [])
        #expect(try device.count("versions") == 2)
        let title = try #require(try device.version("sealedLists", groceries, "title"))
        #expect(title["time"] == "1798156800123-000000-0123456789abcdef")
        #expect(title["base"] == "1798156740000-000000-fedcba9876543210")
        #expect(title["state"] == 1)
        #expect(try device.erasedRows() == ["sealedLists \(errands.lowercased)"])
    }

    // MARK: - The file

    @Test("A backup shows none of the owner's words, and no table name or item ID")
    func nothingReadable() async throws {
        let device = try MirrorFixture()
        try device.saveLockedCopy()
        let items = try Items(in: device)
        try await device.backup.write(to: file)
        let backup = try Data(contentsOf: file)

        #expect(backup.contains(device.keyring.current.id.rawValue))
        let words = ["Groceries", "Oat milk", "Pancakes", "tasks", "sealedTasks", "versions", "title", "hq1."]
        for word in words + items.all.map(\.id.lowercased) {
            #expect(!backup.contains(word), "\(word)")
        }
    }

    @Test("A backup that can't be finished leaves the one that was there, and no other file")
    func failsPartway() async throws {
        let device = try MirrorFixture()
        try device.addLongLists()
        try await device.backup.write(to: file)
        let before = try Data(contentsOf: file)

        // Reading the last table fails, once most of the backup is written.
        try await device.database.write { try $0.execute(sql: #"DROP TABLE "versions""#) }
        await #expect(throws: DatabaseError.self) { try await device.backup.write(to: file) }
        #expect(try Data(contentsOf: file) == before)
        #expect(try files() == [file.lastPathComponent])
    }

    @Test("A backup that can't be moved into place leaves no file")
    func cannotMove() async throws {
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        let device = try MirrorFixture()
        await #expect(throws: POSIXError.self) { try await device.backup.write(to: file) }
        #expect(try files() == [file.lastPathComponent])
    }

    @Test("Without a key there's no backup, and the one that was there stays")
    func noKey() async throws {
        try Data("an older backup".utf8).write(to: file)
        let device = try MirrorFixture(withKey: false)
        await #expect(throws: BackupError.noKey) { try await device.backup.write(to: file) }
        #expect(try Data(contentsOf: file) == Data("an older backup".utf8))
        #expect(try files() == [file.lastPathComponent])
    }

    @Test("A new backup takes the place of the old one")
    func replaces() async throws {
        let device = try MirrorFixture()
        try await device.backup.write(to: file)
        _ = try Items(in: device)
        try await device.backup.write(to: file)
        #expect(try files() == [file.lastPathComponent])
        let restored = try device.another()
        try await restored.backup.restore(from: file)
        #expect(try restored.everything() == device.everything())
    }

    /// The names of the files in the folder.
    private func files() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))
    }
}

/// Made-up items in every state that a backup must keep.
private struct Items {
    let groceries = SyncedItem("lists", UUID())
    /// In `groceries`, with an edit that hasn't been sent.
    let milk = SyncedItem("tasks", UUID())
    let trashed = SyncedItem("tasks", UUID())
    /// A list that was erased. The erase hasn't been sent.
    let erased = SyncedItem("lists", UUID())
    /// A note that referred to `erased`.
    let outlived = SyncedItem("notes", UUID())
    /// A note with a value of every kind.
    let everyKind = SyncedItem("notes", UUID())
    /// Tasks from another device: one with a damaged title, and one whose list hasn't arrived.
    let waiting = [SyncedItem("tasks", UUID()), SyncedItem("tasks", UUID())]

    let everyKindOfValue: [String: PlainValue]

    var all: [SyncedItem] {
        [groceries, milk, trashed, erased, outlived, everyKind] + waiting
    }

    init(in device: MirrorFixture) throws {
        for (list, title) in [(groceries, "Groceries"), (erased, "Errands")] {
            try device.edit(#"INSERT INTO "lists" ("id", "title") VALUES (?, ?)"#, [list.id.lowercased, title])
        }
        for (task, title) in [(milk, "Milk"), (trashed, "Butter")] {
            try device.edit(
                #"INSERT INTO "tasks" ("id", "listID", "title") VALUES (?, ?, ?)"#,
                [task.id.lowercased, groceries.id.lowercased, title])
        }
        try device.edit(
            #"INSERT INTO "notes" ("id", "listID", "title") VALUES (?, ?, 'Pancakes')"#,
            [outlived.id.lowercased, erased.id.lowercased])
        let blob = Data((0...255).map { UInt8($0) })
        let long = String(repeating: "Long text with a 🥞 in it. ", count: 4000)
        everyKindOfValue = [
            "id": .text(everyKind.id.lowercased), "listID": .null, "title": .text("🥞\n\"é\"\\\u{0}"),
            "body": .text(long), "isPinned": .integer(.min), "score": .real(0.1 + 0.2), "thumbnail": .blob(blob),
            "color": .null, "extra": .real(-1.5e300), "deletedAt": .null,
        ]
        try device.edit(
            """
            INSERT INTO "notes" ("id", "title", "body", "isPinned", "score", "thumbnail", "color", "extra")
            VALUES (?, ?, ?, ?, ?, ?, NULL, ?)
            """,
            [everyKind.id.lowercased, "🥞\n\"é\"\\\u{0}", long, Int64.min, 0.1 + 0.2, blob, -1.5e300])
        try device.markSent()

        try device.edit(#"UPDATE "tasks" SET "title" = 'Oat milk' WHERE "id" = ?"#, [milk.id.lowercased])
        try device.moveToTrash(trashed, erased)
        try device.erase(erased)
        try device.fromSync("sealedTasks", waiting[0].id, asIs: ["title": "hq1.damaged"])
        try device.fromSync(
            "sealedTasks", waiting[1].id, sealing: ["title": .text("Eggs")], asIs: ["listID": UUID().lowercased])
    }
}

/// The database as a later version of Atrium would have it: tasks have a color, or there's a table of tags, or both.
private struct NewerAtrium {
    let database: any DatabaseWriter
    let backup: Backup

    init(column: Bool, table: Bool, keys: SealingKeys) throws {
        var tables = MirrorFixture.mirror.tables
        var migrator = MirrorFixture.migrator
        if column {
            tables[1] = SyncedTable("tasks", sealing: ["title", "isDone", "color"], belongsTo: ["listID": "lists"])
            migrator.registerMigration("Add colors") { db in
                try db.execute(
                    sql: """
                        ALTER TABLE "tasks" ADD COLUMN "color" TEXT NOT NULL DEFAULT 'green';
                        ALTER TABLE "sealedTasks" ADD COLUMN "color" TEXT;
                        """)
            }
        }
        if table {
            tables.append(SyncedTable("tags", sealing: ["name"]))
            migrator.registerMigration("Create tags") { db in
                for table in ["tags", "sealedTags"] {
                    try db.execute(
                        sql: """
                            CREATE TABLE "\(table)" (
                                "id" TEXT PRIMARY KEY NOT NULL, "name" TEXT, "deletedAt" TEXT
                            ) STRICT
                            """)
                }
            }
        }
        let mirror = SealedMirror(tables)
        database = try withDependencies {
            $0.context = .test
        } operation: { [migrator] in
            try AtriumDatabase.open(
                at: URL(filePath: "/unused/in/tests.sqlite"), keys: keys, migrator: migrator, mirror: mirror)
        }
        backup = Backup(database: database, keys: keys, mirror: mirror)
    }
}

extension Data {
    fileprivate func contains(_ text: String) -> Bool {
        range(of: Data(text.utf8)) != nil
    }
}

extension MirrorFixture {
    fileprivate static let plainTables = mirror.tables.map(\.name)

    fileprivate var backup: Backup {
        Backup(database: database, keys: keys, mirror: Self.mirror)
    }

    /// Another device of the same owner, with the key and nothing else.
    fileprivate func another() throws -> MirrorFixture {
        let device = try MirrorFixture(withKey: false)
        device.keys.update(keyring)
        return device
    }

    /// Every row of these tables, by table: a dictionary from column to value.
    fileprivate func contents(_ tables: [String]) throws -> [String: Set<[String: DatabaseValue]>] {
        try database.read { db in
            try tables.reduce(into: [:]) { contents, table in
                let rows = try Row.fetchAll(db, sql: "SELECT * FROM \(table.quoted)")
                contents[table] = Set(
                    rows.map { Dictionary(uniqueKeysWithValues: zip($0.columnNames, $0.databaseValues)) })
            }
        }
    }

    /// Every row that a restore could write.
    fileprivate func everything() throws -> [String: Set<[String: DatabaseValue]>] {
        try contents(backup.tables + Self.plainTables + ["unopenedRows", "keyBackup"])
    }

    /// Makes a recovery code, and saves the copy of the keys that it locks.
    @discardableResult
    fileprivate func saveLockedCopy() throws -> RecoveryCode {
        let code = RecoveryCode.generate()
        let copy = KeyBackup(try LockedKeys.lock([keyring.current], with: code), madeAt: BackupTests.codeMadeAt)
        try database.write { try copy.save(in: $0) }
        return code
    }

    fileprivate func lockedCopy() throws -> KeyBackup? {
        try database.read { try KeyBackup.read(from: $0) }
    }

    /// Adds enough for a backup of four chunks: random text, because that barely compresses. It's too long for a sealed
    /// value, so these lists wait, and opening them takes no time.
    fileprivate func addLongLists() throws {
        for _ in 0..<6 {
            let random = Data((0..<600_000).map { _ in UInt8.random(in: .min ... .max) })
            try fromSync("sealedLists", UUID(), asIs: ["title": random.base64EncodedString()])
        }
    }

    /// The record of a field's last edit.
    fileprivate func version(_ table: String, _ id: UUID, _ column: String) throws -> Row? {
        try database.read { db in
            try Row.fetchOne(
                db, sql: #"SELECT * FROM "versions" WHERE "tableName" = ? AND "id" = ? AND "columnName" = ?"#,
                arguments: [table, id.lowercased, column])
        }
    }

    /// The columns of an item whose last edits haven't been sent.
    fileprivate func unsent(_ item: SyncedItem) throws -> [String] {
        try database.read { db in
            try String.fetchAll(
                db, sql: #"SELECT "columnName" FROM "versions" WHERE "tableName" = ? AND "id" = ? AND "state" <> 0"#,
                arguments: [SyncedTable.sealedName(of: item.table), item.id.lowercased])
        }
    }
}
