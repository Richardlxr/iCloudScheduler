import Foundation

/// Last-resort understanding for one short, actionable text. Uncertain or multi-item
/// inputs stay available for review. Attachments are never reduced to the typed caption.
public enum LocalCapture {
    /// Resolve only facts that a single, strictly matched source phrase establishes.
    /// Keep useful model metadata and any valid duration when correcting an invented start.
    static func grounded(_ items: [ExtractedEvent], source: String?, now: Date, fallbackTimeZone: String,
                         defaultReminder: Int?, preferences: TimePreferences) -> [ExtractedEvent] {
        guard (1...2).contains(items.count), let source, !source.isEmpty,
              items.allSatisfy({ $0.intent == .add && $0.recurrence == nil && $0.lunarDate == nil }),
              let evidence = recover(source, now: now, timeZone: items.first?.timeZone ?? fallbackTimeZone,
                                     defaultReminder: defaultReminder ?? -1, preferences: preferences) else { return items }
        var candidate = items[0]
        if items.count == 2 {
            // A provider may split "submit X by Friday, remind me to write it" into two tasks.
            // Require both rows to name the exact same object, a single cutoff and no second action.
            guard evidence.isDeadline == true, evidence.plannedLocal != nil, evidence.remindAtLocal != nil,
                  let subject = LocalClock.captures(#"^(?:提交|上交|交|完成)(.{2,20})$"#, in: evidence.title)?[1],
                  items.allSatisfy({ $0.title.contains(subject) && $0.endLocal == nil && $0.timeZone == evidence.timeZone }),
                  let main = items.firstIndex(where: { $0.isDeadline == true || $0.title.contains("交") }),
                  items[1-main].title.range(of: #"写|准备|整理|检查|提醒"#, options: .regularExpression) != nil else { return items }
            candidate = items[main]
            let sibling = items[1-main]
            if !sibling.notes.isEmpty && !candidate.notes.contains(sibling.notes) {
                candidate.notes = [candidate.notes, sibling.notes].filter { !$0.isEmpty }.joined(separator: "\n")
            }
            if candidate.location.isEmpty { candidate.location = sibling.location }
            candidate.source = source
        }
        if candidate.title == "日程提醒" || evidence.title == "日程提醒" { candidate.title = evidence.title }
        if candidate.kind == nil { candidate.kind = evidence.kind }
        if evidence.kind == "event", evidence.title != "日程提醒", candidate.isDeadline != true,
           source.range(of: #"待办|任务|清单|有空|抽空|找时间|挂号|预约"#, options: .regularExpression) == nil {
            candidate.kind = "event"
            // An unambiguous local appointment can supply a missing alarm clause,
            // or identify a provider echo of the ordinary default lead.
            if let alarm = evidence.remindAtLocal {
                candidate.remindAtLocal = alarm
                candidate.reminderMinutes = nil
                candidate.extraReminderMinutes = []
                candidate.explicitReminder = true
            } else if let rule = evidence.dayPartReminder, candidate.reminderMinutes == rule.fallbackMinutes,
                      candidate.remindAtLocal == nil, (candidate.extraReminderMinutes ?? []).isEmpty,
                      source.range(of: #"提醒|通知|提前|闹钟|准时|到点|分钟|小时"#, options: .regularExpression) == nil {
                candidate.explicitReminder = false
            }
        }
        if evidence.isDeadline == true {
            candidate.kind = "task"; candidate.isDeadline = true
            candidate.startLocal = evidence.startLocal; candidate.endLocal = nil; candidate.allDay = false
            if let plan = evidence.plannedLocal { candidate.plannedLocal = plan }
            if let alarm = evidence.remindAtLocal {
                candidate.remindAtLocal = alarm
                candidate.reminderMinutes = evidence.reminderMinutes
                candidate.extraReminderMinutes = evidence.extraReminderMinutes
                candidate.explicitReminder = true
            }
        } else if candidate.isDeadline != true, let start = evidence.startLocal, candidate.startLocal != start,
                  LocalClock.captures(LocalClock.dayPattern + "|" + LocalClock.clockPattern + "|" + LocalClock.partPattern, in: source) != nil {
            let clockWritten = LocalClock.captures(LocalClock.clockPattern, in: source) != nil
            if !candidate.allDay || clockWritten || evidence.inferredSlot != nil {
                if !candidate.allDay, candidate.endLocal != nil, let old = try? Temporal.interval(candidate),
                   let new = try? Temporal.parse(start, timeZone: candidate.timeZone, allDay: false) {
                    candidate.endLocal = Temporal.format(new.addingTimeInterval(old.duration), timeZone: candidate.timeZone)
                } else if candidate.allDay {
                    candidate.endLocal = nil
                }
                candidate.allDay = false
                candidate.startLocal = start
                candidate.timingNote = "已按原文校正时间。"
            }
        }
        return [candidate]
    }

    public static func recover(_ input: String, now: Date, timeZone: String, defaultReminder: Int,
                               preferences: TimePreferences = .init()) -> ExtractedEvent? {
        let raw = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty, raw.count <= 100, !raw.contains("\n"),
              raw.range(of: #"[?？；;、]|每|或者|还是|可能|如果|暂时|也许|再说|待定|不去|不开|取消|改[成为到在期]|挪到|推迟|提前到|不要去|别去|原定|有空再|分别|https?://|上周|昨天|昨日|农历|阴历|全天|整天|小记|仅记录|只记"#, options: .regularExpression) == nil,
              let zone = TimeZone(identifier: timeZone) else { return nil }
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = zone
        let compact = raw.filter { !$0.isWhitespace }
        let moment = LocalClock.expression
        let isDeadline = LocalClock.captures(moment + "(?:之前|以前|前|截止)", in: compact) != nil
        // Keep the full clause for the deadline parser, including "明晚提醒我" without a verb.
        let alarm = isDeadline ? nil : LocalClock.separatingAlarm(compact)
        let text = alarm?.appointment ?? compact
        let dateOrTime = "(?:" + moment + "|" + LocalClock.timeOfDay + ")"
        let lead = LocalClock.leadPattern
        let relativeAlarm = "(?:" + lead + "|" + LocalClock.onTimePattern + #"|(?:不要|不用|无需|不需要|不必|别|不)(?:再)?(?:提前)?(?:提醒|通知))(?:我)?"#
        let optionalAlarm = "(?:[,，。]?" + relativeAlarm + ")?"
        let plan = "(?:[,，。]?" + moment + "(?:记得)?提醒我(?:写|做|准备|开始|整理|检查|提交|交)?)?"
        let template = "^(?:请|帮我|记得|记一下|提醒我|记住)*(" + dateOrTime + ")?"
            + "(?:之前|以前|前|截止)?(?:记得|提醒我|要)?([^,，。!！]*)" + (isDeadline ? plan : "") + optionalAlarm + "[。!！]?$"
        guard let found = LocalClock.captures(template, in: text) else { return nil }
        let phrase = found[1]
        var title = found[2]
        // The title capture can include a trailing alarm when there is no punctuation.
        title = title.replacingOccurrences(of: relativeAlarm + "$", with: "", options: .regularExpression)
        guard title.count <= 40, title.range(of: #"或|然后|以及|提醒|不|没|别|无需|取消|通知|再去|已经|结束|之后|以后|改|还要|还有|并且|顺便|之前|开会前|会前|会上|到了|完成了|提交了|报名了|能否|是否|是不是|据说|吗|[～~]"#, options: .regularExpression) == nil,
              LocalClock.captures(dateOrTime, in: title) == nil,
              title.range(of: #"[0-9]+[:：]|[0-9一二两三四五六七八九十]+[分秒时点]|[0-9]+月|周末|月末|月底|本周|下周"#, options: .regularExpression) == nil else { return nil }
        if isDeadline, let reordered = LocalClock.captures(#"^把(.{1,16})交了$"#, in: title) {
            title = "交" + reordered[1]
        }
        let task = title.range(of: #"^(?:记得|把|请|帮我)?(?:买|提交|上交|交|缴|还书|还款|还钱|取快递|拿快递|取件|办理|报名|完成|回复|联系|检查|发送|填表|整理|打印|带上|给.+打电话)"#, options: .regularExpression) != nil
        let appointment = title.range(of: #"开会|例会|班会|组会|会议|上课|面试|考试|医院|看医生|复诊|聚餐|吃饭|午饭|晚饭|午餐|晚餐|接人|出发|健身|跑步|答辩|讲座|开题|见面|打球|理发|剪头发|体检"#, options: .regularExpression) != nil
        let clockOnly = title.isEmpty && !phrase.isEmpty && LocalClock.captures(LocalClock.clockPattern, in: phrase) != nil
        guard (task || appointment || clockOnly), !phrase.isEmpty || (task && text.hasPrefix("记得")),
              !isDeadline || task, !text.contains("或") else { return nil }
        if alarm != nil && (!appointment || task || LocalClock.captures(relativeAlarm, in: text) != nil) { return nil }
        // A date-only deadline needs the exclusive/inclusive qualifier preserved.
        var stamp = phrase
        if isDeadline, let cutoff = LocalClock.captures(moment + "(?:之前|以前|前|截止)", in: text)?.first { stamp = cutoff }
        let explicitClock = LocalClock.captures(LocalClock.clockPattern, in: phrase) != nil
        var event = ExtractedEvent(title: title.isEmpty ? "日程提醒" : title, startLocal: stamp.isEmpty ? nil : stamp,
                                   timeZone: timeZone, reminderMinutes: defaultReminder < 0 ? nil : defaultReminder,
                                   source: raw, kind: task ? "task" : "event",
                                   dueDay: stamp.isEmpty ? "asap" : nil, isDeadline: isDeadline,
                                   timingNote: "已按原文在本机整理。")
        event.explicitReminder = false
        if !stamp.isEmpty {
            guard let parsed = LocalClock.parse(stamp, now: now, calendar: calendar, preferences: preferences, deadline: isDeadline,
                                                inferAfternoon: appointment, scene: event) else { return nil }
            if !explicitClock && parsed.slot == nil && !isDeadline {
                event.startLocal = String(parsed.value.prefix(10))
            }
        }
        if clockOnly && defaultReminder >= 0 { event.reminderMinutes = 0 }
        if let alarm {
            event.remindAtLocal = alarm.alert
            event.reminderMinutes = nil
            event.explicitReminder = true
        }
        let resolved = TimingResolver.apply(to: event, now: now, fallbackTimeZone: timeZone, preferences: preferences)
        guard resolved.intent == .add, resolved.startLocal != nil else { return nil }
        return resolved
    }
}
