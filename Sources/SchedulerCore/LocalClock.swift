import Foundation

/// A deliberately small grammar for quoted Chinese time expressions. The model can
/// preserve a phrase verbatim rather than doing calendar arithmetic.
enum LocalClock {
    struct Moment {
        let value: String
        var slot: TimeSlot?
        var part: DayPart?
        var note: String?
    }
    static let dayPattern = #"(?:大后天|今天|明天|后天|今晚|明晚|今早|明早|明日|今日|后日|(?:这|本|下)?(?:周|星期|礼拜)[一二三四五六日天]|[0-9]{4}[-/][0-9]{1,2}[-/][0-9]{1,2})"#
    static let partPattern = #"(?:早上|清晨|上午|中午|下午|傍晚|晚上|夜里|凌晨)"#
    static let clockPattern = #"(?:[0-9]{1,2}|[零一二两三四五六七八九十]{1,3})(?:[:：][0-9]{2}|[点时](?:半|一刻|三刻|[零一二两三四五六七八九十0-9]{1,3}分?)?)"#
    static let leadPattern = #"提前(半|[零一二两三四五六七八九十0-9]{1,4})(?:个)?(分钟|小时|天)(?:给我)?(?:提醒|通知)"#
    static let onTimePattern = #"(?:准时|到点|开始时|开始的时候)(?:给我)?(?:提醒|通知)"#
    static let expression = dayPattern + "(?:" + partPattern + ")?(?:" + clockPattern + ")?"
    static let timeOfDay = "(?:" + partPattern + "(?:" + clockPattern + ")?|" + clockPattern + ")"

    /// Only return a pair if the rest of the input can still pass the ordinary
    /// single-appointment grammar. A bare alert clock belongs to the appointment day.
    static func separatingAlarm(_ text: String) -> (appointment: String, alert: String)? {
        guard text.contains("提醒") || text.contains("通知") else { return nil }
        let when = "(?:" + expression + "|" + timeOfDay + ")"
        let suffix = #"(?:就好|就行|一下)?[。!！]?$"#
        if let terms = captures("^(.+?)[,，。]?(?:请|在)?(" + when + #")(?:再|记得)?(?:给我)?(?:提醒|通知)(?:我)?"# + suffix, in: text)
            ?? captures(#"^(.+?)[,，。]?(?:提醒|通知)(?:我)?(?:可以)?(?:定|放|设|安排)?在("# + when + ")" + suffix, in: text) {
            return (terms[1], terms[2])
        }
        if let terms = captures("^(" + dayPattern + ")(" + timeOfDay + ")(?:提醒|通知)我(" + timeOfDay + ".+)$", in: text) {
            return (terms[1] + terms[3], terms[2])
        }
        return nil
    }

    static func captures(_ pattern: String, in text: String) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        return (0..<match.numberOfRanges).map { index in
            Range(match.range(at: index), in: text).map { String(text[$0]) } ?? ""
        }
    }

    static func number(_ raw: String) -> Int? {
        guard !raw.isEmpty else { return nil }
        if let n = Int(raw) { return n }
        let digits = Array("零一二三四五六七八九")
        let parts = raw.replacingOccurrences(of: "两", with: "二").split(separator: "十", omittingEmptySubsequences: false)
        func digit(_ value: Substring) -> Int? { value.count == 1 ? digits.firstIndex(of: value.first!) : nil }
        if parts.count == 1 { return digit(parts[0]) }
        guard parts.count == 2, let tens = parts[0].isEmpty ? 1 : digit(parts[0]),
              let units = parts[1].isEmpty ? 0 : digit(parts[1]) else { return nil }
        return tens * 10 + units
    }

    static func offsetMinutes(_ lead: [String]) -> Int? {
        guard lead.count >= 3 else { return nil }
        let scale = lead[2] == "天" ? 1440 : lead[2] == "小时" ? 60 : 1
        if lead[1] == "半" { return scale == 1 ? nil : scale / 2 }
        guard let n = number(lead[1]), (0...10080).contains(n * scale) else { return nil }
        return n * scale
    }

    static func minute(_ clock: String, part: String, inferAfternoon: Bool) -> Int? {
        guard let tokens = captures(#"^([^:：点时]+)([:：点时])(.*)$"#, in: clock),
              var hour = number(tokens[1]), (0..<24).contains(hour) else { return nil }
        let minute: Int
        switch tokens[3] {
        case "": minute = 0
        case "半": minute = 30
        case "一刻": minute = 15
        case "三刻": minute = 45
        default:
            let digits = tokens[3].replacingOccurrences(of: "分", with: "")
            guard let m = number(digits), (0..<60).contains(m) else { return nil }
            minute = m
        }
        switch part {
        case "下午", "傍晚", "晚上", "夜里", "中午":
            guard hour != 0 else { return nil }
            if hour < 12 && !(part == "中午" && hour == 11) { hour += 12 }
            if ["晚上", "夜里"].contains(part) && hour == 12 { return nil }
        case "早上", "上午", "凌晨", "清晨":
            guard hour <= 12 else { return nil }
            if hour == 12 && part == "凌晨" { hour = 0 }
        default:
            if inferAfternoon && (1...6).contains(hour) && !tokens[1].hasPrefix("0") { hour += 12 }
            else if hour < 7 && !tokens[1].hasPrefix("0") { return nil }
        }
        return hour * 60 + minute
    }

    private static func day(_ token: String, now: Date, calendar: Calendar) -> Date? {
        let today = calendar.startOfDay(for: now)
        if let date = Temporal.normalize(token, targetTimeZone: calendar.timeZone.identifier, allDay: true) {
            return try? Temporal.parse(date.value, timeZone: calendar.timeZone.identifier, allDay: true)
        }
        let offset: Int
        switch token {
        case "", "今天", "今日", "今晚", "今早": offset = 0
        case "明天", "明日", "明晚", "明早": offset = 1
        case "后天", "后日": offset = 2
        case "大后天": offset = 3
        default:
            guard let last = token.last, let index = Array("一二三四五六日天").firstIndex(of: last) else { return nil }
            let weekday = (calendar.component(.weekday, from: today) + 5) % 7
            let delta = min(index, 6) - weekday
            if token.hasPrefix("下") { offset = delta + 7 }
            else if token.hasPrefix("本") || token.hasPrefix("这") { offset = delta }
            else { offset = (delta + 7) % 7 }
        }
        return calendar.date(byAdding: .day, value: offset, to: today)
    }

    static func parse(_ phrase: String, now: Date, calendar: Calendar, preferences: TimePreferences,
                      deadline: Bool = false, inferAfternoon: Bool = false, relativeTo base: Date? = nil,
                      scene: ExtractedEvent? = nil) -> Moment? {
        let zone = calendar.timeZone.identifier
        if let stamp = Temporal.normalize(phrase, targetTimeZone: zone, allDay: false), !stamp.allDay {
            return Moment(value: stamp.value, note: stamp.note)
        }
        let text = phrase.filter { !$0.isWhitespace }
        let pattern = "^(" + dayPattern + ")?(" + partPattern + ")?(" + clockPattern + ")?(之前|以前|前|截止)?$"
        guard !text.isEmpty, let parts = captures(pattern, in: text),
              !parts[1...3].allSatisfy(\.isEmpty), deadline || parts[4].isEmpty,
              var date = day(parts[1], now: parts[1].isEmpty ? base ?? now : now, calendar: calendar) else { return nil }
        let period = parts[1].hasSuffix("晚") ? "晚上" : parts[1].hasSuffix("早") ? "早上" : parts[2]
        let part: DayPart?
        switch period {
        case "早上", "清晨": part = .earlyMorning
        case "上午": part = .morning
        case "中午": part = .noon
        case "下午": part = .afternoon
        case "晚上", "夜里", "傍晚": part = .evening
        default: part = nil
        }
        var slot: TimeSlot?
        var note: String?
        let minuteOfDay: Int
        if !parts[3].isEmpty {
            guard let minutes = minute(parts[3], part: period, inferAfternoon: inferAfternoon) else { return nil }
            minuteOfDay = minutes
            if period.isEmpty && minutes >= 13 * 60 && minute(parts[3], part: "", inferAfternoon: false) == nil {
                note = "原文没有写上午或下午，按下午 \(TimePreferences.clock(minutes)) 安排。"
            }
        } else if !period.isEmpty {
            guard let part else { return nil }
            let selected = scene.flatMap { preferences.slot(for: $0, part: part) } ?? TimeSlot.slot(for: part)
            minuteOfDay = preferences.minutes(for: selected)
            slot = selected
            note = preferences.explanation(selected) + "，暂定 " + TimePreferences.clock(minuteOfDay) + "。"
        } else if deadline && ["前", "之前", "以前"].contains(parts[4]) {
            guard let previous = calendar.date(byAdding: .day, value: -1, to: date) else { return nil }
            date = previous
            minuteOfDay = 1439
            note = "“\(phrase)”按前一天 23:59 截止。"
        } else {
            minuteOfDay = deadline ? 1080 : preferences.minutes(for: .morning)
            note = "原文没有写钟点，按当天 \(TimePreferences.clock(minuteOfDay)) 安排。"
        }
        let value = Temporal.format(date, timeZone: zone, allDay: true) + "T" + TimePreferences.clock(minuteOfDay) + ":00"
        guard let instant = try? Temporal.parse(value, timeZone: zone, allDay: false) else { return nil }
        if parts[1].isEmpty && base == nil && instant <= now {
            guard let next = calendar.date(byAdding: .day, value: 1, to: instant) else { return nil }
            return Moment(value: Temporal.format(next, timeZone: zone), slot: slot, part: part, note: note)
        }
        return Moment(value: value, slot: slot, part: part, note: note)
    }

    /// Extract one clearly scoped appointment. Never select one of several alternatives.
    static func appointmentPhrase(_ source: String) -> String? {
        guard source.count <= 160, !source.contains("\n") else { return nil }
        let text = source.filter { !$0.isWhitespace }
            .replacingOccurrences(of: leadPattern, with: "", options: .regularExpression)
            .replacingOccurrences(of: onTimePattern, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"(?:不用|无需|不要|取消|不必|别)(?:再)?(?:提前)?(?:给我)?(?:提醒|通知)"#, with: "", options: .regularExpression)
        let pattern = dayPattern + "(?:" + partPattern + ")?(?:" + clockPattern + ")?"
        guard let match = captures(pattern, in: text)?.first, let range = text.range(of: match) else { return nil }
        let rest = text.replacingCharacters(in: range, with: "")
        guard rest.range(of: #"[0-9点时分刻秒周月日昨今明后至或改晚早午]|星期|取消|不开|不要|别在|提前|截止|之前|以前|每|推迟|[一二三四五六七八九十]分"#, options: .regularExpression) == nil,
              match.hasSuffix("晚") || match.hasSuffix("早") || captures(partPattern, in: match) != nil || captures(clockPattern, in: match) != nil else { return nil }
        return match
    }

}
