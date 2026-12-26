import Core
import Foundation
import GRDB
import Sealing

/// Looks after the content keys on this device (ADR 0018).
///
/// - It reads the keys from the key store (iCloud Keychain in the app) and gives them to the database
///   (`SealingKeys`). The oldest key seals new values. A tie goes to the lowest key ID, so every device
///   that has the same keys picks the same one.
/// - When keys arrive, it opens the rows that waited for them, in the background, in batches.
/// - It makes the first key, on the first device.
/// - It locks a copy of the keys with the recovery code (`KeyBackup`), and gets them back with it.
///
/// It never deletes a key, and the database keeps every key it has had while Atrium runs, even if one
/// disappears from the store.
public actor KeyManager {
    private let store: any KeyStore
    private let database: any DatabaseWriter
    private let keys: SealingKeys
    private let mirror: SealedMirror
    private let now: @Sendable () -> Date

    /// The keys the database has, oldest first.
    private var loaded: [StoredKey] = []
    /// The pass that opens waiting rows, while one runs.
    private var opening: Task<Void, Never>?
    /// Whether another pass should run once this one ends, because more rows might now open.
    private var openAgain = false

    /// - Parameters:
    ///   - store: Where the keys live.
    ///   - database: The database that `AtriumDatabase.open(at:keys:migrator:mirror:)` returned, opened with `keys`
    ///     and `mirror`.
    ///   - now: The clock, which tests set.
    public init(
        store: any KeyStore,
        database: any DatabaseWriter,
        keys: SealingKeys,
        mirror: SealedMirror,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.store = store
        self.database = database
        self.keys = keys
        self.mirror = mirror
        self.now = now
    }

    // MARK: - Keys

    /// Reads the key store and the locked copy, and gives the database any keys that arrived. When keys
    /// arrive, rows that waited for them open in the background.
    ///
    /// Atrium calls it at launch, every few seconds while it waits for a key, and when the app becomes active.
    ///
    /// - Throws: `KeyManagerError.database` if the database can't be read.
    @discardableResult
    public func refresh() async throws(KeyManagerError) -> KeyState {
        let backup = try await readBackup()
        let stored: [StoredKey]
        do {
            stored = try store.keys()
        } catch {
            let keys: KeyState.Keys = loaded.isEmpty ? .unreadable(error) : .present(loaded.map(\.key.id))
            return KeyState(keys: keys, backup: Self.backupState(backup, for: loaded))
        }

        let all = Self.ordered(loaded + stored)
        if all != loaded {
            let arrived = all.contains { key in !loaded.contains { $0.key == key.key } }
            loaded = all
            if let current = all.first {
                keys.update(Keyring(current: current.key, previous: all.dropFirst().map(\.key)))
                Log.data.notice("Keys on this device: \(all.count, privacy: .public), current \(current.key.id)")
            }
            if arrived { openWaitingRows() }
        }
        let keys: KeyState.Keys = loaded.isEmpty ? .missing : .present(loaded.map(\.key.id))
        return KeyState(keys: keys, backup: Self.backupState(backup, for: loaded))
    }

    /// Makes the first content key, on the owner's first device, and stores it.
    ///
    /// If a key has arrived meanwhile, it keeps that one and makes none: two keys would work, but the owner
    /// would need a new recovery code that holds both.
    ///
    /// - Throws: `KeyManagerError.keyStore` if the key can't be stored.
    @discardableResult
    public func makeFirstKey() async throws(KeyManagerError) -> KeyState {
        let state = try await refresh()
        guard case .missing = state.keys else { return state }
        do {
            try store.add(.generate(), madeAt: now())
        } catch {
            throw .keyStore(error)
        }
        return try await refresh()
    }

    // MARK: - The recovery code

    /// Locks every key on this device with `code`, and saves the copy in place of the old one. Atrium calls it
    /// only once the owner has checked that they wrote the code down, so a code nobody kept never works.
    ///
    /// - Throws: `KeyManagerError.noKeys` without a key, `.tooManyKeys` with more than a copy holds, and
    ///   `.database` if the copy can't be saved.
    @discardableResult
    public func saveRecoveryCode(_ code: RecoveryCode) async throws(KeyManagerError) -> KeyState {
        try await refresh()
        let lockedKeys: LockedKeys
        do {
            lockedKeys = try LockedKeys.lock(loaded.map(\.key), with: code)
        } catch .invalidKeyCount(let count) {
            throw count == 0 ? .noKeys : .tooManyKeys(count)
        } catch {
            throw .lockedKeys(error)
        }
        let backup = KeyBackup(lockedKeys, madeAt: now())
        do {
            try await database.write { try backup.save(in: $0) }
        } catch {
            Log.data.error("Saving the locked copy of the keys failed: \(String(describing: error))")
            throw .database
        }
        Log.data.notice("Saved a locked copy of \(lockedKeys.keyIDs.count, privacy: .public) keys")
        return try await refresh()
    }

    /// Unlocks the locked copy on this device with `code`, and stores its keys on this device, and so in iCloud Keychain.
    ///
    /// - Throws: `KeyManagerError.noBackup` if there's no locked copy on this device, `.lockedKeys` if it
    ///   can't be read or `code` doesn't open it, and `.keyStore` if the keys can't be stored.
    @discardableResult
    public func recover(with code: RecoveryCode) async throws(KeyManagerError) -> KeyState {
        try await recover(with: code, from: requireBackup())
    }

    /// Unlocks `backup` with `code`, and stores its keys on this device, and so in iCloud Keychain. It's for a locked
    /// copy from somewhere else, such as a backup file (`KeyBackup.read(fromBackupAt:)`). It doesn't save the copy.
    ///
    /// - Throws: `KeyManagerError.lockedKeys` if the copy can't be read or `code` doesn't open it, and `.keyStore` if the
    ///   keys can't be stored.
    @discardableResult
    public func recover(with code: RecoveryCode, from backup: KeyBackup) async throws(KeyManagerError) -> KeyState {
        let recovered = try Self.unlock(backup, with: code)
        // The copy doesn't say when its keys were made. Dates just before the code was made keep the copy's
        // order, so the key that sealed new values when the code was made still does.
        for (index, key) in recovered.enumerated() {
            do {
                try store.add(key, madeAt: backup.madeAt.addingTimeInterval(Double(index - recovered.count)))
            } catch {
                throw .keyStore(error)
            }
        }
        Log.data.notice("Recovered \(recovered.count, privacy: .public) keys with the recovery code")
        return try await refresh()
    }

    /// Checks that `code` opens the locked copy, without changing anything.
    ///
    /// - Throws: `KeyManagerError.noBackup` if there's no locked copy, and `.lockedKeys` if it can't be read
    ///   or `code` doesn't open it.
    public func check(_ code: RecoveryCode) async throws(KeyManagerError) {
        _ = try Self.unlock(try await requireBackup(), with: code)
    }

    // MARK: - Rows that wait for a key

    /// Opens the rows that wait, in the background, in batches (`SealedMirror.openWaitingRows(in:batchSize:)`).
    /// If a pass is running, another runs after it, so rows that started to wait meanwhile get their turn.
    ///
    /// `refresh()` starts one when keys arrive. Atrium's sync engine will start one after each page of changes from
    /// other devices too (ADR 0024).
    public func openWaitingRows() {
        guard opening == nil else {
            openAgain = true
            return
        }
        opening = Task {
            repeat {
                openAgain = false
                do {
                    let opened = try await mirror.openWaitingRows(in: database)
                    if opened > 0 { Log.data.notice("Opened \(opened, privacy: .public) rows that waited") }
                } catch is CancellationError {
                    break
                } catch {
                    Log.data.error("Opening rows that waited failed: \(String(describing: error))")
                }
            } while openAgain
            opening = nil
        }
    }

    /// Waits until no pass is running. Tests use it.
    public func waitUntilWaitingRowsOpened() async {
        while let opening {
            await opening.value
        }
    }

    // MARK: - Helpers

    /// The keys without repeats, oldest first, with a tie going to the lowest key ID. A key that's there more
    /// than once counts from its earliest date.
    static func ordered(_ keys: [StoredKey]) -> [StoredKey] {
        var unique: [StoredKey] = []
        for key in keys {
            if let index = unique.firstIndex(where: { $0.key == key.key }) {
                if key.madeAt < unique[index].madeAt { unique[index] = key }
            } else {
                unique.append(key)
            }
        }
        return unique.sorted { ($0.madeAt, $0.key.id.rawValue) < ($1.madeAt, $1.key.id.rawValue) }
    }

    /// How the locked copy stands against `keys`: whether it holds them all. It reads only the copy's key IDs,
    /// which need no code. A copy whose IDs were changed doesn't open, which `check(_:)` shows.
    static func backupState(_ backup: KeyBackup?, for keys: [StoredKey]) -> KeyState.Backup {
        guard let backup else { return .none }
        guard case .success(let lockedKeys) = backup.lockedKeys else { return .unreadable(madeAt: backup.madeAt) }
        let held = Set(lockedKeys.keyIDs)
        let complete = keys.allSatisfy { held.contains($0.key.id) }
        return complete ? .complete(madeAt: backup.madeAt) : .incomplete(madeAt: backup.madeAt)
    }

    /// The locked copy in the database, or `nil` if there's none yet.
    private func readBackup() async throws(KeyManagerError) -> KeyBackup? {
        do {
            return try await database.read { try KeyBackup.read(from: $0) }
        } catch {
            Log.data.error("Reading the locked copy of the keys failed: \(String(describing: error))")
            throw .database
        }
    }

    private func requireBackup() async throws(KeyManagerError) -> KeyBackup {
        guard let backup = try await readBackup() else { throw .noBackup }
        return backup
    }

    private static func unlock(_ backup: KeyBackup, with code: RecoveryCode) throws(KeyManagerError) -> [ContentKey] {
        do {
            return try backup.lockedKeys.get().unlock(with: code)
        } catch {
            throw .lockedKeys(error)
        }
    }
}

/// What a device knows about its keys and their locked copy (`KeyManager.refresh()`).
public struct KeyState: Equatable, Sendable {
    public enum Keys: Equatable, Sendable {
        /// The key store can't be read: this build can't use iCloud Keychain, the keychain is locked, or it
        /// failed.
        case unreadable(KeyStoreError)
        /// No key has reached this device yet.
        case missing
        /// The IDs of the keys on this device. The first seals new values.
        case present([KeyID])
    }

    public enum Backup: Equatable, Sendable {
        /// There's no locked copy yet.
        case none
        /// The locked copy holds every key on this device. `madeAt` is when its code was made.
        case complete(madeAt: Date)
        /// The locked copy lacks a key this device has, such as a second key made by mistake. A new code would
        /// lock a copy that holds them all.
        case incomplete(madeAt: Date)
        /// The locked copy can't be read: a newer Atrium made it, or it's damaged.
        case unreadable(madeAt: Date)
    }

    public var keys: Keys
    public var backup: Backup

    public init(keys: Keys, backup: Backup) {
        self.keys = keys
        self.backup = backup
    }
}

/// Why `KeyManager` couldn't do what it was asked.
///
/// The descriptions never include keys, codes or personal data, so they're safe to log (CLAUDE.md rule 6).
public enum KeyManagerError: Error, Equatable, Sendable, CustomStringConvertible {
    /// The key store failed.
    case keyStore(KeyStoreError)
    /// Atrium's database failed. The log has the details.
    case database
    /// There's no key to lock.
    case noKeys
    /// There are more keys than one locked copy holds.
    case tooManyKeys(Int)
    /// There's no locked copy of the keys on this device.
    case noBackup
    /// The locked copy can't be read, or the code doesn't open it.
    case lockedKeys(LockedKeysError)

    public var description: String {
        switch self {
        case .keyStore(let error): "the key store failed: \(error)"
        case .database: "Atrium's database failed"
        case .noKeys: "there's no key to lock"
        case .tooManyKeys(let count): "\(count) keys are more than one locked copy holds"
        case .noBackup: "there's no locked copy of the keys on this device"
        case .lockedKeys(let error): "the locked copy of the keys: \(error)"
        }
    }
}
