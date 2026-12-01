import Foundation

/// The time axis of a history chart, and how a bucket's stretch reads.
public enum HistoryAxis {
    /// Ticks for `span`: whole minutes up to an hour (every minute over 5
    /// minutes, every 3 over 15, every 10 over an hour), every three hours
    /// of local time for a day, local midnights for a week. Ticks too close
    /// to an edge are left out, where their labels would be cut. A label
    /// starts at its tick and runs to the right, so the right edge keeps a
    /// label's width free (a tenth of a pane's chart).
    public static func ticks(_ span: ClosedRange<Date>, calendar: Calendar = .current) -> [Date] {
        let length = span.upperBound.timeIntervalSince(span.lowerBound)
        guard length > 0 else { return [] }
        let ticks: [Date]
        if length <= 7_200 {
            let step: TimeInterval = length <= 360 ? 60 : (length <= 1_200 ? 180 : 600)
            let first = (span.lowerBound.timeIntervalSinceReferenceDate / step).rounded(.up) * step
            ticks = stride(from: first, through: span.upperBound.timeIntervalSinceReferenceDate, by: step).map { Date(timeIntervalSinceReferenceDate: $0) }
        } else if length <= 129_600 {
            ticks = localTimes(span, calendar: calendar) { calendar.component(.minute, from: $0) == 0 && calendar.component(.hour, from: $0) % 3 == 0 }
        } else {
            ticks = localTimes(span, calendar: calendar) { calendar.component(.minute, from: $0) == 0 && calendar.component(.hour, from: $0) == 0 }
        }
        return ticks.filter { $0.timeIntervalSince(span.lowerBound) > length * 0.03 && span.upperBound.timeIntervalSince($0) > length * 0.1 }
    }

    /// The whole local hours in `span` that `keep` takes.
    private static func localTimes(_ span: ClosedRange<Date>, calendar: Calendar, keep: (Date) -> Bool) -> [Date] {
        guard var hour = calendar.dateInterval(of: .hour, for: span.lowerBound)?.start else { return [] }
        var result: [Date] = []
        while hour <= span.upperBound {
            if hour >= span.lowerBound, keep(hour) { result.append(hour) }
            guard let next = calendar.date(byAdding: .hour, value: 1, to: hour) else { break }
            hour = next
        }
        return result
    }

    /// A tick's label: "14:30" up to a day ("12/1" at a midnight within a
    /// day), "12/1" for a week.
    public static func label(_ date: Date, span: ClosedRange<Date>, calendar: Calendar = .current) -> String {
        let length = span.upperBound.timeIntervalSince(span.lowerBound)
        let parts = calendar.dateComponents([.month, .day, .hour, .minute], from: date)
        let day = "\(parts.month ?? 0)/\(parts.day ?? 0)"
        if length > 129_600 { return day }
        if length > 7_200, parts.hour == 0, parts.minute == 0 { return day }
        return clock(parts)
    }

    /// A bucket's stretch for a read-out: "14:00–14:01", with its day over a
    /// week: "12/1 14:00–14:10".
    public static func stretch(_ start: Date, _ end: Date, span: ClosedRange<Date>, calendar: Calendar = .current) -> String {
        let from = calendar.dateComponents([.month, .day, .hour, .minute], from: start)
        let to = calendar.dateComponents([.hour, .minute], from: end)
        let length = span.upperBound.timeIntervalSince(span.lowerBound)
        let prefix = length > 129_600 ? "\(from.month ?? 0)/\(from.day ?? 0) " : ""
        return prefix + clock(from) + "–" + clock(to)
    }

    private static func clock(_ parts: DateComponents) -> String {
        let hour = parts.hour ?? 0
        let minute = parts.minute ?? 0
        return (hour < 10 ? "0" : "") + String(hour) + ":" + (minute < 10 ? "0" : "") + String(minute)
    }
}
