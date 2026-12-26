import Foundation
import GRDB
import Sealing
import Testing

@testable import Persistence

@Suite("Looking after the keys")
struct KeyManagerTests {
    static let monday = Date(timeIntervalSince1970: 1_800_000_000)
    static let tuesday = monday.addingTimeInterval(86_400)

    /// A database without the key, the stand-in key store, and a key manager for them whose clock says Monday.
    struct Setup {
        let fixture: MirrorFixture
        let store: InMemoryKeyStore
        let manager: KeyManager

        init(_ stored: [StoredKey] = [], failure: KeyStoreError? = nil) throws {
            fixture = try MirrorFixture(withKey: false)
            store = InMemoryKeyStore(stored, failure: failure)
            manager = KeyManager(
                store: store, database: fixture.database, keys: fixture.keys, mirror: MirrorFixture.mirror,
                now: { KeyManagerTests.monday })
        }

        /// The key the database seals new values with, if it has one.
        var currentKey: KeyID? {
            fixture.keys.keyring?.current.id
        }

        func saved() throws -> KeyBackup? {
            try fixture.database.read { try KeyBackup.read(from: $0) }
        }
    }

    // MARK: - Reading the keys

    @Test("Without a key, the device has none, and nothing seals")
    func noKey() async throws {
        let setup = try Setup()
        #expect(try await setup.manager.refresh() == KeyState(keys: .missing, backup: .none))
        #expect(setup.currentKey == nil)
    }

    @Test("A store Atrium can't read says why", arguments: [KeyStoreError.unavailable, .locked, .failed(-1)])
    func unreadable(error: KeyStoreError) async throws {
        let setup = try Setup(failure: error)
        #expect(try await setup.manager.refresh() == KeyState(keys: .unreadable(error), backup: .none))
    }

    @Test("The oldest key seals new values, and the others still open")
    func oldestIsCurrent() async throws {
        let older = ContentKey.generate()
        let newer = ContentKey.generate()
        let setup = try Setup([StoredKey(key: newer, madeAt: Self.tuesday), StoredKey(key: older, madeAt: Self.monday)])

        #expect(try await setup.manager.refresh().keys == .present([older.id, newer.id]))
        #expect(setup.currentKey == older.id)
        let address = try FieldAddress(table: "sealedLists", column: "title", row: UUID())
        let sealedWithNewer = try Keyring(current: newer).seal(.text("Hi"), at: address)
        #expect(try setup.fixture.keys.keyring?.open(sealedWithNewer, at: address) == .text("Hi"))
    }

    @Test("Keys made at the same moment go by key ID, so every device picks the same one")
    func tie() async throws {
        let keys = [ContentKey.generate(), .generate(), .generate()]
        let setup = try Setup(keys.map { StoredKey(key: $0, madeAt: Self.monday) })
        let lowest = try #require(keys.map(\.id.rawValue).min())
        try await setup.manager.refresh()
        #expect(setup.currentKey?.rawValue == lowest)
    }

    @Test("A key that's in the store twice counts once, from its earliest date")
    func repeats() async throws {
        let first = ContentKey.generate()
        let second = ContentKey.generate()
        let setup = try Setup([
            StoredKey(key: first, madeAt: Self.tuesday),
            StoredKey(key: second, madeAt: Self.monday.addingTimeInterval(1)),
            StoredKey(key: first, madeAt: Self.monday),
        ])
        #expect(try await setup.manager.refresh().keys == .present([first.id, second.id]))
    }

    @Test("A key that arrives later is picked up, and an older one becomes the key that seals")
    func arrivesLater() async throws {
        let mine = ContentKey.generate()
        let olderFromElsewhere = ContentKey.generate()
        let setup = try Setup([StoredKey(key: mine, madeAt: Self.tuesday)])
        try await setup.manager.refresh()
        #expect(setup.currentKey == mine.id)

        setup.store.arrive(olderFromElsewhere, madeAt: Self.monday)
        #expect(try await setup.manager.refresh().keys == .present([olderFromElsewhere.id, mine.id]))
        #expect(setup.currentKey == olderFromElsewhere.id)
    }

    @Test("Keys that disappear from the store stay in use while Atrium runs")
    func disappear() async throws {
        let key = ContentKey.generate()
        let setup = try Setup([StoredKey(key: key, madeAt: Self.monday)])
        try await setup.manager.refresh()

        setup.store.fail(with: .failed(-1))
        #expect(try await setup.manager.refresh().keys == .present([key.id]))
        #expect(setup.currentKey == key.id)
    }

    // MARK: - Waiting rows

    @Test("When the key arrives, the rows that waited for it open in the background")
    func keyArrivesAndRowsOpen() async throws {
        let setup = try Setup()
        let list = UUID()
        try setup.fixture.fromSync("sealedLists", list, sealing: ["title": .text("Groceries")])
        try await setup.manager.refresh()
        await setup.manager.waitUntilWaitingRowsOpened()
        #expect(try setup.fixture.waitingRows().count == 1)

        setup.store.arrive(setup.fixture.keyring.current, madeAt: Self.monday)
        try await setup.manager.refresh()
        await setup.manager.waitUntilWaitingRowsOpened()

        #expect(try setup.fixture.values("lists", list)?["title"] == .text("Groceries"))
        #expect(try setup.fixture.waitingRows().isEmpty)
    }

    @Test("Passes asked for while one runs still open every row")
    func overlappingPasses() async throws {
        let setup = try Setup()
        let keyring = setup.fixture.keyring
        for round in 0..<20 {
            // Rows wait while the database has no key, and can open once it has.
            setup.fixture.keys.update(nil)
            for _ in 0..<5 {
                try setup.fixture.fromSync("sealedLists", UUID(), sealing: ["title": .text("List \(round)")])
            }
            setup.fixture.keys.update(keyring)
            await setup.manager.openWaitingRows()
        }
        await setup.manager.waitUntilWaitingRowsOpened()
        #expect(try setup.fixture.count("lists") == 100)
        #expect(try setup.fixture.waitingRows().isEmpty)
    }

    // MARK: - The first key

    @Test("The first device makes a key, stores it, and seals with it")
    func firstKey() async throws {
        let setup = try Setup()
        let state = try await setup.manager.makeFirstKey()
        let stored = try setup.store.keys()
        #expect(stored.count == 1)
        #expect(stored.first?.madeAt == Self.monday)
        #expect(state.keys == .present(stored.map(\.key.id)))
        #expect(setup.currentKey == stored.first?.key.id)
    }

    @Test("If a key has arrived meanwhile, no second key is made")
    func keyArrivedFirst() async throws {
        let key = ContentKey.generate()
        let setup = try Setup()
        setup.store.arrive(key, madeAt: Self.monday)
        #expect(try await setup.manager.makeFirstKey().keys == .present([key.id]))
        #expect(try setup.store.keys().count == 1)
    }

    @Test("A store that can't keep the key says so, and no key is used")
    func firstKeyFails() async throws {
        let setup = try Setup()
        setup.store.failWhenAdding(with: .failed(-1))
        await #expect(throws: KeyManagerError.keyStore(.failed(-1))) { try await setup.manager.makeFirstKey() }
        #expect(setup.currentKey == nil)
    }

    @Test("A store Atrium can't read gets no new key, since one may be there")
    func firstKeyUnreadable() async throws {
        let setup = try Setup(failure: .locked)
        #expect(try await setup.manager.makeFirstKey().keys == .unreadable(.locked))
        setup.store.fail(with: nil)
        #expect(try setup.store.keys().isEmpty)
    }

    // MARK: - The recovery code

    @Test("Saving a code locks every key, the sealing one first, and replaces the old copy")
    func saveCode() async throws {
        let older = ContentKey.generate()
        let newer = ContentKey.generate()
        let setup = try Setup([StoredKey(key: older, madeAt: Self.monday)])
        let firstCode = RecoveryCode.generate()
        #expect(try await setup.manager.saveRecoveryCode(firstCode).backup == .complete(madeAt: Self.monday))

        // A second key, made by mistake elsewhere, isn't in the copy.
        setup.store.arrive(newer, madeAt: Self.tuesday)
        #expect(try await setup.manager.refresh().backup == .incomplete(madeAt: Self.monday))

        let secondCode = RecoveryCode.generate()
        #expect(try await setup.manager.saveRecoveryCode(secondCode).backup == .complete(madeAt: Self.monday))
        let lockedKeys = try #require(try setup.saved()).lockedKeys.get()
        #expect(lockedKeys.keyIDs == [older.id, newer.id])
        #expect(try lockedKeys.unlock(with: secondCode) == [older, newer])
        #expect(throws: LockedKeysError.wrongCode) { try lockedKeys.unlock(with: firstCode) }
    }

    @Test("Without a key there's nothing to lock")
    func saveWithoutKeys() async throws {
        let setup = try Setup()
        await #expect(throws: KeyManagerError.noKeys) { try await setup.manager.saveRecoveryCode(.generate()) }
        #expect(try setup.saved() == nil)
    }

    @Test("More keys than a copy holds are refused, not dropped")
    func tooManyKeys() async throws {
        let stored = (0..<17).map { StoredKey(key: .generate(), madeAt: Self.monday.addingTimeInterval(Double($0))) }
        let setup = try Setup(stored)
        await #expect(throws: KeyManagerError.tooManyKeys(17)) { try await setup.manager.saveRecoveryCode(.generate()) }
    }

    @Test("Checking a code changes nothing, and tells a wrong code apart")
    func check() async throws {
        let setup = try Setup([StoredKey(key: .generate(), madeAt: Self.monday)])
        let code = RecoveryCode.generate()
        await #expect(throws: KeyManagerError.noBackup) { try await setup.manager.check(code) }

        try await setup.manager.saveRecoveryCode(code)
        let before = try setup.saved()
        try await setup.manager.check(code)
        await #expect(throws: KeyManagerError.lockedKeys(.wrongCode)) { try await setup.manager.check(.generate()) }
        #expect(try setup.saved() == before)
    }

    // MARK: - Recovering

    @Test("The code brings the keys back, in order, and the rows that waited open")
    func recover() async throws {
        // A device that had the keys locked a copy, and then lost them. Its rows were sealed with the first.
        let setup = try Setup()
        let first = setup.fixture.keyring.current
        let second = ContentKey.generate()
        let code = RecoveryCode.generate()
        let before = try Setup([
            StoredKey(key: first, madeAt: Self.monday), StoredKey(key: second, madeAt: Self.tuesday),
        ])
        try await before.manager.saveRecoveryCode(code)
        let backup = try #require(try before.saved())

        try await setup.fixture.database.write { try backup.save(in: $0) }
        let list = UUID()
        try setup.fixture.fromSync("sealedLists", list, sealing: ["title": .text("Groceries")])
        #expect(try await setup.manager.refresh() == KeyState(keys: .missing, backup: .complete(madeAt: Self.monday)))

        let state = try await setup.manager.recover(with: code)
        await setup.manager.waitUntilWaitingRowsOpened()

        #expect(state == KeyState(keys: .present([first.id, second.id]), backup: .complete(madeAt: Self.monday)))
        #expect(setup.currentKey == first.id)
        let stored = try setup.store.keys()
        #expect(stored.map(\.key) == [first, second])
        #expect(stored.allSatisfy { $0.madeAt < Self.monday })
        #expect(try setup.fixture.values("lists", list)?["title"] == .text("Groceries"))
    }

    @Test("A locked copy from a backup file brings its keys back, and leaves the one in the database alone")
    func recoverFromElsewhere() async throws {
        let setup = try Setup()
        let another = KeyBackup(try LockedKeys.lock([.generate()], with: .generate()), madeAt: Self.monday)
        try await setup.fixture.database.write { try another.save(in: $0) }
        let (key, code) = (ContentKey.generate(), RecoveryCode.generate())
        let backup = KeyBackup(try LockedKeys.lock([key], with: code), madeAt: Self.tuesday)
        await #expect(throws: KeyManagerError.lockedKeys(.wrongCode)) {
            try await setup.manager.recover(with: .generate(), from: backup)
        }
        #expect(setup.currentKey == nil)

        let state = try await setup.manager.recover(with: code, from: backup)
        #expect(state == KeyState(keys: .present([key.id]), backup: .incomplete(madeAt: Self.monday)))
        #expect(setup.currentKey == key.id)
        #expect(try setup.store.keys().map(\.key) == [key])
    }

    @Test("A wrong code, a missing copy or an unreadable one recovers nothing")
    func recoverFails() async throws {
        let setup = try Setup()
        await #expect(throws: KeyManagerError.noBackup) { try await setup.manager.recover(with: .generate()) }

        let code = RecoveryCode.generate()
        let backup = KeyBackup(try LockedKeys.lock([.generate()], with: code), madeAt: Self.monday)
        try await setup.fixture.database.write { try backup.save(in: $0) }
        await #expect(throws: KeyManagerError.lockedKeys(.wrongCode)) {
            try await setup.manager.recover(with: .generate())
        }

        let newer = KeyBackup(text: "hqr2" + backup.text.dropFirst(4), madeAt: Self.tuesday)
        try await setup.fixture.database.write { try newer.save(in: $0) }
        #expect(try await setup.manager.refresh().backup == .unreadable(madeAt: Self.tuesday))
        await #expect(throws: KeyManagerError.lockedKeys(.unsupportedVersion("hqr2"))) {
            try await setup.manager.recover(with: code)
        }
        #expect(try setup.store.keys().isEmpty)
        #expect(setup.currentKey == nil)
    }

    @Test("Recovering into a store that can't keep the keys says so")
    func recoverIntoFailingStore() async throws {
        let setup = try Setup()
        let code = RecoveryCode.generate()
        let backup = KeyBackup(try LockedKeys.lock([.generate()], with: code), madeAt: Self.monday)
        try await setup.fixture.database.write { try backup.save(in: $0) }
        setup.store.fail(with: .unavailable)
        await #expect(throws: KeyManagerError.keyStore(.unavailable)) { try await setup.manager.recover(with: code) }
    }
}
