import Foundation
import SchedulerCore

func runDayPartReminderChecks() {
    func date(_ text: String, in tz: String = zone) throws -> Date {
        try Temporal.parse(text, timeZone: tz, allDay: false)
    }
    func visit(at clock: String, lead: Int = 15, rules: TimePreferences = .init()) throws -> ExtractedEvent {
        let now = try date("2026-12-31T" + clock + ":00")
        guard let visit = LocalCapture.recover("今天下午去医院", now: now, timeZone: zone, defaultReminder: lead, preferences: rules)
        else { throw AppError("Missing local appointment") }
        return visit
    }
    for (clock, lead) in [("08:59", 360), ("09:00", 15), ("11:15", 15), ("14:44", 15), ("14:45", 0), ("14:59", 0)] {
        check("alert is still usable at submission time \(clock)") {
            let e = try visit(at: clock)
            return e.startLocal == "2026-12-31T15:00:00" && e.allReminderMinutes == [lead]
                && e.remindAtLocal == nil && e.timeConcern == nil
        }
    }
    check("a delayed write rechecks the alert but never moves the appointment") {
        var e = try visit(at: "08:40", lead: 25)
        e.refreshDayPartReminder(now: try date("2026-12-31T09:01:00"), preferences: .init(), onlyIfExpired: true)
        let fallback = e.allReminderMinutes
        e.refreshDayPartReminder(now: try date("2026-12-31T14:55:00"), preferences: .init(), onlyIfExpired: true)
        return fallback == [25] && e.allReminderMinutes == [0] && e.startLocal == "2026-12-31T15:00:00"
    }
    check("disabled and at-start preferences are not replaced") {
        let muted = try visit(at: "06:00", lead: -1)
        let exact = try visit(at: "06:00", lead: 0)
        return muted.allReminderMinutes.isEmpty && exact.allReminderMinutes == [0]
            && muted.dayPartReminder == nil && exact.dayPartReminder == nil
    }
    check("turning off day-part alarms restores the configured lead and persists") {
        var rules = TimePreferences(); rules.useDayPartReminders = false
        let restored = try JSONDecoder().decode(TimePreferences.self, from: JSONEncoder().encode(rules))
        let event = try visit(at: "07:30", lead: 45, rules: restored)
        return !restored.useDayPartReminders && event.dayPartReminder == nil && event.allReminderMinutes == [45]
    }
    check("a previous time profile decodes with its manual clocks still in effect") {
        let profile = Data(#"{"learningEnabled":false,"overrides":{"morning":575,"afternoon":940},"samples":{}}"#.utf8)
        let rules = try JSONDecoder().decode(TimePreferences.self, from: profile)
        let item = try visit(at: "07:30", rules: rules)
        return rules.useDayPartReminders && item.startLocal == "2026-12-31T15:40:00"
            && item.reminderSummary == "当天 09:35 提醒" && item.allReminderMinutes == [365]
    }
    check("an early appointment never gets a notification at or after its start") {
        var rules = TimePreferences(); rules.set(570, for: .earlyMorning)
        let item = LocalCapture.recover("明天上午九点开会", now: try date("2026-12-30T20:00:00"), timeZone: zone,
                                        defaultReminder: 20, preferences: rules)
        return item?.allReminderMinutes == [20] && item?.reminderSummary == "提前 20 分钟提醒"
    }
    check("an opted-in learned noon clock schedules a dinner notification without changing dinner") {
        var rules = TimePreferences(); rules.learningEnabled = true
        for _ in 0..<3 { rules.observe(slot: .noon, minute: 750, id: UUID()) }
        let item = LocalCapture.recover("明晚和小王吃饭", now: try date("2026-12-30T20:00:00"), timeZone: zone,
                                        defaultReminder: 15, preferences: rules)
        return item?.startLocal == "2026-12-31T18:30:00" && item?.reminderSummary == "当天 12:30 提醒"
    }
    check("an early meal keeps the intended period even when a personal clock crosses noon or 18:00") {
        var rules = TimePreferences()
        rules.set(695, for: .lunch)
        rules.set(1050, for: .dinner)
        let reference = try date("2026-12-30T20:00:00")
        let lunch = LocalCapture.recover("明天中午吃饭", now: reference, timeZone: zone, defaultReminder: 15, preferences: rules)
        let dinner = LocalCapture.recover("明天吃晚饭", now: reference, timeZone: zone, defaultReminder: 15, preferences: rules)
        return lunch?.startLocal == "2026-12-31T11:35:00" && lunch?.reminderSummary == "当天 09:00 提醒"
            && dinner?.startLocal == "2026-12-31T17:30:00" && dinner?.reminderSummary == "当天 12:00 提醒"
    }
    check("every clock hour maps to one usable earlier alarm, with ordinary leads for dawn") {
        let reference = try date("2026-12-30T20:00:00")
        for hour in 0..<24 {
            for minute in [0, 1, 30, 59] {
                let start = hour * 60 + minute
                let clock = TimePreferences.clock(start)
                let early = hour < 12 ? 420 : hour < 18 ? 540 : 720
                let lead = start > early ? start - early : 15
                guard let e = LocalCapture.recover("明天" + clock + "开会", now: reference, timeZone: zone, defaultReminder: 15),
                      e.startLocal == "2026-12-31T" + clock + ":00", e.allReminderMinutes == [lead], e.remindAtLocal == nil
                else { return false }
            }
        }
        return true
    }
    check("an event in another zone is scheduled by its own wall clock across DST") {
        let tz = "America/New_York"
        let visit = ExtractedEvent(title: "门诊", startLocal: "2027-03-14T15:00:00", timeZone: tz, kind: "event")
        let e = TimingResolver.apply(to: visit, now: try date("2027-03-14T20:30:00"), fallbackTimeZone: zone)
        guard let lead = e.reminderMinutes else { return false }
        let actual = try Temporal.interval(e).start.addingTimeInterval(-Double(lead) * 60)
        let expected = try date("2027-03-14T09:00:00", in: tz)
        return e.timeZone == tz && actual == expected
    }
    check("a weekly appointment has one relative alarm and no fixed reminder date") {
        let e = ExtractedEvent(title: "组会", startLocal: "2026-12-31T15:00:00", timeZone: zone, kind: "event",
                               repeatRule: "weekly", repeatDays: [4])
        let actual = TimingResolver.apply(to: e, now: try date("2026-12-30T10:00:00"), fallbackTimeZone: zone)
        return actual.recurrence?.rule == .weekly && actual.allReminderMinutes == [360]
            && actual.remindAtLocal == nil && actual.independentTimeErrors.isEmpty
    }
    check("all-day, task, deadline, update, clock-only and ASAP records stay on their own policies") {
        let raw = try ExtractionDecoder.decode(#"""
        [{"title":"休假","kind":"event","allDay":true,"startLocal":"2027-01-01"},
         {"title":"取件","kind":"task","startLocal":"2027-01-01T15:00"},
         {"title":"提交材料","deadlineLocal":"2027-01-01T15:00"},
         {"title":"改期","action":"update","startLocal":"2027-01-01T15:00"},
         {"startLocal":"2027-01-01T15:00"},
         {"title":"尽快联络","dueDay":"asap"}]
        """#, fallbackTimeZone: zone)
        let batch = TimingResolver.apply(to: raw, now: try date("2026-12-30T05:00:00"), fallbackTimeZone: zone)
        return batch.events.count == 6 && batch.events.allSatisfy { $0.dayPartReminder == nil }
            && batch.events.map(\.allReminderMinutes) == [[15], [0], [0,1440], [15], [0], [15]]
    }
    check("explicit silence and multiple or fixed alarms never acquire a day-part alarm") {
        let raw = try ExtractionDecoder.decode(#"""
        [{"title":"开会","kind":"event","startLocal":"2027-01-01T15:00","reminderMinutes":null},
         {"title":"聚餐","kind":"event","startLocal":"2027-01-01T20:00","reminderMinutes":15,"extraReminderMinutes":[60]},
         {"title":"门诊","kind":"event","startLocal":"2027-01-01T16:00","remindAtLocal":"2027-01-01T13:00"}]
        """#, fallbackTimeZone: zone)
        let batch = TimingResolver.apply(to: raw, now: try date("2026-12-30T05:00:00"), fallbackTimeZone: zone)
        return batch.events.count == 3 && batch.events.allSatisfy { $0.dayPartReminder == nil }
            && batch.events.map(\.allReminderMinutes) == [[], [15,60], []]
            && batch.events.last?.remindAtLocal == "2027-01-01T13:00:00"
    }
    check("a delayed morning reschedule restores a future alert after the first slot was missed") {
        let item = try visit(at: "13:30", lead: 35)
        let restored = try JSONDecoder().decode(ExtractedEvent.self, from: JSONEncoder().encode(item))
        let moved = try FollowUp("改到明天上午吧")?.applying(to: restored, now: date("2026-12-31T13:31:00"), preferences: .init())
        return item.allReminderMinutes == [35] && moved?.startLocal == "2027-01-01T09:00:00"
            && moved?.reminderSummary == "当天 07:00 提醒" && moved?.allReminderMinutes == [120]
    }
}
