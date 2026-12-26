import Foundation
import Testing

@testable import Sealing

@Suite("Edit times")
struct EditTimeTests {
    /// 25 December 2026, 00:00:00.123 UTC.
    static let now = Date(timeIntervalSince1970: 1_798_156_800.123)
    static let random: UInt64 = 0x0123_4567_89AB_CDEF

    // MARK: - Making a time

    /// From `scripts/sealing-reference.py`, written from docs/privacy/encryption-format.md. They all use `random`.
    static let knownAnswers: [(now: Date, replaced: String?, time: String?)] = [
        (now, nil, "1798156800123-000000-0123456789abcdef"),
        (now, "1798156800122-000005-ffffffffffffffff", "1798156800123-000000-0123456789abcdef"),
        (now, "1798156800123-000000-ffffffffffffffff", "1798156800123-000001-0123456789abcdef"),
        (now, "1798160400000-000041-ffffffffffffffff", "1798160400000-000042-0123456789abcdef"),
        (now, "1798160400000-999999-ffffffffffffffff", "1798160400001-000000-0123456789abcdef"),
        (now, "9999999999999-999998-ffffffffffffffff", "9999999999999-999999-0123456789abcdef"),
        (now, "9999999999999-999999-0000000000000000", nil),
        (Date(timeIntervalSince1970: -0.001), nil, "0000000000000-000000-0123456789abcdef"),
        (Date(timeIntervalSince1970: 10_000_000_000), nil, "9999999999999-000000-0123456789abcdef"),
    ]

    @Test("New times match an independent implementation", arguments: knownAnswers)
    func knownAnswer(now: Date, replaced: String?, time: String?) throws {
        let replaced = try replaced.map { try #require(EditTime(parsing: $0)) }
        #expect(EditTime(now: now, random: Self.random, replacing: replaced)?.text == time)
    }

    @Test("Edits stay in order while the clock is an hour behind, and use it again once it catches up")
    func clockSetBack() throws {
        var last: EditTime?
        let texts = try [0, -3600, -3599, 1].map { seconds in
            let now = Self.now.addingTimeInterval(seconds)
            let time = try #require(EditTime(now: now, random: Self.random, replacing: last))
            last = time
            return time.text
        }
        #expect(
            texts == [
                "1798156800123-000000-0123456789abcdef", "1798156800123-000001-0123456789abcdef",
                "1798156800123-000002-0123456789abcdef", "1798156801123-000000-0123456789abcdef",
            ])
    }

    @Test("A change is later than what it replaces, whatever the clock and the random digits")
    func laterThanWhatItReplaces() throws {
        for parts in Self.manyParts where parts.0 < 9_999_999_999_999 || parts.1 < 999_999 {
            let replaced = try Self.time(parts)
            let replacedAt = Date(timeIntervalSince1970: Double(parts.0) / 1000)
            for seconds in [-1e12, -3600, -0.001, 0, 0.001, 3600, 1e12] {
                let time = try #require(
                    EditTime(now: replacedAt.addingTimeInterval(seconds), random: 0, replacing: replaced))
                #expect(time > replaced)
                #expect(replaced.text.utf8.lexicographicallyPrecedes(time.text.utf8))
            }
        }
    }

    @Test("Two devices that edit at the same moment write different times")
    func twoDevices() throws {
        let replaced = try #require(EditTime(now: Self.now, random: 0, replacing: nil))
        let first = try #require(EditTime(now: Self.now, random: 1, replacing: replaced))
        let second = try #require(EditTime(now: Self.now, random: 2, replacing: replaced))
        #expect(first != second)
        #expect(first.text != second.text)
    }

    // Not `arguments`, because Swift Testing would encode them, and JSON has no infinity.
    @Test("A clock with no date that fits gives the first millisecond or the last")
    func datesThatDoNotFit() {
        let early: [Double] = [-.infinity, -.greatestFiniteMagnitude, -1, .nan]
        for seconds in early {
            let time = EditTime(now: Date(timeIntervalSince1970: seconds), random: Self.random, replacing: nil)
            #expect(time?.text == "0000000000000-000000-0123456789abcdef", "\(seconds)")
        }
        for seconds in [9_999_999_999.999, 1e12, .greatestFiniteMagnitude, .infinity] {
            let time = EditTime(now: Date(timeIntervalSince1970: seconds), random: Self.random, replacing: nil)
            #expect(time?.text == "9999999999999-000000-0123456789abcdef", "\(seconds)")
        }
    }

    // MARK: - Order

    @Test("Times and their texts sort the way their numbers do")
    func order() throws {
        let sorted = Self.manyParts.sorted(by: <)
        for (earlier, later) in zip(sorted, sorted.dropFirst()) where earlier != later {
            let (first, second) = (try Self.time(earlier), try Self.time(later))
            #expect(first < second)
            #expect(first.text.utf8.lexicographicallyPrecedes(second.text.utf8))
        }
    }

    /// Milliseconds, a counter and random digits, many times over. Each is random, or a value where digits or bits
    /// run over.
    static let manyParts: [(UInt64, UInt64, UInt64)] = {
        var generator = SplitMix64(seed: 1)
        func pick(_ edges: [UInt64], upTo limit: UInt64) -> UInt64 {
            let any = UInt64.random(in: 0...limit, using: &generator)
            return Bool.random(using: &generator) ? any : edges.randomElement(using: &generator) ?? any
        }
        return (0..<3000).map { _ in
            (
                pick(
                    [
                        0, 9, 10, 2_147_483_647, 2_147_483_648, 4_294_967_295, 4_294_967_296, 999_999_999_999,
                        1_000_000_000_000, 1_798_156_800_123, 9_999_999_999_999,
                    ], upTo: 9_999_999_999_999),
                pick([0, 9, 10, 99_999, 100_000, 999_999], upTo: 999_999),
                pick([0, 9, 10, 0x0FFF_FFFF_FFFF_FFFF, 0x9FFF_FFFF_FFFF_FFFF, 0xA000_0000_0000_0000, .max], upTo: .max)
            )
        }
    }()

    /// The time with these parts, read from text that this test writes itself.
    static func time(_ parts: (UInt64, UInt64, UInt64)) throws -> EditTime {
        let text = String(format: "%013llu-%06llu-%016llx", parts.0, parts.1, parts.2)
        let time = try #require(EditTime(parsing: text), "\(text)")
        #expect(time.text == text)
        return time
    }

    // MARK: - Reading a time

    static let malformed: [String] = [
        "",
        "1798156800123",
        "1798156800123-000000",
        "1798156800123-000000-",
        "1798156800123-000000-0123456789abcdef-0",
        "1798156800123000000-0123456789abcdef",
        // Parts that are too short or too long, with and without the same value.
        "798156800123-000000-0123456789abcdef",
        "01798156800123-000000-0123456789abcdef",
        "1798156800123-00000-0123456789abcdef",
        "1798156800123-0000000-0123456789abcdef",
        "1798156800123-000000-123456789abcdef",
        "1798156800123-000000-00123456789abcdef",
        "99999999999999-999999-0123456789abcdef",
        "9999999999999-9999999-0123456789abcdef",
        // The hyphen in another place, which leaves the same digits.
        "179815680012-3000000-0123456789abcdef",
        // Digits that aren't lowercase hex, or aren't ASCII.
        "1798156800123-000000-0123456789ABCDEF",
        "1798156800123-000000-0123456789abcdeg",
        "179815680012a-000000-0123456789abcdef",
        "１798156800123-000000-0123456789abcdef",
        // Signs and spaces.
        "+798156800123-000000-0123456789abcdef",
        "1798156800123-+00000-0123456789abcdef",
        "1798156800123-000000-+123456789abcdef",
        " 1798156800123-000000-0123456789abcdef",
        "1798156800123-000000-0123456789abcdef\n",
        "1798156800123 000000 0123456789abcdef",
    ]

    @Test("Anything but the exact text is rejected", arguments: malformed)
    func rejects(text: String) {
        #expect(EditTime(parsing: text) == nil)
    }

    @Test("It reads exactly what the sync service's pattern allows")
    func servicePattern() {
        let characters = Array("0129afAF+- \n０")
        var generator = SplitMix64(seed: 2)
        for _ in 0..<5000 {
            var text = Array("1798156800123-000000-0123456789abcdef")
            for _ in 0..<Int.random(in: 0...2, using: &generator) {
                let start = Int.random(in: 0..<text.count, using: &generator)
                let removed = Int.random(in: 0...1, using: &generator)
                let added = characters.shuffled(using: &generator).prefix(Int.random(in: 0...1, using: &generator))
                text.replaceSubrange(start..<start + removed, with: added)
            }
            // TIME in server/sync/src/request.ts.
            let isAllowed = String(text).wholeMatch(of: /[0-9]{13}-[0-9]{6}-[0-9a-f]{16}/) != nil
            #expect((EditTime(parsing: String(text)) != nil) == isAllowed, "\(String(text))")
        }
    }
}
