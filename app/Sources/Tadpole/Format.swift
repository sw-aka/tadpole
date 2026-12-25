import Foundation
import TadpoleCore

enum Format {
    static func duration(_ seconds: Double) -> String { BoxFace.duration(Int(seconds)) }

    /// "in 7 days". Tadpole deletes once an hour, so minutes would promise too much.
    static func timeLeft(until date: Date, now: Date = Date()) -> String {
        let hours = Int((date.timeIntervalSince(now) / 3600).rounded())
        if hours < 1 { return "within the hour" }
        if hours == 1 { return "in 1 hour" }
        return hours < 48 ? "in \(hours) hours" : "in \(Int((Double(hours) / 24).rounded())) days"
    }

    static func date(_ date: Date) -> String {
        let time = date.formatted(date: .omitted, time: .shortened)
        if Calendar.current.isDateInToday(date) { return "Today, \(time)" }
        if Calendar.current.isDateInYesterday(date) { return "Yesterday, \(time)" }
        return date.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated)) + ", \(time)"
    }
}
