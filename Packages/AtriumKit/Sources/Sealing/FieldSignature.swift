import Foundation

/// What a signature covers: an edit to one field, or the erase of one item, as the sync service gets it.
///
/// The format is in `docs/privacy/encryption-format.md` ("Signatures"). Signatures already made depend on it, so a
/// change needs a new version, and the specification changes with it.
public struct SignedChange: Sendable {
    private let table: String
    private let row: UUID
    /// Empty for an erase. No field's column is empty, so an edit never looks like an erase.
    private let column: String
    private let time: EditTime
    private let value: String?

    /// The edit that gave the field at `address` this value: a sealed value, another item's ID, or `nil` for NULL.
    public init(editOf address: FieldAddress, time: EditTime, value: String?) {
        table = address.table
        row = address.row
        column = address.column
        self.time = time
        self.value = value
    }

    /// The erase of the item `row` in `table`. `seen` is the exact text that lists what its author had seen.
    ///
    /// - Throws: `SealingError.invalidName` if `table` isn't a plain name, as `FieldAddress` does.
    public init(eraseOf row: UUID, in table: String, time: EditTime, seen: String) throws(SealingError) {
        guard FieldAddress.isPlainName(table) else { throw .invalidName(table) }
        self.table = table
        self.row = row
        column = ""
        self.time = time
        value = seen
    }

    /// The bytes that the key `keyID` signs. Only the value, which comes last, can contain the zero byte that
    /// separates the parts, so two different changes never give the same bytes.
    func bytes(keyID: KeyID) -> Data {
        let parts = [
            keyID.rawValue, table, row.uuidString.lowercased(), column, time.text, value.map { "v" + $0 } ?? "n",
        ]
        return Data(parts.joined(separator: "\u{0}").utf8)
    }
}

/// What a signature says about a change.
public enum SignatureCheck: Equatable, Sendable {
    /// One of the owner's keys signed exactly this change.
    case signedByOwner
    /// This device doesn't have the key, or a newer version of Atrium made the signature. The key or an update may
    /// still arrive.
    case cannotTellYet
    /// The change isn't what the owner signed, or the owner never signed it.
    case notSignedByOwner
}

/// A signature as text, the way it's stored and synced: `as1.<key ID>.<base64 of the HMAC-SHA256 code>`.
struct FieldSignature {
    /// The first part of every signature.
    static let version = "as1"
    /// How many bytes a code has.
    static let codeLength = 32

    let keyID: KeyID
    let code: Data

    init(keyID: KeyID, code: Data) {
        self.keyID = keyID
        self.code = code
    }

    var text: String {
        "\(Self.version).\(keyID.rawValue).\(code.base64EncodedString())"
    }

    /// Reads a signature's text. Anything that `text` couldn't have produced gives `nil`.
    init?(parsing text: String) {
        let parts = text.split(separator: ".")
        guard parts.count == 3, let keyID = KeyID(rawValue: String(parts[1])),
            let code = Data(base64Encoded: String(parts[2])), code.count == Self.codeLength
        else { return nil }
        self.init(keyID: keyID, code: code)
        // Writing it again rejects another version, and every other spelling of the same bytes.
        guard self.text == text else { return nil }
    }

    /// Whether `text` names a later version of the format: `as` and a number without leading zeros.
    static func isNewer(_ text: String) -> Bool {
        let version = text.prefix { $0 != "." }
        return version != Self.version && version.wholeMatch(of: /as[1-9][0-9]*/) != nil
    }
}
