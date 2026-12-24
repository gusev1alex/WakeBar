import Foundation

@main struct TimeSelectionTests {
    static func main() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 3 * 3600)!
        func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int, _ second: Int = 0) -> Date {
            calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute, second: second))!
        }
        func check(_ condition: @autoclosure () -> Bool, _ label: String) {
            guard condition() else { fatalError("FAIL \(label)") }
            print("PASS \(label)")
        }
        for value in ["00:00", "23:59", "03:07", "12:34"] {
            check(WakeClockTime(value) != nil, "accept \(value)")
        }
        for value in ["", "03", "3:07", "03:7", "24:00", "23:60", "-1:00", "00.00", "03:070", "03:07 ", " 03:07", "０３:０７", "03:0a", "3a:07", "\n03:07"] {
            check(WakeClockTime(value) == nil, "reject \(value.debugDescription)")
        }
        let before = date(2026, 12, 24, 2, 59, 11)
        check(WakeClockTime("03:07")?.nextOccurrence(after: before, calendar: calendar) == date(2026, 12, 24, 3, 7), "same day exact minute")
        let after = date(2026, 12, 24, 3, 7, 1)
        check(WakeClockTime("03:07")?.nextOccurrence(after: after, calendar: calendar) == date(2026, 12, 25, 3, 7), "past rolls to tomorrow")
        let midnight = date(2026, 12, 24, 23, 58, 12)
        check(WakeClockTime("00:02")?.nextOccurrence(after: midnight, calendar: calendar) == date(2026, 12, 25, 0, 2), "midnight rollover")
        check(wakeClockString(date(2026, 12, 24, 3, 7), calendar: calendar) == "03:07", "format padded clock")
        check(nextQuarter(date(2026, 12, 24, 3, 7), calendar: calendar) == date(2026, 12, 24, 3, 15), "slider next quarter")
        check(nextQuarter(date(2026, 12, 24, 3, 14, 50), calendar: calendar) == date(2026, 12, 24, 3, 30), "near quarter chooses safe quarter")
        check(nextQuarter(midnight, calendar: calendar) == date(2026, 12, 25, 0, 0), "slider midnight rollover")
        calendar.timeZone = TimeZone(identifier: "Europe/Berlin")!
        let dst = date(2026, 3, 29, 0, 0)
        check(WakeClockTime("02:30")?.nextOccurrence(after: dst, calendar: calendar) == date(2026, 3, 30, 2, 30), "skip nonexistent spring DST time")
    }
}
