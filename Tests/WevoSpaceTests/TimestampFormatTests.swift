@testable import WevoSpace
import Testing

/// Generic values shared by the format tests and the create and sync path tests.
enum TimestampSamples {
    static let accepted = [
        "2026-01-01T00:00:00Z",
        "2026-01-01T00:00:00.000Z",
        "2026-01-01T12:34:56.123456Z",
        "2026-01-01T00:00:00+09:00",
        "2026-01-01T00:00:00.5-05:30",
    ]

    static let rejected = [
        "",
        "not-a-date",
        "2026-01-01",
        "2026-01-01T00:00:00",
        "2026-01-01 00:00:00Z",
        "2026-01-01t00:00:00z",
        "2026-1-1T00:00:00Z",
        "2026-01-01T00:00:00.Z",
        "2026-01-01T00:00:00+0900",
        " 2026-01-01T00:00:00Z",
        "2026-01-01T00:00:00Z ",
        "2026-01-01T00:00:00Z\n",
        "2026-01-01T00:00:00Zabc",
        "abc2026-01-01T00:00:00Z",
        "\u{FF12}\u{FF10}\u{FF12}\u{FF16}-01-01T00:00:00Z",
        "2026-01-01T00:00:0\u{0660}Z",
        "2026-01-01T00:00:00Z\u{0301}",
    ]

    static let acceptedV2 = [
        "2026-01-01T00:00:00.000Z",
        "2026-12-31T23:59:59.999Z",
        "2024-02-29T00:00:00.000Z",
        "2000-02-29T00:00:00.000Z",
        "1969-12-31T23:59:59.999Z",  // no minimum year
        "0001-01-01T00:00:00.000Z",
    ]

    /// Valid in v1 only, or in neither version.
    static let rejectedV2 = [
        "2026-01-01T00:00:00Z",
        "2026-01-01T00:00:00.00Z",
        "2026-01-01T00:00:00.0000Z",
        "2026-01-01T00:00:00+09:00",
        "2026-01-01T00:00:00.000+00:00",
        "2026-01-01T00:00:00.000z",
        "2026-01-01T00:00:00.000Z\n",
        "2026-01-01T00:00:00,000Z",
        "2026-01-01T00:00:0\u{0660}.00Z",
        "2026-00-01T00:00:00.000Z",
        "2026-13-01T00:00:00.000Z",
        "2026-01-00T00:00:00.000Z",
        "2026-01-32T00:00:00.000Z",
        "2026-04-31T00:00:00.000Z",
        "2026-02-29T00:00:00.000Z",
        "1900-02-29T00:00:00.000Z",
        "2026-01-01T24:00:00.000Z",
        "2026-01-01T00:60:00.000Z",
        "2026-01-01T00:00:60.000Z",
        "",
    ]
}

@Suite("Timestamp format Tests")
struct TimestampFormatTests {
    @Test("Accepts well-formed timestamps", arguments: TimestampSamples.accepted)
    func accepts(value: String) {
        #expect(TimestampFormat.isValid(value))
    }

    @Test("Rejects malformed timestamps", arguments: TimestampSamples.rejected)
    func rejects(value: String) {
        #expect(!TimestampFormat.isValid(value))
    }

    @Test("v2 accepts existing times in one form", arguments: TimestampSamples.acceptedV2)
    func acceptsV2(value: String) {
        #expect(TimestampFormat.isValidV2(value))
    }

    @Test("v2 rejects every other form and impossible times", arguments: TimestampSamples.rejectedV2)
    func rejectsV2(value: String) {
        #expect(!TimestampFormat.isValidV2(value))
    }
}
