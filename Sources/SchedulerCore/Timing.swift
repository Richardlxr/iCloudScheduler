import Foundation

/// The day a piece of text points at when it gives no calendar date.
/// The model only classifies the wording; this file picks the instant, so a
/// reminder never depends on model date arithmetic.
public enum DueDay: String, CaseIterable, Sendable {
    case asap
    case today
    case tomorrow
    case dayAfter = "day_after"
    case mon, tue, wed, thu, fri, sat, sun
    case weekend
    case thisWeek = "this_week"
    case nextWeek = "next_week"
    case monthEnd = "month_end"

    public var label: String {
        switch self {
        case .asap: "尽快"
        case .today: "今天"
        case .tomorrow: "明天"
        case .dayAfter: "后天"
        case .mon: "周一"
        case .tue: "周二"
        case .wed: "周三"
        case .thu: "周四"
        case .fri: "周五"
        case .sat: "周六"
        case .sun: "周日"
        case .weekend: "周末"
        case .thisWeek: "本周内"
        case .nextWeek: "下周"
        case .monthEnd: "本月底"
        }
    }
    /// Gregorian weekday number (1 = Sunday) for the cases that name one.
    var weekday: Int? {
        switch self {
        case .mon: 2; case .tue: 3; case .wed: 4; case .thu: 5
        case .fri: 6; case .sat: 7; case .sun: 1
        default: nil
        }
    }
    /// The hour used when the text names a day but no part of the day.
    var defaultHour: Int {
        switch self {
        case .weekend: 10
        default: 9
        }
    }
}

/// Chinese text names a part of the day far more often than a clock time.
public enum DayPart: String, CaseIterable, Sendable {
    case earlyMorning = "early_morning"
    case morning
    case noon
    case afternoon
    case evening

    public var label: String {
        switch self {
        case .earlyMorning: "早上"
        case .morning: "上午"
        case .noon: "中午"
        case .afternoon: "下午"
        case .evening: "晚上"
        }
    }
    public var hour: Int {
        switch self {
        case .earlyMorning: 7
        case .morning: 9
        case .noon: 12
        case .afternoon: 15
        case .evening: 20
        }
    }
}

/// A day and an optional part of it, as reported by the model.
public struct DueWindow: Sendable, Equatable {
    public var day: DueDay?
    public var part: DayPart?
    public init?(day: String?, part: String?) {
        let day = day.flatMap { $0.isEmpty ? nil : DueDay(rawValue: $0) }
        let part = part.flatMap { $0.isEmpty ? nil : DayPart(rawValue: $0) }
        guard day != nil || part != nil else { return nil }
        self.day = day; self.part = part
    }
    public init(day: DueDay?, part: DayPart? = nil) { self.day = day; self.part = part }

    public var label: String {
        switch (day, part) {
        case let (day?, part?): day == .asap ? part.label : day.label + part.label
        case let (day?, nil): day.label
        case let (nil, part?): part.label
        default: ""
        }
    }

    public func resolve(now: Date, timeZone: String, minuteOfDay: Int? = nil) throws -> ResolvedTiming {
        guard let zone = TimeZone(identifier: timeZone) else { throw AppError("无法识别时区：\(timeZone)") }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        calendar.firstWeekday = 2 // Monday, matching the extraction context.
        let minute = minuteOfDay.flatMap { (0..<1440).contains($0) ? $0 : nil }
        let start = try Timing.usableStart(try candidate(now: now, calendar: calendar, minuteOfDay: minute), after: now,
                                           timeZone: timeZone, label: label)
        return ResolvedTiming(startLocal: Temporal.format(start, timeZone: timeZone),
                              note: "原文只写了“\(label)”：已安排在 \(Timing.describe(start, calendar: calendar)) 提醒，可在卡片内调整。")
    }

    private func candidate(now: Date, calendar: Calendar, minuteOfDay: Int?) throws -> Date {
        let today = calendar.startOfDay(for: now)
        let hour = minuteOfDay.map { $0 / 60 } ?? part?.hour
        let minute = (minuteOfDay ?? 0) % 60
        // Without a part of day, "尽快" and a late "今天" fall back to the next readable slot.
        let slot = Timing.nextSlot(after: now, calendar: calendar)
        func laterToday(before cutoff: Int) -> Date? {
            guard calendar.isDate(slot, inSameDayAs: now), calendar.component(.hour, from: slot) <= cutoff else { return nil }
            return slot
        }
        func at(_ hour: Int, _ day: Date) -> Date { Timing.at(hour: hour, minute: minute, day: day, calendar: calendar) }
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: today) ?? today
        let tomorrowSlot = at(hour ?? 9, tomorrow)
        // Early mornings wait for the working day; late nights move to tomorrow.
        let urgent = calendar.component(.hour, from: now) < 8
            ? at(hour ?? 9, today)
            : (laterToday(before: 21) ?? tomorrowSlot)
        // A named part of the day is a real request: keep it, and only move on once today's slot is gone.
        func partOfDay(_ day: Date, fallback: @autoclosure () -> Date) -> Date {
            guard let hour else { return fallback() }
            let value = at(hour, day)
            return value > now.addingTimeInterval(300) ? value : fallback()
        }
        // A bare part of day names no day, so it may roll to tomorrow; an explicit "今天" may not.
        switch day ?? .asap {
        case .asap:
            return hour == nil ? urgent : partOfDay(today, fallback: partOfDay(tomorrow, fallback: urgent))
        case .today:
            if hour != nil { return partOfDay(today, fallback: urgent) }
            if calendar.component(.hour, from: now) < 8 { return at(9, today) }
            return laterToday(before: 22) ?? tomorrowSlot
        case .tomorrow:
            return at(hour ?? 9, tomorrow)
        case .dayAfter:
            return at(hour ?? 9, calendar.date(byAdding: .day, value: 2, to: today) ?? today)
        case .mon, .tue, .wed, .thu, .fri, .sat, .sun:
            guard let weekday = (day ?? .mon).weekday else { return urgent }
            return try Timing.next(weekday: weekday, hour: hour ?? 9, minute: minute, after: now, calendar: calendar)
        case .weekend:
            switch calendar.component(.weekday, from: now) {
            case 1: return partOfDay(today, fallback: urgent) // Sunday is already the end of the weekend.
            case 7: return partOfDay(today, fallback: at(hour ?? 10, tomorrow))
            default: return try Timing.next(weekday: 7, hour: hour ?? 10, minute: minute, after: now, calendar: calendar)
            }
        case .thisWeek:
            // Friday, Saturday and Sunday leave no room to wait for the end of the week.
            if [1, 6, 7].contains(calendar.component(.weekday, from: now)) { return partOfDay(today, fallback: urgent) }
            return try Timing.next(weekday: 6, hour: hour ?? 9, minute: minute, after: now, calendar: calendar)
        case .nextWeek:
            guard let week = calendar.dateInterval(of: .weekOfYear, for: now),
                  let next = calendar.date(byAdding: .day, value: 7, to: week.start) else { throw AppError("无法计算下周的日期。") }
            return at(hour ?? 9, calendar.startOfDay(for: next))
        case .monthEnd:
            guard let month = calendar.dateInterval(of: .month, for: now) else { throw AppError("无法计算本月最后一天。") }
            let lastDay = calendar.startOfDay(for: month.end.addingTimeInterval(-1))
            let value = at(hour ?? 9, lastDay)
            return value > now.addingTimeInterval(12 * 3600) ? value : urgent
        }
    }
}

public struct ResolvedTiming: Sendable, Equatable {
    public let startLocal: String
    public let note: String
}

public enum Timing {
    /// Rounds up to the next half hour at least an hour out, so "尽快" lands on a readable slot.
    static func nextSlot(after now: Date, calendar: Calendar) -> Date {
        let target = now.addingTimeInterval(3600)
        var parts = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: target)
        let minute = parts.minute ?? 0
        parts.second = 0
        if minute > 30 { parts.minute = 0; parts.hour = (parts.hour ?? 0) + 1 }
        else if minute > 0 { parts.minute = 30 }
        return calendar.date(from: parts) ?? target
    }

    static func at(hour: Int, minute: Int = 0, day: Date, calendar: Calendar) -> Date {
        var parts = calendar.dateComponents([.year, .month, .day], from: day)
        parts.hour = hour; parts.minute = minute; parts.second = 0
        return calendar.date(from: parts) ?? day
    }

    static func next(weekday: Int, hour: Int, minute: Int = 0, after now: Date, calendar: Calendar) throws -> Date {
        let match = DateComponents(hour: hour, minute: minute, second: 0, weekday: weekday)
        guard let date = calendar.nextDate(after: now, matching: match, matchingPolicy: .nextTime) else {
            throw AppError("无法计算下一个目标日期。")
        }
        return date
    }

    /// Daylight saving can delete or duplicate a local clock time; step forward until the
    /// value is both in the future and accepted by the same parser the writer uses.
    static func usableStart(_ candidate: Date, after now: Date, timeZone: String, label: String) throws -> Date {
        var value = candidate
        for _ in 0..<6 {
            if value > now, let parsed = try? Temporal.parse(Temporal.format(value, timeZone: timeZone), timeZone: timeZone, allDay: false) {
                return parsed
            }
            value = value.addingTimeInterval(3600)
        }
        throw AppError("无法为“\(label)”找到有效的提醒时刻，请手动填写时间。")
    }

    static let weekdayNames = ["周日", "周一", "周二", "周三", "周四", "周五", "周六"]

    public static func describe(_ date: Date, calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.month, .day, .hour, .minute, .weekday], from: date)
        let weekday = weekdayNames[max(0, min(6, (parts.weekday ?? 1) - 1))]
        return String(format: "%d月%d日 %@ %02d:%02d", parts.month ?? 1, parts.day ?? 1, weekday, parts.hour ?? 0, parts.minute ?? 0)
    }
}

/// A Chinese lunar date, converted on this machine. The model reports the characters it
/// read, never a converted Gregorian date, because lunar arithmetic is where models drift.
public struct LunarDate: Sendable, Equatable {
    public var year: Int?
    public var month: Int
    public var day: Int
    public var isLeapMonth: Bool

    /// Accepts "MM-DD" and "YYYY-MM-DD", with a leading "+" marking a leap month.
    public init?(_ raw: String?) {
        guard var text = raw?.trimmingCharacters(in: .whitespaces), !text.isEmpty else { return nil }
        isLeapMonth = text.hasPrefix("+")
        if isLeapMonth { text.removeFirst() }
        let parts = text.split(separator: "-").map(String.init)
        guard parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isNumber) }) else { return nil }
        switch parts.count {
        case 2: year = nil; month = Int(parts[0]) ?? 0; day = Int(parts[1]) ?? 0
        case 3: year = Int(parts[0]); month = Int(parts[1]) ?? 0; day = Int(parts[2]) ?? 0
        default: return nil
        }
        guard (1...12).contains(month), (1...30).contains(day) else { return nil }
    }

    public var label: String {
        let months = ["正", "二", "三", "四", "五", "六", "七", "八", "九", "十", "冬", "腊"]
        let tens = ["初", "十", "廿", "三"]
        let digits = ["十", "一", "二", "三", "四", "五", "六", "七", "八", "九"]
        let dayText = day == 10 ? "初十" : day == 20 ? "二十" : day == 30 ? "三十"
            : tens[min(3, (day - 1) / 10)] + digits[day % 10]
        return "农历" + (isLeapMonth ? "闰" : "") + months[month - 1] + "月" + dayText
    }

    /// The first matching day at or after `now`, searched in the Chinese calendar itself so
    /// leap months and the varying month lengths come from the system, not from a table.
    public func gregorianDay(onOrAfter now: Date, timeZone: String) throws -> Date {
        guard let zone = TimeZone(identifier: timeZone) else { throw AppError("无法识别时区：\(timeZone)") }
        var gregorian = Calendar(identifier: .gregorian); gregorian.timeZone = zone
        var chinese = Calendar(identifier: .chinese); chinese.timeZone = zone
        // A named year is searched from its own January: the user asked for that year, even if it has passed.
        var cursor = gregorian.startOfDay(for: now)
        if let year, let january = gregorian.date(from: DateComponents(timeZone: zone, year: year, month: 1, day: 1)) {
            cursor = january
        }
        // A lunar date falls once per lunar year, which can run a few weeks past a Gregorian one.
        let horizon = 400
        for _ in 0...horizon {
            let parts = chinese.dateComponents([.month, .day, .isLeapMonth], from: cursor)
            if parts.month == month, parts.day == day, (parts.isLeapMonth ?? false) == isLeapMonth {
                return cursor
            }
            guard let next = gregorian.date(byAdding: .day, value: 1, to: cursor) else { break }
            cursor = next
        }
        throw AppError("\(label)在可预期的范围内不存在，请改用公历日期。")
    }
}

/// Turns the model's relative timeframe, lunar date and deadline flag into concrete values,
/// and repairs common formatting or incomplete-field issues locally so additions rarely stall.
public enum TimingResolver {
    // A resolved slot only answers "when"; provenance and contradiction gaps remain visible in review notes.
    private static let timeWords = ["时间", "时刻", "日期", "几点", "什么时候", "时候", "date", "time"]
    private static let keepWords = ["来源", "出处", "截图", "图片", "附件", "原文", "矛盾", "星期", "周几", "冲突", "无法辨认", "看不清"]

    /// True when a resolved slot fully answers this gap, so the draft no longer needs to display it.
    private static func answeredByResolution(_ entry: String) -> Bool {
        guard !keepWords.contains(where: { entry.localizedCaseInsensitiveContains($0) }) else { return false }
        return timeWords.contains { entry.localizedCaseInsensitiveContains($0) }
    }

    public static func apply(to extraction: Extraction, now: Date, fallbackTimeZone: String,
                             defaultReminder: Int? = nil, fallbackTitleSource: String? = nil,
                             preferences: TimePreferences = .init()) -> Extraction {
        var result = extraction
        let items = LocalCapture.grounded(extraction.events, source: fallbackTitleSource, now: now,
                                          fallbackTimeZone: fallbackTimeZone, defaultReminder: defaultReminder, preferences: preferences)
        let source = items.count == 1 ? fallbackTitleSource : nil
        result.events = items.map { candidate in
            return apply(to: candidate, now: now, fallbackTimeZone: fallbackTimeZone,
                         defaultReminder: defaultReminder, fallbackTitleSource: source, preferences: preferences)
        }
        return result
    }

    public static func apply(to event: ExtractedEvent, now: Date, fallbackTimeZone: String,
                             defaultReminder: Int? = nil, fallbackTitleSource: String? = nil,
                             preferences: TimePreferences = .init(), useSource: Bool = true) -> ExtractedEvent {
        var event = event
        let validFallbackZone = TimeZone(identifier: fallbackTimeZone) != nil ? fallbackTimeZone : TimeZone.current.identifier
        if TimeZone(identifier: event.timeZone) == nil { event.timeZone = validFallbackZone }
        let zone = event.timeZone
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: zone) ?? .current
        var notes: [String] = []
        if let previous = event.dayPartReminder {
            if event.explicitReminder != true { event.reminderMinutes = previous.fallbackMinutes }
            event.dayPartReminder = nil
        }

        if event.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let src = (fallbackTitleSource ?? event.source).trimmingCharacters(in: .whitespacesAndNewlines)
            event.title = src.isEmpty ? "日程提醒" : String(src.prefix(24))
        }

        // Normalize targetStartLocal for update/cancel matching.
        if let rawTarget = event.targetStartLocal,
           let normTarget = Temporal.normalize(rawTarget, targetTimeZone: zone, allDay: true) {
            event.targetStartLocal = normTarget.value
        }

        // An explicit calendar time takes priority over all preferences.
        var unresolvedDate = false
        let original = fallbackTitleSource?.trimmingCharacters(in: .whitespacesAndNewlines)
        let source = useSource ? ((original?.isEmpty == false && (original?.count ?? 0) <= 240) ? original ?? "" : event.source) : ""
        if useSource && event.intent.touchesExistingEvent {
            // A cancellation naming tomorrow should not search every meeting in the next month.
            var originalDay = event.targetStartLocal
            if originalDay == nil, source.count <= 120, !source.contains("\n"),
               let verb = LocalClock.captures(#"改到|挪到|推迟到|提前到|取消|不开了"#, in: source)?.first,
               let index = source.range(of: verb) {
                let evidence = event.intent == .cancel ? source : String(source[..<index.lowerBound])
                if let day = LocalClock.captures(LocalClock.dayPattern, in: evidence)?.first,
                   let found = evidence.range(of: day),
                   LocalClock.captures(LocalClock.dayPattern, in: evidence.replacingCharacters(in: found, with: "")) == nil {
                    originalDay = day
                }
            }
            if let originalDay, Temporal.normalize(originalDay, targetTimeZone: zone, allDay: true) == nil,
               let resolved = LocalClock.parse(originalDay, now: now, calendar: calendar, preferences: preferences) {
                event.targetStartLocal = String(resolved.value.prefix(10))
            } else if event.targetStartLocal == nil { event.targetStartLocal = originalDay }
            if event.intent == .update, let proposed = event.startLocal,
               Temporal.normalize(proposed, targetTimeZone: zone, allDay: event.allDay) == nil,
               let parsed = LocalClock.parse(proposed, now: now, calendar: calendar, preferences: preferences),
               parsed.slot != nil || LocalClock.captures(LocalClock.clockPattern, in: proposed) != nil {
                event.startLocal = parsed.value
                event.allDay = false
            }
        }
        if useSource { event.applyWrittenIntent(source, now: now, calendar: calendar, preferences: preferences) }
        let part = DayPart(rawValue: event.dayPart ?? "")
        var appointmentPart = part
        let slot = useSource ? preferences.slot(for: event, part: part) : part.map(TimeSlot.slot)
        event.inferredSlot = nil
        event.inferredStartLocal = nil
        let mayInferAfternoon = event.kind == "event" && ["开会", "会议", "面试", "聚餐", "组会", "上课"].contains(where: source.contains)
        if event.intent == .add, !event.allDay {
            if event.isDeadline != true, event.endLocal == nil, event.plannedLocal == nil, event.remindAtLocal == nil,
               let phrase = LocalClock.appointmentPhrase(source) {
                if let clock = LocalClock.parse(phrase, now: now, calendar: calendar, preferences: preferences,
                                                inferAfternoon: mayInferAfternoon, scene: event) {
                    if event.startLocal != clock.value || clock.note != nil {
                        notes.append(clock.note ?? "按原文中的日期和钟点安排。")
                    }
                    event.startLocal = clock.value
                    event.inferredSlot = clock.slot
                    appointmentPart = clock.part ?? part
                } else {
                    event.timeConcern = "原文的时间“\(phrase)”需要核对。"
                    event.startLocal = nil
                    unresolvedDate = true
                }
            } else if let rawStart = event.startLocal, Temporal.normalize(rawStart, targetTimeZone: zone, allDay: false) == nil,
                      let parsed = LocalClock.parse(rawStart, now: now, calendar: calendar, preferences: preferences,
                                                    deadline: event.isDeadline == true, inferAfternoon: mayInferAfternoon, scene: event) {
                event.startLocal = parsed.value
                event.inferredSlot = parsed.slot
                appointmentPart = parsed.part ?? part
                if let note = parsed.note { notes.append(note) }
            }
        }

        // Normalize explicit startLocal when provided.
        if let rawStart = event.startLocal {
            if let norm = Temporal.normalize(rawStart, targetTimeZone: zone, allDay: event.allDay) {
                if let dstNote = norm.note { notes.append(dstNote) }
                if norm.allDay {
                    if !event.allDay {
                        if let slot, let timed = Temporal.normalize(norm.value + "T" + TimePreferences.clock(preferences.minutes(for: slot)) + ":00",
                                                                   targetTimeZone: zone, allDay: false) {
                            event.startLocal = timed.value
                            event.endLocal = nil
                            event.allDay = false
                            event.inferredSlot = slot
                            notes.append(preferences.explanation(slot) + "，安排在 " + TimePreferences.clock(preferences.minutes(for: slot)) + "。")
                        } else if event.isDeadline == true,
                                  let timed = Temporal.normalize("\(norm.value)T18:00:00", targetTimeZone: zone, allDay: false) {
                            event.startLocal = timed.value
                            event.endLocal = nil
                            event.allDay = false
                            notes.append("原文只写了日期且为截止时间，已安排在当天 18:00。")
                        } else if event.isTask || (event.kind == "event" && event.endLocal == nil && event.intent == .add),
                                  let timed = Temporal.normalize(norm.value + "T" + TimePreferences.clock(preferences.minutes(for: .morning)) + ":00", targetTimeZone: zone, allDay: false) {
                            event.startLocal = timed.value
                            event.endLocal = nil
                            event.allDay = false
                            notes.append("原文只写了日期，已安排在当天 " + TimePreferences.clock(preferences.minutes(for: .morning)) + "。")
                        } else {
                            event.startLocal = norm.value
                            event.allDay = true
                        }
                    } else {
                        event.startLocal = norm.value
                    }
                } else {
                    event.startLocal = norm.value
                    event.allDay = false
                }
            } else if event.intent == .add {
                unresolvedDate = true
                notes.append("没能读懂时间“\(rawStart.prefix(60))”，请选一个时间。")
                event.startLocal = nil
            }
        }

        // Convert Chinese lunar dates locally.
        if let lunar = LunarDate(event.lunarDate), event.startLocal == nil {
            if let day = try? lunar.gregorianDay(onOrAfter: now, timeZone: zone) {
                let window = DueWindow(day: nil, part: DayPart(rawValue: event.dayPart ?? ""))
                if let hour = window.part?.hour,
                   let instant = try? Timing.usableStart(Self.at(hour: hour, day: day, zone: zone), after: now, timeZone: zone, label: lunar.label) {
                    event.startLocal = Temporal.format(instant, timeZone: zone)
                    event.endLocal = nil; event.allDay = false
                } else {
                    // A lunar date on its own is a date, not an instant: keep it as a whole day.
                    event.startLocal = Temporal.format(day, timeZone: zone, allDay: true)
                    event.endLocal = Temporal.format(calendar.date(byAdding: .day, value: 1, to: day) ?? day, timeZone: zone, allDay: true)
                    event.allDay = true
                }
                notes.append("\(lunar.label)已按本机换算为 \(event.startLocal ?? "")\(event.allDay ? "（全天）" : "")。")
            } else {
                unresolvedDate = true
                event.missing.append("可换算的公历日期")
            }
        }
        event.lunarDate = nil

        // A concrete appointment from the source can supersede an "asap" guess.
        let hasAppointmentTime = event.startLocal != nil || slot != nil || (event.dueDay != nil && event.dueDay != "asap")
        // Resolve a day and a suggested time together so a preference never changes the day.
        if !unresolvedDate, event.startLocal == nil, !event.allDay {
            let day = DueDay(rawValue: event.dueDay ?? "")
            let window = DueWindow(day: day, part: part)
            var minute = slot.map { preferences.minutes(for: $0) }
            if part == nil && slot == nil, let day, ![.asap, .thisWeek, .weekend, .monthEnd, .nextWeek].contains(day) {
                minute = event.isDeadline == true ? 1080 : preferences.minutes(for: .morning)
            }
            if (day != nil || part != nil || slot != nil && event.intent == .add),
               let resolved = try? window.resolve(now: now, timeZone: zone, minuteOfDay: minute) {
                event.startLocal = resolved.startLocal
                event.endLocal = nil
                event.inferredSlot = slot
                if let slot {
                    notes.append(preferences.explanation(slot) + "，暂定 " + ExtractedEvent.shortTime(resolved.startLocal) + "。")
                } else {
                    notes.append(resolved.note.replacingOccurrences(of: " 提醒，可在卡片内调整。", with: "，可在卡片内调整。"))
                }
            }
        }
        event.dueDay = nil; event.dayPart = nil

        // Repair all-day or endLocal anomalies locally for additions (and valid dates).
        if event.allDay, let startStr = event.startLocal,
           let startDate = try? Temporal.parse(startStr, timeZone: zone, allDay: true) {
            let normEnd = event.endLocal.flatMap { Temporal.normalize($0, targetTimeZone: zone, allDay: true)?.value }
            let endDate = normEnd.flatMap { try? Temporal.parse($0, timeZone: zone, allDay: true) }
            if let normEnd, let endDate, endDate > startDate, endDate.timeIntervalSince(startDate) <= 366 * 86400 {
                event.endLocal = normEnd
            } else {
                event.endLocal = Temporal.format(calendar.date(byAdding: .day, value: 1, to: startDate) ?? startDate, timeZone: zone, allDay: true)
            }
        } else if !event.allDay, let startStr = event.startLocal,
                  let startDate = try? Temporal.parse(startStr, timeZone: zone, allDay: false),
                  let rawEnd = event.endLocal {
            let normEnd = Temporal.normalize(rawEnd, targetTimeZone: zone, allDay: false)
            let endDate = normEnd.flatMap { !$0.allDay ? (try? Temporal.parse($0.value, timeZone: zone, allDay: false)) : nil }
            if let normEnd, let endDate, endDate > startDate, endDate.timeIntervalSince(startDate) <= 366 * 86400 {
                event.endLocal = normEnd.value
            } else if event.intent == .add {
                event.endLocal = nil
                notes.append("结束时间不合理，已按时间点提醒保存。")
            }
        }

        if event.isDeadline == true && event.startLocal == nil && (event.plannedLocal != nil || event.remindAtLocal != nil) {
            unresolvedDate = true
        }

        // Ultimate fallback for additions with no resolved time at all: pick the nearest ASAP slot locally.
        if event.intent == .add && event.startLocal == nil && !unresolvedDate {
            if let resolved = try? DueWindow(day: .asap).resolve(now: now, timeZone: zone),
               let parsed = try? Temporal.parse(resolved.startLocal, timeZone: zone, allDay: false) {
                event.allDay = false
                event.endLocal = nil
                event.startLocal = resolved.startLocal
                notes.append("原文未明确具体时间：已暂定在 \(Timing.describe(parsed, calendar: calendar)) 提醒，可直接修改或撤销。")
            }
        }

        if event.inferredSlot != nil && useSource && event.isDeadline != true && event.intent == .add {
            event.inferredStartLocal = event.startLocal
        } else {
            event.inferredSlot = nil
        }
        event.resolveIndependentTimes(now: now, calendar: calendar, preferences: preferences, notes: &notes)

        // Deadlines, point reminders, and past-reminder auto-downgrade.
        if let startStr = event.startLocal {
            if event.isDeadline == true, !event.allDay, event.explicitReminder != true, event.reminderMinutes != nil {
                let lead = leadTimes(before: startStr, timeZone: zone, now: now)
                event.reminderMinutes = lead.first
                event.extraReminderMinutes = Array(lead.dropFirst())
                notes.append("这是截止时间：" + lead.reversed().map { describe(minutes: $0) }.joined(separator: "、") + "各提醒一次。")
            } else if event.isPointReminder && (event.isTask || event.title == "日程提醒"), event.explicitReminder == false, event.reminderMinutes != nil {
                event.reminderMinutes = 0
            } else if hasAppointmentTime {
                event.inferDayPartReminder(now: now, preferences: preferences, part: appointmentPart)
                if event.dayPartReminder != nil, event.reminderMinutes == 0 {
                    notes.append("原提前提醒时刻已过，已自动改为开始时提醒。")
                }
            }

            if !event.allDay, let startDate = try? Temporal.parse(startStr, timeZone: zone, allDay: false), startDate >= now {
                if let extras = event.extraReminderMinutes, !extras.isEmpty {
                    event.extraReminderMinutes = extras.filter { startDate.addingTimeInterval(Double(-$0 * 60)) >= now }
                }
                if let primary = event.reminderMinutes, primary > 0,
                   startDate.addingTimeInterval(Double(-primary * 60)) < now {
                    event.reminderMinutes = 0
                    notes.append("原提前提醒时刻已过，已自动改为开始时提醒。")
                }
            }

            event.missing = event.missing.filter { !answeredByResolution($0) }
        }

        // Normalize repeatUntil and drop broken recurrence rules on additions instead of blocking.
        if let rawUntil = event.repeatUntil,
           let normUntil = Temporal.normalize(rawUntil, targetTimeZone: zone, allDay: true) {
            event.repeatUntil = normUntil.value
        }
        if event.intent == .add, let recurrence = event.recurrence,
           !recurrence.errors(start: event.startLocal, timeZone: zone).isEmpty {
            event.repeatRule = nil
            event.repeatDays = nil
            event.repeatUntil = nil
            event.repeatCount = nil
            event.timeConcern = "重复规则信息不完整，请核对后决定是否仅添加一次。"
            notes.append("如果不调整重复规则，确认后将按单次日程保存。")
        }

        event.extraReminderMinutes = event.extraReminderMinutes.map { minutes in
            Array(Set(minutes.filter { (0...10080).contains($0) && $0 != event.reminderMinutes })).sorted().prefix(4).map { $0 }
        }
        if let existing = event.timingNote, !existing.isEmpty { notes.insert(existing, at: 0) }
        event.timingNote = notes.isEmpty ? nil : notes.joined(separator: "\n")
        return event
    }

    private static func at(hour: Int, day: Date, zone: String) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: zone) ?? .current
        return Timing.at(hour: hour, day: day, calendar: calendar)
    }

    /// Two alarms for anything at least a day out, one otherwise: enough warning without noise.
    private static func leadTimes(before startLocal: String?, timeZone: String, now: Date) -> [Int] {
        guard let startLocal, let start = try? Temporal.parse(startLocal, timeZone: timeZone, allDay: false) else { return [0] }
        let available = start.timeIntervalSince(now)
        if available >= 2 * 86400 { return [0, 1440] }
        if available >= 8 * 3600 { return [0, 240] }
        return [0]
    }

    private static func describe(minutes: Int) -> String {
        switch minutes {
        case 0: "截止当时"
        case 1440: "提前一天"
        case 60...: "提前 \(minutes / 60) 小时"
        default: "提前 \(minutes) 分钟"
        }
    }
}
