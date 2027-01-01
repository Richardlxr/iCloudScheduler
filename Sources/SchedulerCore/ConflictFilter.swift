import Foundation

/// An existing calendar entry reduced to what conflict filtering needs. Stays on this machine.
public struct ExistingEntry: Equatable, Sendable {
    public enum Source: Equatable, Sendable { case normal, subscription, birthday, readOnly }
    public var title: String
    public var start: Date
    public var end: Date
    public var allDay: Bool
    public var source: Source
    /// Writable, without invitees and not part of a series: safe to overwrite in place.
    public var editable: Bool

    public init(title: String, start: Date, end: Date, allDay: Bool, source: Source = .normal, editable: Bool = true) {
        self.title = title; self.start = start; self.end = end; self.allDay = allDay; self.source = source
        self.editable = editable
    }
}

/// Decides which overlapping entries are worth reporting as a time conflict.
public enum ConflictFilter {
    /// A duplicate whose start differs by at most this much is treated as the same entry.
    public static let duplicateStartTolerance: TimeInterval = 15 * 60

    /// Words that mark an all-day entry as a date annotation (holiday, workday swap, birthday)
    /// rather than a commitment. Only consulted for all-day entries.
    static let markerWords: [String] = [
        "节", "放假", "假期", "假日", "休息日", "调休", "补班", "上班", "生日", "纪念日",
        "除夕", "元旦", "春节", "清明", "端午", "中秋", "国庆", "七夕", "重阳", "元宵", "腊八", "小年",
        "立春", "雨水", "惊蛰", "春分", "谷雨", "立夏", "小满", "芒种", "夏至", "小暑", "大暑",
        "立秋", "处暑", "白露", "秋分", "寒露", "霜降", "立冬", "小雪", "大雪", "冬至", "小寒", "大寒",
        "holiday", "birthday", "anniversary", "festival", "dayoff", "vacation"
    ]

    /// Holidays, birthdays and similar all-day annotations do not occupy time.
    public static func isDayMarker(_ entry: ExistingEntry) -> Bool {
        if entry.source == .birthday { return true }
        guard entry.allDay else { return false }
        if entry.source == .subscription || entry.source == .readOnly { return true }
        let title = normalize(entry.title)
        return markerWords.contains { title.contains($0) }
    }

    /// The same thing recorded before: a near-identical title at (almost) the same time.
    public static func isNearDuplicate(_ entry: ExistingEntry, title: String, interval: DateInterval, allDay: Bool) -> Bool {
        guard similarTitles(entry.title, title) else { return false }
        switch (entry.allDay, allDay) {
        case (true, true):
            return abs(entry.start.timeIntervalSince(interval.start)) < 12 * 3600
        case (false, false):
            return abs(entry.start.timeIntervalSince(interval.start)) <= duplicateStartTolerance
        case (true, false):
            return interval.start >= entry.start && interval.start < entry.end
        case (false, true):
            return entry.start >= interval.start && entry.start < interval.end
        }
    }

    /// Titles of entries that still count as conflicts, in their original order.
    public static func blocking(_ entries: [ExistingEntry], title: String, interval: DateInterval, allDay: Bool, limit: Int = 8) -> [String] {
        entries.filter { !isDayMarker($0) && !isNearDuplicate($0, title: title, interval: interval, allDay: allDay) }
            .prefix(limit)
            .map { $0.title.isEmpty ? "已有日程" : $0.title }
    }

    /// The one existing entry an addition should overwrite: an editable near-duplicate,
    /// preferring an identical title, then the closest start.
    public static func overwriteIndex(_ entries: [ExistingEntry], title: String, interval: DateInterval, allDay: Bool) -> Int? {
        let needle = normalize(title)
        return entries.indices
            .filter { entries[$0].editable && entries[$0].source == .normal
                && isNearDuplicate(entries[$0], title: title, interval: interval, allDay: allDay) }
            .min { a, b in
                let rank = { (i: Int) in (normalize(entries[i].title) == needle ? 0 : 1, abs(entries[i].start.timeIntervalSince(interval.start))) }
                return rank(a) < rank(b)
            }
    }

    static func similarTitles(_ lhs: String, _ rhs: String) -> Bool {
        let a = normalize(lhs), b = normalize(rhs)
        guard !a.isEmpty, !b.isEmpty else { return false }
        if a == b { return true }
        let (short, long) = a.count <= b.count ? (a, b) : (b, a)
        if short.count >= 2, long.contains(short), Double(short.count) / Double(long.count) >= 0.5 { return true }
        return dice(a, b) >= 0.7
    }

    static func normalize(_ value: String) -> String {
        value.lowercased().filter { !$0.isWhitespace && !$0.isPunctuation && !$0.isSymbol }
    }

    /// Sørensen–Dice coefficient over character bigrams; works for Chinese without segmentation.
    static func dice(_ a: String, _ b: String) -> Double {
        func bigrams(_ s: String) -> [String: Int] {
            let chars = Array(s)
            guard chars.count > 1 else { return [s: 1] }
            var result: [String: Int] = [:]
            for i in 0..<(chars.count - 1) { result[String(chars[i...i + 1]), default: 0] += 1 }
            return result
        }
        let x = bigrams(a), y = bigrams(b)
        let shared = x.reduce(0) { $0 + min($1.value, y[$1.key] ?? 0) }
        let total = x.values.reduce(0, +) + y.values.reduce(0, +)
        return total == 0 ? 0 : 2 * Double(shared) / Double(total)
    }
}
