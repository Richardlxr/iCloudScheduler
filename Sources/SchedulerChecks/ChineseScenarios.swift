import Foundation
import SchedulerCore

/// Pair written evidence with synthetic, sometimes intentionally incomplete model replies.
/// These cases measure the local decision, not a model's extraction accuracy.
func runChineseScenarios() {
    let reference = try! Temporal.parse("2026-12-30T10:00:00", timeZone: zone, allDay: false)
    let cal = "synthetic"
    func resolve(_ source: String, _ reply: String, rules: TimePreferences = .init()) throws -> ExtractedEvent {
        let decoded = try ExtractionDecoder.decode(reply, fallbackTimeZone: zone, defaultReminder: 15)
        let result = TimingResolver.apply(to: decoded, now: reference, fallbackTimeZone: zone,
                                          defaultReminder: 15, fallbackTitleSource: source, preferences: rules)
        guard result.events.count == 1, let only = result.events.first else { throw AppError("Expected exactly one item") }
        return only
    }
    func automatic(_ e: ExtractedEvent) -> Bool {
        DraftValidator.canAddAutomatically([Draft(event: e, calendarID: cal)], questions: [], now: reference)
    }
    check("the extraction prompt anchors relative dates to the user's local weekday") {
        let prompt = LLMClient.extractionPrompt(now: reference, timeZone: zone, reminder: 15)
        return prompt.contains("2026-12-30T10:00:00") && prompt.contains("周三") && prompt.contains("Asia/Shanghai")
            && !prompt.contains("operationID") && !prompt.contains("inferredSlot")
    }
    check("all embedded cloud examples decode and preserve their intent") {
        let lines = LLMClient.extractionPrompt(now: reference, timeZone: zone, reminder: 15).split(separator: "\n")
            .filter { $0.hasPrefix(#"{"events":"#) }
        let items = try lines.flatMap { try ExtractionDecoder.decode(String($0), fallbackTimeZone: zone).events }
        return items.count == 5 && items[0].dayPart == "afternoon" && items[1].isTask
            && items[1].deadlineLocal == "周五之前" && items[1].plannedLocal == "明晚" && items[1].remindAtLocal == "明晚"
            && items[2].reminderMinutes == nil && items[3].intent == .update && items[4].intent == .cancel
    }
    let due = "2026-12-31T23:59:00"
    let evening = "2026-12-31T20:00:00"
    check("next week's flexible errand stays a task even after a title-only response") {
        let e = try resolve("下周有空去剪个头", #"{"title":"剪头发","kind":"event","dueDay":"asap"}"#)
        return e.isTask && e.startLocal == "2027-01-04T09:00:00" && e.endLocal == nil && automatic(e)
    }
    check("a future business contact with no time defaults to a workday") {
        let friday = try Temporal.parse("2027-01-01T19:10:00", timeZone: zone, allDay: false)
        let source = ExtractedEvent(title: "找导师聊一下", timeZone: zone, source: "回头找导师聊一下")
        let e = TimingResolver.apply(to: source, now: friday, fallbackTimeZone: zone)
        return e.isTask && e.startLocal == "2027-01-04T09:00:00" && e.timingNote?.contains("周一至周五") == true
    }
    check("a flexible reading request stays a task with the original link") {
        let e = try resolve("有空看看这篇文章 https://example.org/read", #"{"title":"读文章","notes":"https://example.org/read"}"#)
        return e.isTask && e.notes.contains("https://example.org/read") && e.isPointReminder
    }
    check("an explicit weekly group meeting keeps weekday, personal time and recurrence") {
        var rules = TimePreferences(); rules.set(985, for: .groupMeeting)
        let e = try resolve("每周三下午组会", #"{"title":"组会"}"#, rules: rules)
        return e.recurrence?.rule == .weekly && e.recurrence?.days == [3] && e.startLocal == "2026-12-30T16:25:00"
    }
    check("a missing complex repeat never silently becomes a single meeting") {
        let e = try resolve("每周三和周五下午组会", #"{"title":"组会","dueDay":"wed","dayPart":"afternoon"}"#)
        return !automatic(e) && e.timeConcern != nil
    }
    check("an invented series is not auto-written from a single appointment") {
        let e = try resolve("明天下午开会", #"{"title":"开会","repeatRule":"weekly","repeatDays":[4],"dueDay":"tomorrow"}"#)
        return !automatic(e)
    }
    check("a missing target day on a cancellation is recovered without adding an event") {
        let e = try resolve("明天的组会取消了", #"{"title":"组会","action":"cancel","targetTitle":"组会"}"#)
        return e.targetStartLocal == "2026-12-31" && e.intent == .cancel && !automatic(e)
    }
    check("a quoted old date and a new clock keep distinct roles on a change") {
        let e = try resolve("明天的组会改到后天下午三点", #"{"title":"组会","action":"update","targetStartLocal":"明天","startLocal":"后天下午三点"}"#)
        return e.targetStartLocal == "2026-12-31" && e.startLocal == "2027-01-01T15:00:00" && e.intent == .update && !automatic(e)
    }
    check("one report, three times, no extra alarm") {
        let e = try resolve("周五之前交报告，明晚提醒我写", #"{"title":"交报告","startLocal":"明晚","kind":"event"}"#)
        return e.isTask && e.deadlineLocal == due && e.plannedLocal == evening && e.remindAtLocal == evening
            && e.allReminderMinutes.isEmpty && e.timingNote?.contains("前一天") == true && automatic(e)
    }
    check("a deadline with a bare reminder clause stays a task with no invented execution time") {
        let e = LocalCapture.recover("周五之前交报告，明晚提醒我", now: reference, timeZone: zone, defaultReminder: 15)
        return e?.isTask == true && e?.deadlineLocal == due && e?.plannedLocal == nil && e?.remindAtLocal == evening
            && e?.allReminderMinutes == [] && e?.dayPartReminder == nil
    }
    check("independent absolute alarm, plan and cutoff") {
        let e = try resolve("周五下午五点前交表，明天下午填，上午十点提醒",
                            #"{"title":"交表","deadlineLocal":"周五下午五点前","plannedLocal":"明天下午","remindAtLocal":"明天上午十点"}"#)
        return e.isTask && e.deadlineLocal == "2027-01-01T17:00:00" && e.plannedLocal == "2026-12-31T15:00:00"
            && e.remindAtLocal == "2026-12-31T10:00:00" && e.allReminderMinutes.isEmpty && automatic(e)
    }
    check("plain Friday cutoff is inclusive, not Thursday night") {
        let e = try resolve("交表，周五截止", #"{"title":"交表","deadlineLocal":"周五截止"}"#)
        return e.deadlineLocal == "2027-01-01T18:00:00" && e.allReminderMinutes == [0, 1440]
    }
    check("object before verb still carries the exclusive cutoff") {
        let e = try resolve("周五之前把论文交了", #"{"title":"交论文","dueDay":"fri","kind":"task"}"#)
        return e.deadlineLocal == due && automatic(e)
    }
    check("next Monday deadline resolves over the new year") {
        let e = try resolve("下周一之前把报告交给老师", #"{"title":"交报告","deadlineLocal":"下周一之前"}"#)
        return e.deadlineLocal == "2027-01-03T23:59:00"
    }
    check("deadline and legacy start are independent") {
        let e = try resolve("有时间先填表", #"{"title":"填表","deadline_local":"2027-01-02","startLocal":"2026-12-31 14:30","remind_at_local":"2026-12-31 12:30"}"#)
        return e.deadlineLocal == "2027-01-02T18:00:00" && e.plannedLocal == "2026-12-31T14:30:00" && e.remindAtLocal == "2026-12-31T12:30:00"
    }
    check("explicit silent request wins over an invented absolute and relative alarm") {
        let e = try resolve("周五交表，不用提醒我", #"{"title":"交表","deadlineLocal":"周五","remindAtLocal":"明晚","reminderMinutes":20,"extraReminderMinutes":[15,60]}"#)
        return e.remindAtLocal == nil && e.allReminderMinutes.isEmpty && e.reminderSummary == "不提醒"
    }
    check("negative lead instruction cannot become an advance alarm") {
        let e = try resolve("明天三点开会，不用提前提醒", #"{"kind":"event","title":"开会","startLocal":"明天下午三点","reminderMinutes":60}"#)
        return e.allReminderMinutes.allSatisfy { $0 == 0 }
    }
    check("explicit half-hour alarm overrides default deadline suggestions") {
        let e = try resolve("周五下午五点前交表，提前半小时提醒我", #"{"title":"提交表格","kind":"event","dueDay":"fri"}"#)
        return e.deadlineLocal == "2027-01-01T17:00:00" && e.allReminderMinutes == [30] && e.remindAtLocal == nil
    }
    check("positive request wins over a spurious null") {
        let e = try resolve("周五之前交报告，明晚提醒我写", #"{"title":"交报告","reminderMinutes":null}"#)
        return e.remindAtLocal == evening && e.plannedLocal == evening && e.allReminderMinutes.isEmpty
    }
    check("absolute reminder alone does not introduce an extra alarm") {
        let e = try resolve("提醒我查收", #"{"title":"查收","remindAtLocal":"明早八点一刻"}"#)
        return e.startLocal == "2026-12-31T08:15:00" && e.remindAtLocal == e.startLocal && e.reminderMinutes == nil
    }
    check("both alarm choices survive explicit mixed instructions") {
        let e = try resolve("安排两次提醒", #"{"title":"报告","deadlineLocal":"周五","remindAtLocal":"明晚","reminderMinutes":30}"#)
        return e.remindAtLocal == evening && e.allReminderMinutes == [30] && e.reminderSummary.contains("30 分钟")
    }
    check("an explicit request for a nine o'clock notification never fires fifteen minutes early") {
        let e = try resolve("明天上午九点提醒我开会", #"{"title":"开会","kind":"event","reminderMinutes":15}"#)
        return e.startLocal == "2026-12-31T09:00:00" && e.allReminderMinutes == [0] && e.remindAtLocal == nil
    }
    check("a spoken reminder overrides a disabled default") {
        let e = LocalCapture.recover("提醒我明天上午九点取快递", now: reference, timeZone: zone, defaultReminder: -1)
        return e?.allReminderMinutes == [0]
    }
    check("one explicit lead does not acquire extra invented alarms") {
        let e = try resolve("明天下午开会，提前半小时提醒我", #"{"title":"开会","extraReminderMinutes":[120,1440],"remindAtLocal":"明早"}"#)
        return e.allReminderMinutes == [30] && e.remindAtLocal == nil
    }
    check("a planning time alone cannot be promoted to a missing deadline") {
        let e = try resolve("交材料", #"{"title":"交材料","isDeadline":true,"plannedLocal":"明晚","remindAtLocal":"明早"}"#)
        return e.plannedLocal == evening && e.deadlineLocal == nil && !automatic(e)
    }
    check("a late plan does not move the due date") {
        let e = try resolve("交表", #"{"title":"交表","deadlineLocal":"明早","plannedLocal":"明晚"}"#)
        return e.deadlineLocal == "2026-12-31T07:00:00" && e.plannedLocal == evening && !automatic(e) && e.independentTimeErrors.count == 1
    }
    check("late, past or invalid alarm is visible before adding") {
        for raw in ["下周日", "今天早上", "n/a"] {
            let e = try resolve("交表", #"{"title":"交表","deadlineLocal":"明晚","remindAtLocal":"\#(raw)"}"#)
            if automatic(e) || (e.independentTimeErrors.isEmpty && e.timeConcern == nil) { return false }
        }
        return true
    }
    check("missing independent dates cannot silently become an ASAP task") {
        let e = try resolve("交表", #"{"title":"交表","deadlineLocal":"这周某天","plannedLocal":"明晚"}"#)
        return !automatic(e) && e.startLocal == nil && e.plannedLocal == evening
    }
    check("a single alarm date cannot apply to an entire recurring series") {
        let e = try resolve("每周五组会", #"{"title":"组会","dueDay":"fri","repeatRule":"weekly","remindAtLocal":"明晚"}"#)
        return !automatic(e) && !e.independentTimeErrors.isEmpty
    }
    check("optional personal metadata is never taken from a model") {
        let e = try resolve("明天七点", #"{"title":"提醒","startLocal":"明天七点","inferredSlot":"dinner","inferredStartLocal":"invalid","timeConcern":"synthetic"}"#)
        return e.inferredSlot == nil && e.inferredStartLocal == nil && e.timeConcern == nil
    }
    check("short explicit time wins over a plausible yet incorrect model date") {
        let e = try resolve("明天下午三点半开会", #"{"title":"开会","kind":"event","startLocal":"2027-01-01T09:00:00"}"#)
        return e.startLocal == "2026-12-31T15:30:00" && e.inferredSlot == nil
    }
    check("a relative reminder does not mask the appointment time") {
        let e = try resolve("明天下午三点半开会，提前半小时提醒", #"{"title":"开会","kind":"event"}"#)
        return e.startLocal == "2026-12-31T15:30:00" && e.allReminderMinutes == [30]
    }
    check("clock range is not interpreted as a single time") {
        let e = try resolve("明天下午三点到五点开会", #"{"title":"开会","kind":"event","startLocal":"invalid"}"#)
        return !automatic(e)
    }
    check("clock-only late evening has a useful title") {
        let e = try resolve("今晚九点", #"{"startLocal":"今晚九点"}"#)
        return e.startLocal == "2026-12-30T21:00:00" && !e.title.isEmpty && automatic(e)
    }
    check("meeting at three uses an explained daytime inference") {
        let e = try resolve("明天三点开会", #"{"title":"开会","kind":"event","startLocal":"broken"}"#)
        return e.startLocal == "2026-12-31T15:00:00" && e.timingNote?.contains("下午") == true
    }
    check("invalid explicit date does not become a reminder today") {
        let e = try resolve("明天25点开会", #"{"title":"开会","kind":"event"}"#)
        return !automatic(e)
    }
    check("false addition for an existing cancellation cannot be automatic") {
        let e = try resolve("明天的组会取消了", #"{"title":"组会","kind":"event","dueDay":"tomorrow"}"#)
        return !automatic(e)
    }
    check("cancelled advance reminder is not treated as a cancelled appointment") {
        let e = try resolve("明天开会，取消提醒", #"{"title":"开会","dueDay":"tomorrow"}"#)
        return e.intent == .add && automatic(e) && e.allReminderMinutes.isEmpty
    }
    check("follow-up misclassified as a new event cannot be automatic") {
        let e = try resolve("把明天的会改到后天上午", #"{"title":"开会","kind":"event","dueDay":"day_after"}"#)
        return !automatic(e)
    }
    check("multi-item resolution scopes the evidence to each item") {
        let raw = try ExtractionDecoder.decode(#"[{"title":"开会","source":"明天下午三点开会，不用提醒"},{"title":"接人","source":"后天上午九点接人，提前两小时提醒"}]"#, fallbackTimeZone: zone)
        let all = TimingResolver.apply(to: raw, now: reference, fallbackTimeZone: zone, fallbackTitleSource: "明天下午三点开会，不用提醒。后天上午九点接人，提前两小时提醒")
        return all.events.count == 2 && all.events[0].startLocal == "2026-12-31T15:00:00" && all.events[0].reminderMinutes == nil
            && all.events[1].startLocal == "2027-01-01T09:00:00" && all.events[1].allReminderMinutes == [120]
    }
    check("per-item role and timing survive storage") {
        let e = try resolve("周五之前交报告，明晚提醒我写", #"{"title":"交报告"}"#)
        let receipt = OperationReceipt(batchID: UUID(), draft: Draft(event: e, calendarID: cal, toReminders: true))
        let copy = try JSONDecoder().decode(OperationReceipt.self, from: JSONEncoder().encode(receipt))
        return copy.draft.event == e && copy.draft.usesReminders
    }

    check("two outputs that split the same report and its preparation collapse into one task") {
        let e = try resolve("周五之前交报告，明晚提醒我写",
                            #"[{"title":"写报告","dueDay":"tomorrow","notes":"附上图表"},{"title":"提交报告","deadlineLocal":"周五","location":"教学楼"}]"#)
        return e.title == "提交报告" && e.isTask && e.plannedLocal == evening && e.deadlineLocal == due && e.remindAtLocal == evening
            && e.reminderMinutes == nil && e.notes == "附上图表" && e.location == "教学楼"
    }
    check("two genuinely distinct deliverables remain separate") {
        let raw = try ExtractionDecoder.decode(#"[{"title":"写报告","dueDay":"tomorrow"},{"title":"交论文","deadlineLocal":"周五"}]"#, fallbackTimeZone: zone)
        let result = TimingResolver.apply(to: raw, now: reference, fallbackTimeZone: zone, fallbackTitleSource: "周五之前交论文，明晚提醒我写报告")
        return result.events.count == 2
    }
    check("a corrected clock keeps the original meeting length") {
        let e = try resolve("明天下午三点开会", #"{"title":"开会","startLocal":"2027-01-01T09:00:00","endLocal":"2027-01-01T10:30:00"}"#)
        return e.startLocal == "2026-12-31T15:00:00" && e.endLocal == "2026-12-31T16:30:00"
    }
    check("an explicit clock beats an invented all-day flag") {
        let e = try resolve("明天下午三点开会", #"{"title":"开会","allDay":true,"startLocal":"2026-12-31","endLocal":"2027-01-01"}"#)
        return e.startLocal == "2026-12-31T15:00:00" && e.endLocal == nil && !e.allDay
    }
    check("a clear relative day survives a title-only reply") {
        let e = try resolve("明天开会", #"{"title":"开会","kind":"event"}"#)
        return e.startLocal == "2026-12-31T09:00:00"
    }
    check("recover a missing user-facing title from a short input") {
        let e = try resolve("明天下午三点开会", #"{"startLocal":"明天下午三点"}"#)
        return e.title == "开会" && e.kind == "event" && automatic(e)
    }
    check("one invalid model row cannot suppress a usable sibling") {
        let e = try resolve("明天下午三点开会", #"{"events":[null,{},false,{"title":"开会","kind":"event"}]}"#)
        return e.title == "开会" && e.startLocal == "2026-12-31T15:00:00"
    }
    let appointments = [
        ("明天上午体检", "09:00", "07:00"),
        ("明天下午去医院", "15:00", "09:00"),
        ("明天晚上打球", "20:00", "12:00"),
        ("明晚和小王吃饭", "18:30", "12:00"),
        ("明天上午十点半面试", "10:30", "07:00"),
        ("明天14:20开会", "14:20", "09:00"),
        ("明晚七点半看医生", "19:30", "12:00")
    ]
    for (source, start, alarm) in appointments {
        check("one earlier notification without moving the appointment: \(source)") {
            let e = try resolve(source, #"{"title":"日程提醒"}"#)
            let local = LocalCapture.recover(source, now: reference, timeZone: zone, defaultReminder: 15)
            let date = try Temporal.interval(e).start
            guard e.allReminderMinutes.count == 1, let offset = e.reminderMinutes else { return false }
            let instant = date.addingTimeInterval(-Double(offset) * 60)
            return e.startLocal == "2026-12-31T\(start):00" && e.remindAtLocal == nil && automatic(e)
                && Temporal.format(instant, timeZone: zone) == "2026-12-31T\(alarm):00"
                && e.reminderSummary == "当天 \(alarm) 提醒"
                && local?.startLocal == e.startLocal && local?.allReminderMinutes == [offset]
        }
    }
    check("a visit is an appointment despite an incorrect task classification or an echoed default") {
        let e = try resolve("明天下午去医院", #"{"title":"就医","kind":"task","dueDay":"asap","reminderMinutes":15}"#)
        return e.kind == "event" && e.startLocal == "2026-12-31T15:00:00" && e.allReminderMinutes == [360]
    }
    check("a cloud response containing only the period uses the same morning notification") {
        let e = try resolve("明天下午去医院", #"{"title":"去医院","kind":"event","dueDay":"tomorrow","dayPart":"afternoon"}"#)
        return e.startLocal == "2026-12-31T15:00:00" && e.reminderSummary == "当天 09:00 提醒"
    }
    for (source, alarm) in [("明天下午去医院，早上八点提醒我", "08:00"),
                            ("明天下午去医院，提醒可以在上午", "09:00"),
                            ("明天上午十点提醒我下午去医院", "10:00"),
                            ("明天下午去医院，上午十一点半通知我", "11:30")] {
        check("a separate spoken alarm survives incomplete extraction: \(source)") {
            let e = try resolve(source, #"{"title":"去医院","kind":"event","reminderMinutes":15}"#)
            let local = LocalCapture.recover(source, now: reference, timeZone: zone, defaultReminder: 15)
            return e.startLocal == "2026-12-31T15:00:00" && e.remindAtLocal == "2026-12-31T\(alarm):00"
                && e.dayPartReminder == nil && e.allReminderMinutes.isEmpty && automatic(e)
                && local?.startLocal == e.startLocal && local?.remindAtLocal == e.remindAtLocal && local?.allReminderMinutes == []
        }
    }
    check("requesting a reminder for an afternoon appointment differs from naming the alert period") {
        let generic = try resolve("提醒我明天下午去医院", #"{"title":"去医院","kind":"event"}"#)
        let specific = try resolve("明天下午提醒我去医院", #"{"title":"去医院","kind":"event"}"#)
        return generic.allReminderMinutes == [360] && specific.allReminderMinutes == [0]
    }
    for (suffix, leads) in [("不用提醒我", []), ("别提前提醒", [0]), ("准时提醒我", [0]),
                            ("开始时提醒", [0]), ("提前十五分钟通知我", [15]), ("提前半小时提醒", [30])] {
        check("a spoken alarm or silence overrides the appointment default: \(suffix)") {
            let source = "明天下午去医院，" + suffix
            let e = try resolve(source, #"{"title":"去医院","reminderMinutes":90}"#)
            let local = LocalCapture.recover(source, now: reference, timeZone: zone, defaultReminder: 15)
            return e.startLocal == "2026-12-31T15:00:00" && e.allReminderMinutes == leads && e.dayPartReminder == nil
                && local?.allReminderMinutes == leads && local?.startLocal == e.startLocal
        }
    }
    check("the spoken day part wins at the afternoon and evening boundary") {
        let lateAfternoon = try resolve("明天下午六点去医院", #"{"title":"去医院"}"#)
        let evening = try resolve("明天傍晚五点去医院", #"{"title":"去医院"}"#)
        return lateAfternoon.reminderSummary == "当天 09:00 提醒" && evening.reminderSummary == "当天 12:00 提醒"
    }
    check("a single multi-item message keeps each appointment's clock and reminder separate") {
        let raw = try ExtractionDecoder.decode(#"[{"title":"体检","source":"明天上午体检"},{"title":"去医院","source":"明天下午去医院"},{"title":"聚餐","source":"明晚聚餐"}]"#, fallbackTimeZone: zone)
        let result = TimingResolver.apply(to: raw, now: reference, fallbackTimeZone: zone,
                                          fallbackTitleSource: "明天上午体检，明天下午去医院，明晚聚餐")
        return result.events.map(\.reminderSummary) == ["当天 07:00 提醒", "当天 09:00 提醒", "当天 12:00 提醒"]
    }
    let simple: [(String, String, String, Int?)] = [
        ("明天下午去医院", "去医院", "2026-12-31T15:00:00", 360),
        ("明晚和小王吃饭", "和小王吃饭", "2026-12-31T18:30:00", 390),
        ("记得买洗衣液", "买洗衣液", "2026-12-30T11:00:00", 0),
        ("今晚九点", "日程提醒", "2026-12-30T21:00:00", 0),
        ("18:30", "日程提醒", "2026-12-30T18:30:00", 0),
        ("明天下午三点开会，提前两小时提醒我", "开会", "2026-12-31T15:00:00", 120),
        ("明早八点一刻健身，不用提醒", "健身", "2026-12-31T08:15:00", nil),
        ("下周三下午组会", "组会", "2027-01-06T15:00:00", 360),
        ("周五下午五点前交表，提前半小时提醒", "交表", "2027-01-01T17:00:00", 30),
        ("周五之前交报告，明晚提醒我写", "交报告", due, nil)
    ]
    for (source, title, expected, alarm) in simple {
        check("locally recover \(source)") {
            guard let e = LocalCapture.recover(source, now: reference, timeZone: zone, defaultReminder: 15) else { return false }
            return e.title == title && e.startLocal == expected && e.reminderMinutes == alarm && e.source == source && automatic(e)
                && (source != "周五之前交报告，明晚提醒我写" || (e.plannedLocal == evening && e.remindAtLocal == evening && e.isTask))
        }
    }
    let complex = ["明天开会，后天考试", "明天三点开会或四点开会", "明天不开会", "明天下午三点没有会议",
                   "明天下午三点不打算开会", "明天的会改到下周五", "明天下午3点开会，取消了", "明天开会顺便取快递",
                   "明天下午三点到五点开会", "明天开会前别忘了交报告", "每周三下午组会", "是不是周五开会？", "开会", "日程提醒",
                   "只记一下明天开会", "明天开会\n后天聚餐", "明天25点开会", "周五交表，有空发邮件", "明天9点开会，后天呢？"]
    for source in complex {
        check("do not turn \(source.replacingOccurrences(of: "\n", with: " / ")) into one local addition") {
            LocalCapture.recover(source, now: reference, timeZone: zone, defaultReminder: 15) == nil
        }
    }
    check("a negated appointment cannot auto-write even if the model missed it") {
        !automatic(try resolve("明天下午三点没有会议", #"{"title":"会议","kind":"event"}"#))
    }
    check("unresolved alternatives do not silently choose the first proposed time") {
        !automatic(try resolve("明天下午三点或四点开会", #"{"title":"开会","kind":"event","startLocal":"明天下午三点"}"#))
    }
    var rules = TimePreferences()
    let ids = (0..<4).map { _ in UUID() }
    check("a fresh profile has no learning and no evidence") {
        rules.observe(slot: .dinner, minute: 1125, id: ids[0])
        return !rules.learningEnabled && rules.sampleCount(for: .dinner) == 0 && rules.minutes(for: .dinner) == 1110
    }
    rules.learningEnabled = true
    check("repeated edits on the same record count once") {
        for _ in 0..<3 { rules.observe(slot: .dinner, minute: 1125, id: ids[0]) }
        return rules.sampleCount(for: .dinner) == 1 && rules.learned(for: .dinner) == nil
    }
    check("one-off changes do not establish a habit") {
        rules.observe(slot: .dinner, minute: 1140, id: ids[1])
        rules.observe(slot: .dinner, minute: 1125, id: ids[2])
        return rules.learned(for: .dinner) == nil
    }
    check("three separate same-time corrections are enough") {
        rules.observe(slot: .dinner, minute: 1125, id: ids[1])
        return rules.learned(for: .dinner) == 1125
    }
    check("a real dinner correction is local and explained") {
        let e = try resolve("明晚和小王吃饭", #"{"title":"和小王吃饭","kind":"event","dueDay":"tomorrow","dayPart":"evening"}"#, rules: rules)
        return e.startLocal == "2026-12-31T18:45:00" && e.inferredSlot == .dinner && e.inferredStartLocal == e.startLocal
            && e.timingNote?.contains("最近三次") == true
    }
    check("verbatim fuzzy date receives the same dinner preference") {
        let e = try resolve("明晚和小王吃饭", #"{"title":"和小王吃饭","kind":"event","startLocal":"明晚"}"#, rules: rules)
        return e.startLocal == "2026-12-31T18:45:00" && e.inferredSlot == .dinner
    }
    check("a guessed hour from the model cannot erase the user's stated afternoon") {
        var profile = rules; profile.set(940, for: .afternoon)
        let e = try resolve("明天下午去医院", #"{"title":"去医院","startLocal":"2026-12-31T09:00:00","kind":"event"}"#, rules: profile)
        return e.startLocal == "2026-12-31T15:40:00" && e.inferredSlot == .afternoon && e.timingNote?.contains("你设置") == true
    }
    check("explicit user clock outranks personal defaults") {
        let e = try resolve("明晚七点和小王吃饭", #"{"title":"和小王吃饭","kind":"event","dueDay":"tomorrow","dayPart":"evening"}"#, rules: rules)
        return e.startLocal == "2026-12-31T19:00:00" && e.inferredSlot == nil
    }
    check("explicit preferences outrank learned values and scene defaults") {
        var profile = rules; profile.set(1195, for: .evening)
        let e = try resolve("明天晚上和小王吃饭", #"{"title":"和小王吃饭","dueDay":"tomorrow","dayPart":"evening"}"#, rules: profile)
        return e.startLocal == "2026-12-31T19:55:00" && e.inferredSlot == .evening
    }
    check("personal group meeting defaults cannot change the named period") {
        var profile = rules; profile.set(1170, for: .groupMeeting)
        let e = try resolve("周五下午组会", #"{"title":"组会","kind":"event","dueDay":"fri","dayPart":"afternoon"}"#, rules: profile)
        return e.startLocal == "2027-01-01T15:00:00" && e.inferredSlot == .afternoon
    }
    check("time overrides stay inside their named period") {
        var profile = rules; profile.set(480, for: .afternoon)
        return profile.override(for: .afternoon) == nil
    }
    check("unlearning an undone change removes its influence") {
        var profile = rules; profile.removeObservation(id: ids[2])
        return profile.learned(for: .dinner) == nil && profile.sampleCount(for: .dinner) == 2
    }
    check("disabled learning does not use past evidence") {
        var profile = rules; profile.learningEnabled = false
        return profile.minutes(for: .dinner) == 1110 && profile.sampleCount(for: .dinner) == 3
    }
    check("forgetting preserves explicit choices only") {
        var profile = rules; profile.set(1160, for: .dinner); profile.forgetAll()
        return profile.override(for: .dinner) == 1160 && profile.learned(for: .dinner) == nil && profile.sampleCount(for: .dinner) == 0
    }
    check("time preferences round-trip without source material") {
        var preferences = AppPreferences(); preferences.timePreferences = rules
        let data = try JSONEncoder().encode(preferences)
        let restored = try JSONDecoder().decode(AppPreferences.self, from: data)
        return restored.timePreferences == rules && !String(decoding: data, as: UTF8.self).contains("小王")
    }
    check("preferences without a local profile remain readable") {
        let data = try JSONEncoder().encode(AppPreferences())
        return try JSONDecoder().decode(AppPreferences.self, from: data).timePreferences == TimePreferences()
    }
}
