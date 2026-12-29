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
}
