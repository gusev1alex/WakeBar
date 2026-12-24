import Foundation

/// A strict 24-hour clock value, containing only ASCII digits and a colon.
struct WakeClockTime: Equatable, Sendable {
    let hour: Int
    let minute: Int

    init?(_ text: String) {
        let bytes = Array(text.utf8)
        guard bytes.count == 5, bytes[2] == 58,
              [bytes[0], bytes[1], bytes[3], bytes[4]].allSatisfy({ (48...57).contains($0) }) else { return nil }
        let hour = Int(bytes[0] - 48) * 10 + Int(bytes[1] - 48)
        let minute = Int(bytes[3] - 48) * 10 + Int(bytes[4] - 48)
        guard (0...23).contains(hour), (0...59).contains(minute) else { return nil }
        self.hour = hour
        self.minute = minute
    }

    func nextOccurrence(after now: Date, calendar: Calendar = .current) -> Date? {
        let components = DateComponents(hour: hour, minute: minute, second: 0)
        // Evaluate both occurrences during the autumn DST transition and choose the earliest future one.
        let first = calendar.nextDate(after: now, matching: components, matchingPolicy: .strict, repeatedTimePolicy: .first, direction: .forward)
        let last = calendar.nextDate(after: now, matching: components, matchingPolicy: .strict, repeatedTimePolicy: .last, direction: .forward)
        return [first, last].compactMap { $0 }.filter { $0 > now }.min()
    }
}

func wakeClockString(_ date: Date, calendar: Calendar = .current) -> String {
    let components = calendar.dateComponents([.hour, .minute], from: date)
    return String(format: "%02d:%02d", components.hour ?? 0, components.minute ?? 0)
}

func nextQuarter(_ now: Date = Date(), calendar: Calendar = .current) -> Date {
    let minute = calendar.component(.minute, from: now)
    let floor = calendar.dateInterval(of: .minute, for: now)?.start ?? now
    let candidate = calendar.date(byAdding: .minute, value: 15 - minute % 15, to: floor) ?? now.addingTimeInterval(900)
    return candidate.timeIntervalSince(now) < 20
        ? (calendar.date(byAdding: .minute, value: 15, to: candidate) ?? candidate.addingTimeInterval(900))
        : candidate
}
