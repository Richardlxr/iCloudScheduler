import Foundation

public enum Temporal {
    public static func parse(_ value: String, timeZone: String, allDay: Bool) throws -> Date {
        guard let zone = TimeZone(identifier: timeZone) else { throw AppError("无法识别时区：\(timeZone)") }
        let pattern = allDay ? #"^\d{4}-\d{2}-\d{2}$"# : #"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}$"#
        guard value.range(of: pattern, options: .regularExpression) != nil else {
            throw AppError(allDay ? "全天日期须使用 YYYY-MM-DD。" : "时间须使用 YYYY-MM-DDTHH:mm:ss。")
        }
        let parts = value.split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
        guard parts.count == (allDay ? 3 : 6) else { throw AppError("日期或时间无效。") }
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = zone
        var components = DateComponents(timeZone: zone, year: parts[0], month: parts[1], day: parts[2])
        components.hour = allDay ? 12 : parts[3]
        components.minute = allDay ? 0 : parts[4]; components.second = allDay ? 0 : parts[5]
        guard let result = calendar.date(from: components) else { throw AppError("日期或时间无效。") }
        let roundTrip = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: result)
        guard roundTrip.year == components.year, roundTrip.month == components.month, roundTrip.day == components.day,
              roundTrip.hour == components.hour, roundTrip.minute == components.minute, roundTrip.second == components.second else {
            throw AppError("日期不存在，或处于夏令时跳过的时段。")
        }
        if allDay { return calendar.startOfDay(for: result) }
        let before = calendar.startOfDay(for: result).addingTimeInterval(-1)
        let match = DateComponents(hour: components.hour, minute: components.minute, second: components.second)
        let first = calendar.nextDate(after: before, matching: match, matchingPolicy: .strict, repeatedTimePolicy: .first)
        let last = calendar.nextDate(after: before, matching: match, matchingPolicy: .strict, repeatedTimePolicy: .last)
        guard first == last else { throw AppError("这个时间在夏令时切换中出现两次，请改用明确的 UTC 时间。") }
        return result
    }

    /// Flexibly normalizes ISO-8601 offsets, space separators, slashes, missing seconds, and
    /// date-only strings into the strict format expected by `parse`, shifting DST gaps forward.
    public static func normalize(_ raw: String, targetTimeZone: String, allDay: Bool) -> (value: String, allDay: Bool, note: String?)? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !["null", "nil", "none"].contains(trimmed.lowercased()) else { return nil }
        let zoneID = TimeZone(identifier: targetTimeZone) != nil ? targetTimeZone : TimeZone.current.identifier

        // 1. ISO-8601 with explicit timezone suffix (Z, +08:00, -0500, etc.)
        if trimmed.range(of: #"(Z|[+-]\d{2}:?\d{2})$"#, options: .regularExpression) != nil {
            let iso = ISO8601DateFormatter()
            iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            var date = iso.date(from: trimmed)
            if date == nil {
                iso.formatOptions = [.withInternetDateTime]
                date = iso.date(from: trimmed)
            }
            if date == nil {
                let df = DateFormatter()
                df.locale = Locale(identifier: "en_US_POSIX")
                for fmt in ["yyyy-MM-dd'T'HH:mm:ssZ", "yyyy-MM-dd'T'HH:mmZ", "yyyy-MM-dd HH:mm:ssZ", "yyyy-MM-dd HH:mmZ"] {
                    df.dateFormat = fmt
                    if let parsed = df.date(from: trimmed) { date = parsed; break }
                }
            }
            if let date {
                let formatted = format(date, timeZone: zoneID, allDay: allDay)
                return (formatted, allDay, nil)
            }
        }

        // 2. Date-only: YYYY-MM-DD or YYYY/M/D
        if let match = trimmed.range(of: #"^(\d{4})[-/](\d{1,2})[-/](\d{1,2})$"#, options: .regularExpression) {
            let nums = String(trimmed[match]).split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
            guard nums.count == 3 else { return nil }
            let dayString = String(format: "%04d-%02d-%02d", nums[0], nums[1], nums[2])
            guard (try? parse(dayString, timeZone: zoneID, allDay: true)) != nil else { return nil }
            return (dayString, true, nil)
        }

        // 3. Date + Time: YYYY[-/]M[-/]D[T ]H:mm[:ss][.sss]
        let dateTimePattern = #"^(\d{4})[-/](\d{1,2})[-/](\d{1,2})[T\s](\d{1,2}):(\d{2})(?::(\d{2}))?(?:\.\d+)?$"#
        guard let regex = try? NSRegularExpression(pattern: dateTimePattern),
              let m = regex.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)),
              let yR = Range(m.range(at: 1), in: trimmed),
              let moR = Range(m.range(at: 2), in: trimmed),
              let dR = Range(m.range(at: 3), in: trimmed),
              let hR = Range(m.range(at: 4), in: trimmed),
              let miR = Range(m.range(at: 5), in: trimmed),
              let y = Int(trimmed[yR]), let mo = Int(trimmed[moR]), let d = Int(trimmed[dR]),
              let h = Int(trimmed[hR]), let mi = Int(trimmed[miR]) else {
            return nil
        }
        let s: Int
        if m.range(at: 6).location != NSNotFound, let sR = Range(m.range(at: 6), in: trimmed) {
            s = Int(trimmed[sR]) ?? 0
        } else {
            s = 0
        }
        guard (1...12).contains(mo), (1...31).contains(d), (0...23).contains(h), (0...59).contains(mi), (0...59).contains(s) else {
            return nil
        }
        let dayString = String(format: "%04d-%02d-%02d", y, mo, d)
        guard (try? parse(dayString, timeZone: zoneID, allDay: true)) != nil else { return nil }
        if allDay {
            return (dayString, true, nil)
        }
        let candidate = String(format: "%04d-%02d-%02dT%02d:%02d:%02d", y, mo, d, h, mi, s)
        if (try? parse(candidate, timeZone: zoneID, allDay: false)) != nil {
            return (candidate, false, nil)
        }
        // Calendar date and HMS are valid, so failure comes from a DST gap or repeated hour.
        guard let zone = TimeZone(identifier: zoneID) else { return nil }
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = zone
        var comps = DateComponents(timeZone: zone, year: y, month: mo, day: d, hour: h, minute: mi, second: s)
        var cursor: Date
        if let direct = calendar.date(from: comps) {
            cursor = direct
        } else {
            comps.hour = 12; comps.minute = 0; comps.second = 0
            guard let noon = calendar.date(from: comps) else { return nil }
            cursor = noon
        }
        for _ in 0..<6 {
            let text = format(cursor, timeZone: zoneID, allDay: false)
            if (try? parse(text, timeZone: zoneID, allDay: false)) != nil {
                return (text, false, "原时刻受夏令时切换影响，已顺延至有效时刻。")
            }
            cursor = cursor.addingTimeInterval(3600)
        }
        return nil
    }

    public static func format(_ date: Date, timeZone: String, allDay: Bool = false) -> String {
        let formatter = DateFormatter(); formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(identifier: timeZone) ?? .current
        formatter.dateFormat = allDay ? "yyyy-MM-dd" : "yyyy-MM-dd'T'HH:mm:ss"
        return formatter.string(from: date)
    }

    public static func interval(_ event: ExtractedEvent) throws -> DateInterval {
        guard let start = event.startLocal else { throw AppError("请补充开始时间。") }
        let startDate = try parse(start, timeZone: event.timeZone, allDay: event.allDay)
        // EventKit needs an end date; point reminders occupy one minute and are marked free.
        if event.isPointReminder { return DateInterval(start: startDate, duration: 60) }
        guard let end = event.endLocal else { throw AppError("请补充全天结束日期。") }
        let endDate = try parse(end, timeZone: event.timeZone, allDay: event.allDay)
        guard endDate > startDate else { throw AppError("结束时间必须晚于开始时间；全天结束日不包含在日程内。") }
        guard endDate.timeIntervalSince(startDate) <= 366 * 86400 else { throw AppError("单条日程不能超过一年。") }
        return DateInterval(start: startDate, end: endDate)
    }

    public static func allDayAlarm(start: Date, timeZone: String, minutes: Int) throws -> Date? {
        guard [540, -360, -1].contains(minutes) else { throw AppError("全天提醒设置无效。") }
        return try allDayAlarm(start: start, timeZone: timeZone, reminder: AllDayReminder(legacyMinutes: minutes))
    }
    public static func allDayAlarm(start: Date, timeZone: String, reminder: AllDayReminder) throws -> Date? {
        guard reminder.enabled else { return nil }
        guard let zone = TimeZone(identifier: timeZone), reminder.isValid else { throw AppError("全天提醒设置无效。") }
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = zone
        let day = calendar.date(byAdding: .day, value: -reminder.daysBefore, to: start)
        guard let day, let result = calendar.date(bySettingHour: reminder.hour, minute: reminder.minute, second: 0, of: day) else {
            throw AppError("无法计算全天提醒时间。")
        }
        // Reject a nonexistent clock time rather than silently moving a custom reminder through a DST gap.
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: result)
        guard parts.hour == reminder.hour, parts.minute == reminder.minute,
              calendar.isDate(result, inSameDayAs: day) else { throw AppError("所选全天提醒时刻在当天不存在，请调整提醒时间。"); }
        return result
    }
}

public enum DraftValidator {
    public static func canAddAutomatically(_ drafts: [Draft], questions: [String], now: Date = Date(), allowConflicts: Bool = true,
                                           allowOverwrite: Bool = true) -> Bool {
        // Changing or removing an existing event is never done unattended, however complete it looks.
        !drafts.isEmpty && drafts.allSatisfy {
            !$0.intent.touchesExistingEvent && $0.selected && $0.duplicateReason == nil && $0.event.timeConcern == nil
                && errors($0, now: now).isEmpty && (allowConflicts || $0.conflicts.isEmpty)
                && (allowOverwrite || $0.overwrites == nil)
                && ((try? Temporal.interval($0.event).end) ?? .distantPast) > now
        }
    }
    // Explicit UI confirmation acknowledges visible warnings, but never bypasses structural errors.
    public static func errorsAfterReview(_ draft: Draft, now: Date = Date(), requireCalendar: Bool = true) -> [String] {
        var confirmed = draft; confirmed.reviewed = true; confirmed.conflictAcknowledged = true
        return errors(confirmed, now: now, requireCalendar: requireCalendar)
    }
    public static func reviewNotes(_ draft: Draft, now: Date = Date()) -> [String] {
        var notes: [String] = []
        if let duplicateReason = draft.duplicateReason { notes.append(duplicateReason) }
        if let existing = draft.overwrites { notes.append(overwriteNote(existing)) }
        if let concern = draft.event.timeConcern { notes.append(concern) }
        // A locally resolved timeframe is a product default: visible for review, never a model assumption.
        if let timing = draft.event.timingNote, !timing.isEmpty { notes.append(timing) }
        notes += draft.event.assumptions
        for entry in draft.event.missing where !entry.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            notes.append("提示：\(entry)")
        }
        if let interval = try? Temporal.interval(draft.event) {
            if interval.start < now { notes.append("开始时间已过去。") }
            else if !draft.event.allDay, let minutes = lastAlarm(draft.event),
                    interval.start.addingTimeInterval(Double(-minutes * 60)) < now { notes.append("提醒时间已过去，可能无法按原计划提醒。") }
        }
        if !draft.conflicts.isEmpty {
            notes.append("时间冲突：\(draft.conflicts.joined(separator: "、"))")
        }
        return notes
    }
    public static func overwriteNote(_ existing: CalendarMatch) -> String {
        "日历里已有相同日程〈\(existing.title) · \(existing.when)〉，将直接覆盖它，不会新增重复日程。"
    }
    /// A change acts on an event that already exists, so it needs a chosen target rather than a calendar.
    private static func changeErrors(_ draft: Draft, now: Date) -> [String] {
        var errors: [String] = []
        guard let target = draft.target else {
            errors.append((draft.matches ?? []).isEmpty ? "没有找到对应的日程，请选择其他处理方式。" : "请选择要处理的那一条日程。")
            return errors
        }
        if let reason = target.blockedReason { errors.append(reason) }
        if draft.intent == .update {
            // A reschedule may keep the original time and change only the place.
            if draft.event.startLocal != nil {
                do { _ = try Temporal.interval(draft.event) } catch { errors.append(error.localizedDescription) }
            } else if draft.event.location.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                errors.append("没有可改的新时间或新地点。")
            }
            if let start = draft.event.startLocal, start == target.startLocal {
                errors.append("新时间与原日程相同，无需修改。")
            }
        }
        if !draft.event.missing.isEmpty { errors.append("待补充：" + draft.event.missing.joined(separator: "、")) }
        return errors
    }
    /// The alarm closest to the start is the last chance to be told; earlier ones may already be gone.
    private static func lastAlarm(_ event: ExtractedEvent) -> Int? {
        event.allReminderMinutes.filter { (0...10080).contains($0) }.min()
    }
    public static func errors(_ draft: Draft, now: Date = Date(), requireCalendar: Bool = true) -> [String] {
        var errors: [String] = []
        let event = draft.event
        if event.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || event.title.count > 200 { errors.append("标题不能为空且不能超过 200 字。") }
        if event.location.count > 1000 || event.notes.count > 10000 { errors.append("地点或备注太长。") }
        if draft.intent.touchesExistingEvent { return errors + changeErrors(draft, now: now) }
        if requireCalendar && draft.calendarID.isEmpty { errors.append("请选择目标日历。") }
        if event.allReminderMinutes.contains(where: { !(0...10080).contains($0) }) { errors.append("提醒应在开始前 0–10080 分钟之间。") }
        if (event.extraReminderMinutes ?? []).count > 4 || event.allReminderMinutes.count + (event.remindAtLocal == nil ? 0 : 1) > 5 {
            errors.append("一条日程最多设置 5 个提醒。")
        }
        errors += event.independentTimeErrors
        do {
            _ = try Temporal.interval(event)
            if let recurrence = event.recurrence {
                errors += recurrence.errors(start: event.startLocal, timeZone: event.timeZone)
            }
        } catch { errors.append(error.localizedDescription) }
        return errors
    }
}

public enum ExtractionDecoder {
    public static func decode(_ content: String, fallbackTimeZone: String = TimeZone.current.identifier, defaultReminder: Int? = 15) throws -> Extraction {
        let payload = extractJSONPayload(content)
        guard let data = payload.data(using: .utf8), data.count <= 512_000,
              let json = try? JSONSerialization.jsonObject(with: data) else {
            throw AppError("模型返回内容无法解析为日程，请重试或换个模型。")
        }

        let rawEvents: [[String: Any]]
        var questions: [String] = []

        if let array = json as? [Any] {
            rawEvents = array.compactMap { $0 as? [String: Any] }
        } else if let root = json as? [String: Any] {
            if let list = (root["events"] ?? root["items"] ?? root["schedules"] ?? root["calendar_events"] ?? root["data"]) as? [Any] {
                rawEvents = list.compactMap { $0 as? [String: Any] }
            } else if hasEventLikeKeys(root) {
                rawEvents = [root]
            } else {
                rawEvents = []
            }
            if rawEvents.isEmpty {
                questions = stringArray(root["questions"])
            }
        } else {
            throw AppError("模型返回内容无法解析为日程，请重试或换个模型。")
        }

        let meaningful = rawEvents.filter(hasEventLikeKeys)
        let truncated = meaningful.count > 20
        var events = meaningful.prefix(20).map { decodeEvent($0, fallbackTimeZone: fallbackTimeZone, defaultReminder: defaultReminder) }
        if truncated, !events.isEmpty {
            events[0].assumptions.append("原文包含超过 20 项，仅保留前 20 项。")
        }
        return Extraction(events: events, questions: events.isEmpty ? Array(questions.prefix(5)) : [])
    }

    private static func hasEventLikeKeys(_ dict: [String: Any]) -> Bool {
        let keys = ["title", "summary", "name", "subject", "targetTitle", "target_title",
                    "source", "excerpt", "quote", "startLocal", "start", "startTime", "start_local", "start_time",
                    "deadlineLocal", "plannedLocal", "remindAtLocal", "deadline_local", "planned_local", "remind_at_local"]
        return keys.contains { stringValue(dict, keys: [$0]) != nil }
            || normalizeDueDay(stringValue(dict, keys: ["dueDay", "due_day"])) != nil
            || normalizeDayPart(stringValue(dict, keys: ["dayPart", "day_part"])) != nil
            || LunarDate(stringValue(dict, keys: ["lunarDate", "lunar_date"])) != nil
    }

    static func extractJSONPayload(_ content: String) -> String {
        var text = content.trimmingCharacters(in: .whitespacesAndNewlines)
        // 1. Strip closed <think>...</think> blocks.
        if let thinkRegex = try? NSRegularExpression(pattern: #"(?is)<think\b[^>]*>.*?</think>"#) {
            text = thinkRegex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // Handle an unclosed <think> followed by JSON.
        if let range = text.range(of: "<think", options: .caseInsensitive) {
            let afterThink = text[range.upperBound...]
            if let startIdx = afterThink.firstIndex(where: { $0 == "{" || $0 == "[" }) {
                text = String(afterThink[startIdx...]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        // 2. Extract content inside markdown code fences if present.
        if let fenceRegex = try? NSRegularExpression(pattern: #"```(?:[a-zA-Z0-9_-]+)?[ \t]*\r?\n([\s\S]*?)```"#),
           let match = fenceRegex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
           let innerRange = Range(match.range(at: 1), in: text) {
            let inner = String(text[innerRange]).trimmingCharacters(in: .whitespacesAndNewlines)
            if inner.hasPrefix("{") || inner.hasPrefix("[") {
                return inner
            }
        }
        if text.hasPrefix("```"), text.hasSuffix("```"), text.count >= 6 {
            let stripped = String(text.dropFirst(3).dropLast(3)).trimmingCharacters(in: .whitespacesAndNewlines)
            if stripped.hasPrefix("{") || stripped.hasPrefix("[") {
                return stripped
            }
        }
        if text.hasPrefix("{") || text.hasPrefix("[") {
            if let balanced = scanBalancedJSON(in: text) { return balanced }
            return text
        }
        // 3. Scan for the first balanced JSON object or array surrounded by prose.
        return scanBalancedJSON(in: text) ?? text
    }

    private static func scanBalancedJSON(in text: String) -> String? {
        guard let start = text.firstIndex(where: { $0 == "{" || $0 == "[" }) else { return nil }
        let openChar = text[start]
        let closeChar: Character = openChar == "{" ? "}" : "]"
        var depth = 0
        var inString = false
        var escaped = false
        var index = start
        while index < text.endIndex {
            let ch = text[index]
            if inString {
                if escaped { escaped = false }
                else if ch == "\\" { escaped = true }
                else if ch == "\"" { inString = false }
            } else {
                if ch == "\"" { inString = true }
                else if ch == openChar { depth += 1 }
                else if ch == closeChar {
                    depth -= 1
                    if depth == 0 {
                        return String(text[start...index])
                    }
                }
            }
            index = text.index(after: index)
        }
        return String(text[start...])
    }

    private static func decodeEvent(_ dict: [String: Any], fallbackTimeZone: String, defaultReminder: Int?) -> ExtractedEvent {
        let validZone = TimeZone(identifier: fallbackTimeZone) != nil ? fallbackTimeZone : TimeZone.current.identifier
        let rawZone = stringValue(dict, keys: ["timeZone", "timezone", "tz"])
        let timeZone = (rawZone.flatMap { TimeZone(identifier: $0) != nil ? $0 : nil }) ?? validZone

        let source = String((stringValue(dict, keys: ["source", "excerpt", "quote"]) ?? "").prefix(4000))
        var title = String((stringValue(dict, keys: ["title", "summary", "name", "subject"]) ?? "").prefix(200))
        if title.isEmpty {
            let fallback = source.trimmingCharacters(in: .whitespacesAndNewlines)
            title = fallback.isEmpty ? "日程提醒" : String(fallback.prefix(24))
        }

        let rawStart = stringValue(dict, keys: ["startLocal", "start", "startTime", "start_local", "start_time"])
        let deadline = stringValue(dict, keys: ["deadlineLocal", "deadline_local", "dueLocal"])
        let planned = stringValue(dict, keys: ["plannedLocal", "planned_local", "planLocal"])
        let alarm = stringValue(dict, keys: ["remindAtLocal", "remind_at_local", "alarmLocal"])
        let isDeadline = deadline != nil || (boolValue(dict, keys: ["isDeadline", "is_deadline", "deadline"]) ?? false)
        let startLocal = deadline ?? rawStart ?? (isDeadline ? nil : planned)
        let endLocal = stringValue(dict, keys: ["endLocal", "end", "endTime", "end_local", "end_time"])
        let allDay = boolValue(dict, keys: ["allDay", "all_day", "isAllDay", "is_all_day"]) ?? false
        let location = String((stringValue(dict, keys: ["location", "place", "address"]) ?? "").prefix(1000))
        let notes = String((stringValue(dict, keys: ["notes", "note", "description", "detail"]) ?? "").prefix(10000))

        let reminderKeyPresent = ["reminderMinutes", "reminder_minutes", "reminder"].contains { dict[$0] != nil }
        let reminderMinutes: Int?
        if !reminderKeyPresent {
            reminderMinutes = defaultReminder.flatMap { $0 < 0 ? nil : min(10080, $0) }
        } else if let rawReminder = intValue(dict, keys: ["reminderMinutes", "reminder_minutes", "reminder"]) {
            reminderMinutes = rawReminder < 0 ? nil : min(10080, rawReminder)
        } else {
            reminderMinutes = nil
        }

        let extraRaw = intArrayValue(dict, keys: ["extraReminderMinutes", "extra_reminder_minutes"])
        let extra = Array(Set(extraRaw.filter { $0 >= 0 }.map { min(10080, $0) })).sorted().prefix(4).map { $0 }

        let kind = normalizeKind(stringValue(dict, keys: ["kind", "type", "category"]))
        let action = normalizeAction(stringValue(dict, keys: ["action", "intent", "op"]))
        let dueDay = normalizeDueDay(stringValue(dict, keys: ["dueDay", "due_day"]))
        let dayPart = normalizeDayPart(stringValue(dict, keys: ["dayPart", "day_part"]))
        let rawLunar = stringValue(dict, keys: ["lunarDate", "lunar_date"])
        let lunarDate = LunarDate(rawLunar) != nil ? rawLunar : nil
        let repeatRule = normalizeRepeatRule(stringValue(dict, keys: ["repeatRule", "repeat_rule"]))
        let repeatDays = normalizeRepeatDays(dict["repeatDays"] ?? dict["repeat_days"])
        let repeatUntil = stringValue(dict, keys: ["repeatUntil", "repeat_until"])
        let rawRepeatCount = intValue(dict, keys: ["repeatCount", "repeat_count"])
        let repeatCount = rawRepeatCount.flatMap { $0 < 2 ? nil : min(500, $0) }

        var targetTitle = stringValue(dict, keys: ["targetTitle", "target_title"])
        let targetStartLocal = stringValue(dict, keys: ["targetStartLocal", "target_start_local"])

        let missing = Array(stringArray(dict["missing"]).prefix(20).map { String($0.prefix(1000)) })
        let assumptions = Array(stringArray(dict["assumptions"]).prefix(20).map { String($0.prefix(1000)) })

        var event = ExtractedEvent(
            title: title,
            startLocal: startLocal,
            endLocal: endLocal,
            timeZone: timeZone,
            allDay: allDay,
            location: location,
            notes: notes,
            reminderMinutes: reminderMinutes,
            missing: missing,
            assumptions: assumptions,
            source: source,
            extraReminderMinutes: extra.isEmpty ? [] : extra,
            kind: isDeadline ? "task" : kind,
            dueDay: dueDay,
            dayPart: dayPart,
            lunarDate: lunarDate,
            isDeadline: isDeadline,
            repeatRule: repeatRule,
            repeatDays: repeatDays,
            repeatUntil: repeatUntil,
            repeatCount: repeatCount,
            action: action,
            targetTitle: targetTitle,
            targetStartLocal: targetStartLocal,
            timingNote: nil
        )
        if event.intent == .add {
            if isDeadline {
                event.plannedLocal = planned ?? (deadline != nil && rawStart != deadline ? rawStart : nil)
            }
            if !reminderKeyPresent || reminderMinutes != nil { event.remindAtLocal = alarm }
            if event.remindAtLocal != nil && !reminderKeyPresent { event.reminderMinutes = nil }
            if !isDeadline, event.startLocal == nil && dueDay == nil && dayPart == nil && lunarDate == nil {
                event.startLocal = event.remindAtLocal
            }
        }
        event.explicitReminder = reminderKeyPresent || !extra.isEmpty || event.remindAtLocal != nil
        if reminderKeyPresent && reminderMinutes == nil { event.extraReminderMinutes = [] }
        if !reminderKeyPresent, let first = extra.first {
            event.reminderMinutes = first
            event.extraReminderMinutes = Array(extra.dropFirst())
        }
        if event.intent.touchesExistingEvent, (event.targetTitle ?? "").trimmingCharacters(in: .whitespaces).isEmpty {
            targetTitle = event.title
            event.targetTitle = targetTitle
        }
        return event
    }

    private static func stringValue(_ dict: [String: Any], keys: [String]) -> String? {
        for key in keys {
            guard let raw = dict[key], !(raw is NSNull) else { continue }
            if let s = raw as? String {
                let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty || ["null", "nil"].contains(trimmed.lowercased()) { return nil }
                return trimmed
            }
            if let num = raw as? NSNumber {
                return num.stringValue
            }
        }
        return nil
    }

    private static func intValue(_ dict: [String: Any], keys: [String]) -> Int? {
        for key in keys {
            guard let raw = dict[key], !(raw is NSNull) else { continue }
            if let intVal = raw as? Int { return intVal }
            if let doubleVal = raw as? Double { return Int(exactly: doubleVal.rounded(.towardZero)) }
            if let num = raw as? NSNumber { return num.intValue }
            if let s = raw as? String {
                let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty || ["null", "nil"].contains(trimmed.lowercased()) { return nil }
                if let parsed = Int(trimmed) { return parsed }
                if let parsedDouble = Double(trimmed) { return Int(exactly: parsedDouble.rounded(.towardZero)) }
            }
        }
        return nil
    }

    private static func boolValue(_ dict: [String: Any], keys: [String]) -> Bool? {
        for key in keys {
            guard let raw = dict[key], !(raw is NSNull) else { continue }
            if let b = raw as? Bool { return b }
            if let n = raw as? NSNumber { return n.boolValue }
            if let s = raw as? String {
                switch s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
                case "true", "1", "yes": return true
                case "false", "0", "no": return false
                default: continue
                }
            }
        }
        return nil
    }

    private static func stringArray(_ raw: Any?) -> [String] {
        guard let raw, !(raw is NSNull) else { return [] }
        if let arr = raw as? [Any] {
            return arr.compactMap { item -> String? in
                guard let s = item as? String else { return nil }
                let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty || ["null", "nil"].contains(trimmed.lowercased()) ? nil : trimmed
            }
        }
        if let s = raw as? String {
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || ["null", "nil"].contains(trimmed.lowercased()) { return [] }
            return [trimmed]
        }
        return []
    }

    private static func intArrayValue(_ dict: [String: Any], keys: [String]) -> [Int] {
        for key in keys {
            guard let raw = dict[key], !(raw is NSNull) else { continue }
            if let arr = raw as? [Any] {
                return arr.compactMap { item in
                    if let i = item as? Int { return i }
                    if let n = item as? NSNumber { return n.intValue }
                    if let s = item as? String { return Int(s.trimmingCharacters(in: .whitespacesAndNewlines)) }
                    return nil
                }
            }
            if let i = raw as? Int { return [i] }
            if let s = raw as? String, let i = Int(s.trimmingCharacters(in: .whitespacesAndNewlines)) { return [i] }
        }
        return []
    }

    private static func normalizeAction(_ raw: String?) -> String? {
        guard let value = raw?.lowercased() else { return nil }
        switch value {
        case "add", "create", "new", "insert": return "add"
        case "update", "reschedule", "modify", "move", "change", "edit": return "update"
        case "cancel", "delete", "remove": return "cancel"
        default: return nil
        }
    }

    private static func normalizeKind(_ raw: String?) -> String? {
        guard let value = raw?.lowercased() else { return nil }
        switch value {
        case "task", "todo", "to-do", "reminder": return "task"
        case "event", "meeting", "appointment", "calendar": return "event"
        default: return nil
        }
    }

    private static func normalizeDueDay(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let key = raw.lowercased().replacingOccurrences(of: "-", with: "_").replacingOccurrences(of: " ", with: "_")
        if let chinese = DueDay.allCases.first(where: { $0.label == key }) { return chinese.rawValue }
        let mapped: String
        switch key {
        case "monday": mapped = "mon"
        case "tuesday": mapped = "tue"
        case "wednesday": mapped = "wed"
        case "thursday": mapped = "thu"
        case "friday": mapped = "fri"
        case "saturday": mapped = "sat"
        case "sunday": mapped = "sun"
        case "thisweek": mapped = "this_week"
        case "nextweek": mapped = "next_week"
        case "monthend", "end_of_month": mapped = "month_end"
        case "dayafter", "the_day_after_tomorrow": mapped = "day_after"
        case "urgent", "immediately", "now", "soon": mapped = "asap"
        default: mapped = key
        }
        return DueDay(rawValue: mapped)?.rawValue
    }

    private static func normalizeDayPart(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let key = raw.lowercased().replacingOccurrences(of: "-", with: "_").replacingOccurrences(of: " ", with: "_")
        if let chinese = DayPart.allCases.first(where: { $0.label == key }) { return chinese.rawValue }
        let mapped: String
        switch key {
        case "earlymorning", "dawn": mapped = "early_morning"
        case "night", "tonight": mapped = "evening"
        case "midday": mapped = "noon"
        default: mapped = key
        }
        return DayPart(rawValue: mapped)?.rawValue
    }

    private static func normalizeRepeatRule(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let key = raw.lowercased().replacingOccurrences(of: "-", with: "_").replacingOccurrences(of: " ", with: "_")
        let mapped: String
        switch key {
        case "every_day": mapped = "daily"
        case "weekday", "workday", "workdays": mapped = "weekdays"
        case "every_week": mapped = "weekly"
        case "fortnightly", "every_two_weeks", "bi_weekly": mapped = "biweekly"
        case "every_month": mapped = "monthly"
        case "every_year": mapped = "yearly"
        default: mapped = key
        }
        return Recurrence.Rule(rawValue: mapped)?.rawValue
    }

    private static func normalizeRepeatDays(_ raw: Any?) -> [Int] {
        guard let arr = raw as? [Any] else { return [] }
        let dayMap: [String: Int] = [
            "1": 1, "mon": 1, "monday": 1, "周一": 1, "星期一": 1,
            "2": 2, "tue": 2, "tuesday": 2, "周二": 2, "星期二": 2,
            "3": 3, "wed": 3, "wednesday": 3, "周三": 3, "星期三": 3,
            "4": 4, "thu": 4, "thursday": 4, "周四": 4, "星期四": 4,
            "5": 5, "fri": 5, "friday": 5, "周五": 5, "星期五": 5,
            "6": 6, "sat": 6, "saturday": 6, "周六": 6, "星期六": 6,
            "7": 7, "sun": 7, "sunday": 7, "周日": 7, "星期日": 7, "周天": 7
        ]
        var days: [Int] = []
        for item in arr {
            if let n = item as? Int, (1...7).contains(n) { days.append(n) }
            else if let num = item as? NSNumber, (1...7).contains(num.intValue) { days.append(num.intValue) }
            else if let s = item as? String, let mapped = dayMap[s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()] {
                days.append(mapped)
            }
        }
        return Array(Set(days)).sorted()
    }
}

public enum Endpoint {
    public static func url(base: String, resource: String = "chat/completions") throws -> URL {
        let trimmed = base.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var components = URLComponents(string: trimmed), components.scheme == "https", let host = components.host,
              !host.isEmpty, components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil else { throw AppError("请填写 HTTPS 地址；地址不能包含密钥、查询参数或片段。") }
        var path = components.path
        while path.hasSuffix("/") { path.removeLast() }
        guard !path.hasSuffix("/responses"), !path.hasSuffix("/messages") else { throw AppError("目前支持 Chat Completions 协议，请填写对应的 Base URL。") }
        if path.hasSuffix("/chat/completions") { path.removeLast("/chat/completions".count) }
        components.path = path + "/" + resource
        guard let url = components.url else { throw AppError("连接地址无效。") }
        return url
    }
}
