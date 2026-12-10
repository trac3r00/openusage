import Foundation

public enum FastISO8601 {
    public static func string(from date: Date) -> String {
        let totalMillis = Int64((date.timeIntervalSince1970 * 1_000.0).rounded(.towardZero))
        let totalSeconds = floorDiv(totalMillis, 1_000)
        let millis = Int(totalMillis - totalSeconds * 1_000)

        let daysSinceEpoch = floorDiv(totalSeconds, 86_400)
        let secondsOfDay = Int(totalSeconds - daysSinceEpoch * 86_400)

        let (year, month, day) = civilFromDays(daysSinceEpoch)
        let hour = secondsOfDay / 3_600
        let minute = (secondsOfDay % 3_600) / 60
        let second = secondsOfDay % 60

        if year >= 0 && year <= 9999 {
            var buf = [UInt8](repeating: 0, count: 24)
            writeDigits(&buf, offset: 0, value: Int(year), width: 4)
            buf[4] = UInt8(ascii: "-")
            writeDigits(&buf, offset: 5, value: month, width: 2)
            buf[7] = UInt8(ascii: "-")
            writeDigits(&buf, offset: 8, value: day, width: 2)
            buf[10] = UInt8(ascii: "T")
            writeDigits(&buf, offset: 11, value: hour, width: 2)
            buf[13] = UInt8(ascii: ":")
            writeDigits(&buf, offset: 14, value: minute, width: 2)
            buf[16] = UInt8(ascii: ":")
            writeDigits(&buf, offset: 17, value: second, width: 2)
            buf[19] = UInt8(ascii: ".")
            writeDigits(&buf, offset: 20, value: millis, width: 3)
            buf[23] = UInt8(ascii: "Z")
            return String(decoding: buf, as: UTF8.self)
        }

        return String(
            format: "%04lld-%02d-%02dT%02d:%02d:%02d.%03dZ",
            year, month, day, hour, minute, second, millis
        )
    }

    public static func date(from string: String) -> Date? {
        let bytes = Array(string.utf8)
        let count = bytes.count
        guard count >= 20 else { return nil }
        guard bytes[4] == UInt8(ascii: "-"),
              bytes[7] == UInt8(ascii: "-"),
              (bytes[10] == UInt8(ascii: "T") || bytes[10] == UInt8(ascii: " ")),
              bytes[13] == UInt8(ascii: ":"),
              bytes[16] == UInt8(ascii: ":") else { return nil }
        guard let year = parseDigits(bytes, start: 0, length: 4),
              let month = parseDigits(bytes, start: 5, length: 2),
              let day = parseDigits(bytes, start: 8, length: 2),
              let hour = parseDigits(bytes, start: 11, length: 2),
              let minute = parseDigits(bytes, start: 14, length: 2),
              let second = parseDigits(bytes, start: 17, length: 2) else { return nil }
        guard (1...12).contains(month), (1...31).contains(day),
              (0...23).contains(hour), (0...59).contains(minute), (0...60).contains(second) else { return nil }

        var index = 19
        var fractionSeconds = 0.0
        if index < count && bytes[index] == UInt8(ascii: ".") {
            index += 1
            let fracStart = index
            var scale = 0.1
            while index < count && bytes[index] >= UInt8(ascii: "0") && bytes[index] <= UInt8(ascii: "9") {
                fractionSeconds += Double(bytes[index] - UInt8(ascii: "0")) * scale
                scale *= 0.1
                index += 1
            }
            guard index > fracStart else { return nil }
        }

        var tzOffsetSeconds = 0
        guard index < count else { return nil }
        let tzChar = bytes[index]
        if tzChar == UInt8(ascii: "Z") || tzChar == UInt8(ascii: "z") {
            guard index + 1 == count else { return nil }
        } else if tzChar == UInt8(ascii: "+") || tzChar == UInt8(ascii: "-") {
            let sign = tzChar == UInt8(ascii: "+") ? 1 : -1
            if index + 6 == count && bytes[index + 3] == UInt8(ascii: ":"),
               let tzH = parseDigits(bytes, start: index + 1, length: 2),
               let tzM = parseDigits(bytes, start: index + 4, length: 2) {
                tzOffsetSeconds = sign * (tzH * 3_600 + tzM * 60)
            } else if index + 5 == count,
                      let tzH = parseDigits(bytes, start: index + 1, length: 2),
                      let tzM = parseDigits(bytes, start: index + 3, length: 2) {
                tzOffsetSeconds = sign * (tzH * 3_600 + tzM * 60)
            } else {
                return nil
            }
        } else {
            return nil
        }

        let days = daysFromCivil(year: Int64(year), month: month, day: day)
        let wholeSeconds = days * 86_400 + Int64(hour * 3_600 + minute * 60 + second - tzOffsetSeconds)
        return Date(timeIntervalSince1970: Double(wholeSeconds) + fractionSeconds)
    }

    @inline(__always)
    private static func floorDiv(_ a: Int64, _ b: Int64) -> Int64 {
        let q = a / b
        let r = a % b
        return (r != 0 && ((r < 0) != (b < 0))) ? q - 1 : q
    }

    // Howard Hinnant's proleptic Gregorian civil_from_days algorithm.
    @inline(__always)
    private static func civilFromDays(_ zInput: Int64) -> (year: Int64, month: Int, day: Int) {
        let z = zInput + 719_468
        let era = (z >= 0 ? z : z - 146_096) / 146_097
        let doe = UInt64(z - era * 146_097)
        let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365
        let y = Int64(yoe) + era * 400
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153
        let d = Int(doy - (153 * mp + 2) / 5 + 1)
        let m = Int(mp < 10 ? mp + 3 : mp - 9)
        return (y + (m <= 2 ? 1 : 0), m, d)
    }

    // Howard Hinnant's proleptic Gregorian days_from_civil algorithm.
    @inline(__always)
    private static func daysFromCivil(year yInput: Int64, month m: Int, day d: Int) -> Int64 {
        let y = yInput - (m <= 2 ? 1 : 0)
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = UInt64(y - era * 400)
        let mp = UInt64(m > 2 ? m - 3 : m + 9)
        let doy = (153 * mp + 2) / 5 + UInt64(d) - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return era * 146_097 + Int64(doe) - 719_468
    }

    @inline(__always)
    private static func writeDigits(_ buf: inout [UInt8], offset: Int, value: Int, width: Int) {
        var v = value
        var i = offset + width - 1
        while i >= offset {
            buf[i] = UInt8(ascii: "0") + UInt8(v % 10)
            v /= 10
            i -= 1
        }
    }

    @inline(__always)
    private static func parseDigits(_ bytes: [UInt8], start: Int, length: Int) -> Int? {
        var value = 0
        for i in start..<(start + length) {
            let b = bytes[i]
            guard b >= UInt8(ascii: "0") && b <= UInt8(ascii: "9") else { return nil }
            value = value * 10 + Int(b - UInt8(ascii: "0"))
        }
        return value
    }
}
