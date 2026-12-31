/// Strict format check for client-supplied timestamps.
enum TimestampFormat {
    /// Whether the whole string is `YYYY-MM-DDThh:mm:ss`, an optional fraction, then `Z` or `±hh:mm`.
    ///
    /// Compares UTF-8 bytes so that only ASCII digits match and nothing may precede or follow.
    /// Field ranges (month, day, hour and so on) are not checked.
    static func isValid(_ value: String) -> Bool {
        var rest = value.utf8[...]

        func isDigit(_ byte: UInt8) -> Bool {
            (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
        }

        // Consumes `pattern` from the front, where "0" stands for any ASCII digit.
        func consume(_ pattern: String) -> Bool {
            for expected in pattern.utf8 {
                guard let byte = rest.popFirst() else { return false }
                guard expected == UInt8(ascii: "0") ? isDigit(byte) : byte == expected else { return false }
            }
            return true
        }

        guard consume("0000-00-00T00:00:00") else { return false }

        if rest.first == UInt8(ascii: ".") {
            rest = rest.dropFirst()
            guard let first = rest.first, isDigit(first) else { return false }
            rest = rest.drop(while: isDigit)
        }

        switch rest.popFirst() {
        case UInt8(ascii: "Z"):
            break
        case UInt8(ascii: "+"), UInt8(ascii: "-"):
            guard consume("00:00") else { return false }
        default:
            return false
        }

        return rest.isEmpty
    }

    /// Whether the whole string is `YYYY-MM-DDTHH:MM:SS.sssZ` and names a time that exists, as
    /// v2 requires. Every year is accepted, with today's calendar rules for all of them.
    static func isValidV2(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard bytes.count == 24, isValid(value), bytes[19] == UInt8(ascii: "."), bytes[23] == UInt8(ascii: "Z") else {
            return false
        }

        func number(_ range: Range<Int>) -> Int {
            bytes[range].reduce(0) { $0 * 10 + Int($1 - UInt8(ascii: "0")) }
        }
        let year = number(0..<4), month = number(5..<7), day = number(8..<10)
        guard (1...12).contains(month) else { return false }
        let isLeapYear = year.isMultiple(of: 4) && !year.isMultiple(of: 100) || year.isMultiple(of: 400)
        let daysInMonth = [31, isLeapYear ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31][month - 1]

        return (1...daysInMonth).contains(day)
            && number(11..<13) < 24 && number(14..<16) < 60 && number(17..<19) < 60
    }
}
