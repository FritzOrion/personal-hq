import Foundation

/// When an edit or an erase was made, such as `1798156800123-000000-0123456789abcdef`: the milliseconds since 1970, a
/// counter, and random digits. The latest edit to a field wins (ADR 0024).
///
/// Its text sorts in time order, and times compare the same way. The format is in
/// `docs/privacy/encryption-format.md` ("Edit times"). Edits already signed depend on it, so it never changes.
public struct EditTime: Comparable, Sendable {
    /// The milliseconds and the counter as one number. The counter is its last 6 digits, so a full counter carries
    /// into the milliseconds.
    private let ticks: UInt64
    private let random: UInt64

    /// 13 digits of milliseconds and 6 of the counter, all nines.
    private static let lastTicks: UInt64 = 9_999_999_999_999_999_999

    /// The time of a change made at `now`: the clock's time if that's later than `replaced`, and otherwise the next
    /// one after `replaced`. So a change is later than what it replaces, even if the clock was set back or another
    /// device's is ahead.
    ///
    /// It's `nil` only if nothing comes after `replaced`, which takes a clock set to November 2286 or later.
    ///
    /// - Parameters:
    ///   - random: This device's random digits. Draw them anew each time Atrium opens its database, so two devices
    ///     never write the same time, even after one was restored from the other's backup.
    ///   - replaced: The time of the field's last edit, or of the erase an edit undoes. For an erase, the latest of
    ///     the edits it lists.
    public init?(now: Date, random: UInt64, replacing replaced: EditTime?) {
        self.init(ticks: max(Self.ticks(of: now), replaced.map { $0.ticks + 1 } ?? 0), random: random)
    }

    /// Reads a time's text. Anything that `text` couldn't have produced gives `nil`.
    public init?(parsing text: String) {
        let parts = text.split(separator: "-")
        guard parts.count == 3, let ticks = UInt64(parts[0] + parts[1]), let random = UInt64(parts[2], radix: 16) else {
            return nil
        }
        self.init(ticks: ticks, random: random)
        // Writing it again rejects every other spelling of the same numbers.
        guard self.text == text else { return nil }
    }

    private init?(ticks: UInt64, random: UInt64) {
        guard ticks <= Self.lastTicks else { return nil }
        self.ticks = ticks
        self.random = random
    }

    /// The time as it's stored, signed and synced.
    public var text: String {
        let digits = Self.padded(String(ticks), to: 19)
        return "\(digits.prefix(13))-\(digits.suffix(6))-\(Self.padded(String(random, radix: 16), to: 16))"
    }

    public static func < (lhs: EditTime, rhs: EditTime) -> Bool {
        (lhs.ticks, lhs.random) < (rhs.ticks, rhs.random)
    }

    /// The clock's milliseconds, with the counter at 0. A `Date` can hold more than 13 digits, less than 0, or no
    /// number at all, so those give the last millisecond or the first.
    private static func ticks(of date: Date) -> UInt64 {
        let milliseconds = date.timeIntervalSince1970 * 1000
        guard milliseconds > 0 else { return 0 }
        return UInt64(min(milliseconds, 9_999_999_999_999)) * 1_000_000
    }

    private static func padded(_ digits: String, to length: Int) -> String {
        String(repeating: "0", count: length - digits.count) + digits
    }
}
