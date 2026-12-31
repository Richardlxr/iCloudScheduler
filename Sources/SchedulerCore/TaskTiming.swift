import Foundation

extension ExtractedEvent {
    /// A task's projected anchor is its due date. A separate plan or an absolute
    /// alarm must not drift with that date when the user edits it.
    public var independentTimeErrors: [String] {
        guard plannedLocal != nil || remindAtLocal != nil else { return [] }
        var errors: [String] = []
        let anchor = try? Temporal.interval(self).start
        if let plannedLocal {
            if let date = try? Temporal.parse(plannedLocal, timeZone: timeZone, allDay: false) {
                if let anchor, isDeadline == true, !allDay, date > anchor { errors.append("计划时间晚于截止时间，请核对日期。") }
            } else { errors.append("请核对计划时间。") }
        }
        if let remindAtLocal {
            if let date = try? Temporal.parse(remindAtLocal, timeZone: timeZone, allDay: false) {
                if let anchor, isDeadline == true, !allDay, date > anchor { errors.append("提醒在截止之后，请核对提醒时间。") }
            } else { errors.append("请核对提醒时间。") }
        }
        if recurrence != nil { errors.append("重复安排请用相对提醒，不要为整组指定同一个计划或提醒日期。") }
        return errors
    }

    public var plannedSummary: String? {
        plannedLocal.map { "计划 " + Self.shortTime($0) }
    }
    public static func shortTime(_ text: String) -> String {
        String(text.prefix(16)).replacingOccurrences(of: "T", with: " ")
    }
    public var reminderSummary: String {
        if explicitReminder != true, !allDay, let minute = dayPartReminder?.scheduledMinute {
            return "当天 \(TimePreferences.clock(minute)) 提醒"
        }
        var parts: [String] = []
        if let remindAtLocal { parts.append(Self.shortTime(remindAtLocal)) }
        if allDay && reminderMinutes != nil && explicitReminder != true {
            parts.append("按全天设置")
        } else {
            for minutes in allReminderMinutes.sorted(by: >) {
                switch minutes {
                case 0: parts.append(isDeadline == true ? "截止时" : "开始时")
                case _ where minutes % 1440 == 0: parts.append("提前 \(minutes / 1440) 天")
                case _ where minutes % 60 == 0: parts.append("提前 \(minutes / 60) 小时")
                default: parts.append("提前 \(minutes) 分钟")
                }
            }
        }
        return parts.isEmpty ? "不提醒" : parts.joined(separator: "、") + "提醒"
    }

    /// Only the portion explicitly describing a time is parsed, never an arbitrary
    /// instruction from a document. Supported phrases are deliberately conservative.
    mutating func applyWrittenIntent(_ raw: String, now: Date, calendar: Calendar, preferences: TimePreferences) {
        guard intent == .add, raw.count <= 240, !raw.contains("\n"), !raw.contains("；") else { return }
        let text = raw.filter { !$0.isWhitespace }
        let negative = #"(?:不要|不用|无需|别|不需要|不必|取消)(?:再)?(?:给我)?(?:发)?(?:提醒|通知)|不提醒"#
        let noLead = #"(?:不要|不用|无需|别|不需要|不必|取消|不)(?:再)?提前(?:给我)?(?:提醒|通知)"#
        let silent = text.range(of: negative, options: .regularExpression) != nil
        let noAdvance = text.range(of: noLead, options: .regularExpression) != nil
        let actionText = text.replacingOccurrences(of: negative, with: "", options: .regularExpression)
            .replacingOccurrences(of: noLead, with: "", options: .regularExpression)
        if actionText.range(of: #"没有(?:会议|组会|安排|课)|不打算|不参加|无需参加|不需要参加|不开会|不必去|别去|不安排|不要添加|先别记|待定|可能要|[？?]|(?:今天|明天|后天|周.|下午|早上|晚上|点).{0,6}或(?:者)?(?:今天|明天|后天|周.|下午|早上|晚上|[一二两三四五六七八九十0-9]+点)"#, options: .regularExpression) != nil {
            timeConcern = "原文中有否定或尚未确定的安排，请核对是否需要添加。"
        }
        if actionText.range(of: #"改到|改成|改在|挪到|延期|推迟|改期|提前到|取消|不开了|不去了"#, options: .regularExpression) != nil {
            // An add-only reply cannot safely carry out a change. A positive match still requires confirmation.
            if let verb = LocalClock.captures(#"取消|不开了|不去了|改到|改在|挪到|推迟到|提前到"#, in: actionText)?.first,
               let range = actionText.range(of: verb),
               !["不取消", "别取消", "不要取消", "取消不了"].contains(where: actionText.contains) {
                let cancel = ["取消", "不开了", "不去了"].contains(verb)
                action = cancel ? "cancel" : "update"
                targetTitle = targetTitle ?? title
                let old = cancel ? actionText : String(actionText[..<range.lowerBound])
                if let day = LocalClock.captures(LocalClock.dayPattern, in: old)?.first,
                   let stamp = LocalClock.parse(day, now: now, calendar: calendar, preferences: preferences) {
                    targetStartLocal = String(stamp.value.prefix(10))
                }
                if cancel {
                    startLocal = nil; endLocal = nil; dayPart = nil; dueDay = nil
                } else if let new = LocalClock.captures(LocalClock.expression, in: String(actionText[range.upperBound...]))?.first,
                          let stamp = LocalClock.parse(new, now: now, calendar: calendar, preferences: preferences),
                          LocalClock.captures(LocalClock.clockPattern, in: new) != nil || stamp.slot != nil {
                    startLocal = stamp.value; endLocal = nil; allDay = false
                }
            } else {
                timeConcern = "原文可能要修改已有安排，请核对后再决定是否新增。"
            }
            return
        }
        if (silent || noAdvance) && !text.contains("改为") && !text.contains("改成") {
            reminderMinutes = noAdvance && !silent && reminderMinutes != nil ? 0 : nil
            extraReminderMinutes = []; remindAtLocal = nil; explicitReminder = true
        } else if LocalClock.captures(LocalClock.onTimePattern, in: text) != nil {
            reminderMinutes = 0; explicitReminder = true
            if !text.contains("提前") && !text.contains("再") && !text.contains("另外") {
                extraReminderMinutes = []; remindAtLocal = nil
            }
        } else if let lead = LocalClock.captures(LocalClock.leadPattern, in: text),
                  text.components(separatedBy: "提前").count == 2, !text.contains("不要"), !text.contains("不用"), !text.contains("不提前") {
            if let amount = LocalClock.offsetMinutes(lead) {
                reminderMinutes = amount; explicitReminder = true
                if text.components(separatedBy: "提醒").count == 2,
                   !["再", "还有", "和", "、", "次", "另外"].contains(where: text.contains) {
                    extraReminderMinutes = []
                    remindAtLocal = nil
                }
            }
        }

        // "At nine, remind me to ..." refers to the notification itself: a default
        // lead would fire it early, even though the user supplied an exact time.
        if !silent, !noAdvance, !text.contains("提前"), !text.contains("截止"), !text.contains("之前"),
           let phrase = LocalClock.appointmentPhrase(text),
           text.contains(phrase + "提醒我") || text.contains(phrase + "通知我") ||
           (text.contains("提醒我" + phrase) || text.contains("通知我" + phrase)) &&
              (isTask || reminderMinutes == nil || LocalClock.captures(LocalClock.clockPattern, in: phrase) != nil) {
            reminderMinutes = 0
            extraReminderMinutes = []
            remindAtLocal = nil
            explicitReminder = true
        }

        restoreScheduleHints(text, now: now, calendar: calendar, preferences: preferences)

        // Prevent a reminder phrase from becoming the due date of the task.
        let moment = LocalClock.expression
        let deadlinePattern = "(" + moment + ")(之前|以前|前|截止)"
        if let cutoff = LocalClock.captures(deadlinePattern, in: text),
           !text.contains("提前" + cutoff[0]), !text.contains("改到"), !text.contains("取消"),
           text.range(of: #"提交|上交|交表|交材料|交报告|交作业|交论文|交了|缴费|完成|报名|截止|递交|交给|交到"#, options: .regularExpression) != nil {
            isDeadline = true
            kind = "task"
            startLocal = cutoff[0]
            dayPart = nil; dueDay = nil; allDay = false; endLocal = nil
            if let alert = LocalClock.captures("(" + moment + ")(?:记得)?提醒我(写|做|准备|开始|整理|检查|提交|交)?", in: text) {
                if !silent && !noAdvance {
                    remindAtLocal = alert[1]
                    if explicitReminder != true { reminderMinutes = nil; extraReminderMinutes = [] }
                    explicitReminder = true
                }
                if !alert[2].isEmpty && plannedLocal == nil { plannedLocal = alert[1] }
            }
        }
    }

    private mutating func restoreScheduleHints(_ text: String, now: Date, calendar: Calendar, preferences: TimePreferences) {
        guard !text.isEmpty, text.count <= 100, !allDay, lunarDate == nil, isDeadline != true else { return }
        let repeatCue = text.range(of: #"每|隔周|定期|重复|双周|单周|工作日|周一到周五"#, options: .regularExpression) != nil
        if repeatCue {
            if let weekly = LocalClock.captures(#"^每(?:个)?(?:星期|周|礼拜)([一二三四五六日天])(早上|上午|中午|下午|晚上)?(?:开会|例会|组会|开组会|上课)[。！!]?$"#, in: text),
               let named = weekly[1].first, let number = Array("一二三四五六日天").firstIndex(of: named) {
                let weekday = min(number, 6)
                let days: [DueDay] = [.mon, .tue, .wed, .thu, .fri, .sat, .sun]
                repeatRule = "weekly"; repeatDays = [weekday + 1]
                if endLocal == nil {
                    startLocal = nil
                    dueDay = days[weekday].rawValue
                    dayPart = DayPart.allCases.first(where: { $0.label == weekly[2] })?.rawValue
                }
                kind = "event"
            } else if recurrence == nil && text.range(of: #"每(?:周|星期|天|月|年|个工作日|隔)"#, options: .regularExpression) != nil {
                timeConcern = "原文提到重复，但没有得到完整规则。请核对重复设置。"
            }
        } else if recurrence != nil && LocalClock.captures(LocalClock.dayPattern, in: text) != nil {
            timeConcern = "原文只提到一次安排，模型返回了重复日程，请核对。"
        }
        guard recurrence == nil, startLocal == nil, endLocal == nil,
              text.range(of: #"有空|抽空|回头|空了|找时间|记得买"#, options: .regularExpression) != nil else { return }
        kind = "task"
        if LocalClock.captures(LocalClock.dayPattern + "|" + LocalClock.clockPattern, in: text) != nil { return }
        if text.contains("下周") || text.contains("下星期") { dueDay = DueDay.nextWeek.rawValue; return }
        if text.contains("周末") { dueDay = DueDay.weekend.rawValue; return }
        guard text.contains("回头"), ["导师", "老师", "同事", "辅导员"].contains(where: text.contains),
              dueDay == nil || dueDay == "asap", dayPart == nil else { return }
        for offset in 0...3 {
            guard let day = calendar.date(byAdding: .day, value: offset, to: now),
                  (2...6).contains(calendar.component(.weekday, from: day)) else { continue }
            for slot in [TimeSlot.morning, .afternoon] {
                let minutes = preferences.minutes(for: slot)
                guard let candidate = calendar.date(bySettingHour: minutes / 60, minute: minutes % 60, second: 0, of: day),
                      candidate > now.addingTimeInterval(300), calendar.isDate(candidate, inSameDayAs: day) else { continue }
                startLocal = Temporal.format(candidate, timeZone: timeZone)
                timingNote = "“回头”暂按周一至周五的上午或下午安排，未核对节假日。"
                return
            }
        }
    }

    mutating func resolveIndependentTimes(now: Date, calendar: Calendar, preferences: TimePreferences, notes: inout [String]) {
        let base = try? Temporal.interval(self).start
        if isDeadline == true && startLocal == nil {
            timeConcern = timeConcern ?? "还无法确定截止时间，请核对。"
        }
        if let plannedLocal {
            if let plan = LocalClock.parse(plannedLocal, now: now, calendar: calendar, preferences: preferences, relativeTo: base) {
                self.plannedLocal = plan.value
                if let note = plan.note { notes.append("计划时间按以下规则处理。\(note)") }
            } else {
                timeConcern = "没有读懂计划时间“\(plannedLocal.prefix(45))”，请核对。"
            }
        }
        if let remindAtLocal {
            if let alert = LocalClock.parse(remindAtLocal, now: now, calendar: calendar, preferences: preferences, relativeTo: base) {
                self.remindAtLocal = alert.value
                if let instant = try? Temporal.parse(alert.value, timeZone: timeZone, allDay: false), instant <= now {
                    timeConcern = "指定的提醒时间已过，请核对。"
                }
            } else {
                timeConcern = "没有读懂提醒时间“\(remindAtLocal.prefix(45))”，请核对。"
            }
        }
    }
}
