import Foundation

/// What happened on one calendar day.
struct DayGroup<Item>: Identifiable {
    let date: Date
    var items: [Item]
    var id: Date { date }

    var title: String {
        if Calendar.current.isDateInToday(date) { return T("今天", "Today") }
        if Calendar.current.isDateInYesterday(date) { return T("昨天", "Yesterday") }
        return date.formatted(.dateTime.month().day().weekday().locale(PulseLanguage.locale))
    }
}

extension Sequence {
    /// Splits by calendar day and keeps the order the items already have.
    func byDay(calendar: Calendar = .current, _ date: (Element) -> Date) -> [DayGroup<Element>] {
        reduce(into: []) { days, item in
            let day = calendar.startOfDay(for: date(item))
            if days.last?.date == day {
                days[days.count - 1].items.append(item)
            } else {
                days.append(DayGroup(date: day, items: [item]))
            }
        }
    }
}
