import Foundation
import SchedulerCore

extension WorkflowChecks {
    static func runDayPartWorkflowChecks(root: URL, check: (String, Bool) -> Void) {
        let calendar = FixtureCalendar()
        let dir = root.appendingPathComponent("appointment-reminders")
        let zone = "Asia/Shanghai"
        func fresh() -> AppModel {
            AppModel(directory: dir, calendar: calendar, readKey: { _ in "" }, integrateSystem: false)
        }
        let capture = fresh()
        capture.preferences.calendarID = "fixture-calendar"
        capture.preferences.timeZone = zone
        capture.preferences.confirmBeforeAdding = true
        capture.changeTimePreferences { $0.set(560, for: .morning) }
        capture.text = "明天下午去医院"
        capture.inputChanged(); capture.analyze()
        guard let draft = capture.drafts.first, let original = draft.event.startLocal else { check("create a local appointment", false); return }
        check("a local visit reaches review with a personalized clock and no calendar write",
              capture.stage == .review && calendar.saveCount == 0 && original.hasSuffix("T15:00:00")
              && draft.event.reminderSummary == "当天 09:20 提醒" && draft.event.allReminderMinutes == [340])
        capture.setReviewAside()
        let model = fresh()
        guard let pending = model.pendingTexts.first else { check("restore an appointment draft", false); return }
        model.takePending(pending.id)
        check("the draft and alarm survive temporary storage and relaunch",
              model.drafts.first == draft && model.stage == .review && model.preferences.timePreferences.minutes(for: .morning) == 560)
        model.applyQuickTime(.init(day: .tomorrow, part: .morning), to: draft.id)
        check("draft quick times update the alarm independently",
              model.drafts.first?.event.startLocal?.hasSuffix("T09:20:00") == true && model.drafts.first?.event.allReminderMinutes == [140])
        model.applyQuickTime(.init(day: .tomorrow, part: .afternoon), to: draft.id)
        model.confirmAndWriteSelected()
        guard let saved = model.receipts.first else { check("save the appointment", false); return }
        let notice = WriteNotice([saved])
        check("the journal and small notice distinguish visit time from its alarm",
              calendar.saveCount == 1 && calendar.reminderSaveCount == 0 && notice?.detail.contains("15:00") == true
              && notice?.reminder == "当天 09:20 提醒" && fresh().receipts.first?.draft.event == saved.draft.event)
        model.returnToInput()
        model.text = "改到晚上吧"; model.inputChanged(); model.analyze()
        check("a follow-up previews a noon alert before touching the calendar", calendar.rescheduleCount == 0
              && model.adjustments.first?.proposed?.reminderSummary == "当天 12:00 提醒")
        model.confirmAdjustment()
        guard let dinnerTime = model.batchReceipts.first else { check("move the visit", false); return }
        check("an evening move writes a single noon alarm on the same operation", dinnerTime.id == saved.id
              && calendar.rescheduleCount == 1 && dinnerTime.draft.event.allReminderMinutes == [480])
        model.shiftSavedReceipt(dinnerTime, minutes: 60)
        guard let shifted = model.batchReceipts.first else { check("shift the visit", false); return }
        check("shifting an evening event by one hour still gives notice at noon",
              shifted.draft.event.allReminderMinutes == [540] && shifted.draft.event.reminderSummary == "当天 12:00 提醒")
        let day = String(original.prefix(10))
        guard let morning = try? Temporal.parse(day + "T10:30:00", timeZone: zone, allDay: false) else { check("manual time", false); return }
        model.updateSavedReceiptTime(shifted, start: morning, end: nil, allDay: false, edited: shifted.draft.event)
        check("editing a saved time also updates the automatic alarm", model.batchReceipts.first?.draft.event.allReminderMinutes == [210])
        model.returnToInput()
        model.text = "提前两小时提醒我"; model.inputChanged(); model.analyze()
        model.confirmAdjustment()
        guard let explicit = model.batchReceipts.first else { check("set a specific lead", false); return }
        model.adjustSavedReceipt(explicit, by: .init(day: .tomorrow, part: .afternoon))
        let changed = fresh().receipts.first
        check("a user-set lead survives a later move, relaunch, and readback of the same receipt",
              calendar.saveCount == 1 && calendar.rescheduleCount == 5 && changed?.id == saved.id
              && changed?.draft.event.dayPartReminder == nil && changed?.draft.event.allReminderMinutes == [120])
        model.changeTimePreferences { $0.useDayPartReminders = false }
        let disabled = fresh()
        disabled.text = "后天下午去医院"
        disabled.inputChanged(); disabled.analyze()
        check("the per-device opt-out reaches the offline capture path after relaunch",
              disabled.drafts.first?.event.allReminderMinutes == [15] && disabled.drafts.first?.event.dayPartReminder == nil)
    }

    static func runTimingChecks(root: URL, check: (String, Bool) -> Void) {
        let zone = "Asia/Shanghai"
        let dir = root.appendingPathComponent("time-workflows")
        let calendar = FixtureCalendar()
        func fresh() -> AppModel {
            AppModel(directory: dir, calendar: calendar, readKey: { _ in "" }, integrateSystem: false)
        }
        let model = fresh()
        model.preferences.calendarID = "fixture-calendar"
        model.changeTimePreferences { $0.learningEnabled = true }
        func add(_ event: ExtractedEvent) -> OperationReceipt? {
            model.drafts = [Draft(event: event, calendarID: "fixture-calendar")]
            model.setStage(.review)
            model.writeSelected(dismissWhenClean: false)
            return model.batchReceipts.first
        }
        func date(_ time: String) -> Date { try! Temporal.parse(time, timeZone: zone, allDay: false) }
        func dinner(_ day: Int) -> ExtractedEvent {
            let item = ExtractedEvent(title: "和小王吃饭", startLocal: "2035-06-\(day)", timeZone: zone, kind: "event", dayPart: "evening")
            return TimingResolver.apply(to: item, now: date("2035-06-01T10:00:00"), fallbackTimeZone: zone,
                                        preferences: model.preferences.timePreferences)
        }
        guard let original = add(dinner(10)) else { check("create correction fixture", false); return }
        check("an accepted inference is not a correction", model.preferences.timePreferences.sampleCount(for: .dinner) == 0)
        model.updateSavedReceiptTime(original, start: date("2035-06-10T19:00:00"), end: nil, allDay: false)
        guard let edited = model.batchReceipts.first else { check("find edited receipt", false); return }
        model.updateSavedReceiptTime(edited, start: date("2035-06-10T19:15:00"), end: nil, allDay: false)
        check("two edits of one dinner contribute only one observation", model.preferences.timePreferences.sampleCount(for: .dinner) == 1)
        guard let second = add(dinner(11)) else { check("second dinner", false); return }
        model.updateSavedReceiptTime(second, start: date("2035-06-11T19:15:00"), end: nil, allDay: false)
        var third = dinner(12)
        third.startLocal = "2035-06-12T19:15:00"
        guard let thirdSaved = add(third) else { check("third dinner", false); return }
        check("accepted draft and receipt corrections influence a fourth dinner", dinner(13).startLocal == "2035-06-13T19:15:00")
        check("profile survives a restart", fresh().preferences.timePreferences.learned(for: .dinner) == 1155)
        model.undo(thirdSaved)
        check("undo removes one piece of evidence across relaunches", fresh().preferences.timePreferences.learned(for: .dinner) == nil
              && model.preferences.timePreferences.sampleCount(for: .dinner) == 2)
        guard let shifted = add(dinner(14)) else { check("shift fixture", false); return }
        model.shiftSavedReceipt(shifted, minutes: 45)
        check("one-off shifts do not teach the profile", model.preferences.timePreferences.sampleCount(for: .dinner) == 2)
        guard let moved = add(dinner(15)) else { check("moved fixture", false); return }
        model.updateSavedReceiptTime(moved, start: date("2035-06-16T19:15:00"), end: nil, allDay: false)
        check("changes across days do not teach the profile", model.preferences.timePreferences.sampleCount(for: .dinner) == 2)
        model.changeTimePreferences { $0.forgetAll() }
        check("forgetting persists", fresh().preferences.timePreferences.sampleCount(for: .dinner) == 0)
        let event = ExtractedEvent(title: "提交报告", startLocal: "2035-06-20T17:00:00", timeZone: zone, reminderMinutes: nil, kind: "task",
                                   isDeadline: true, plannedLocal: "2035-06-19T15:00:00", remindAtLocal: "2035-06-19T10:00:00")
        guard let task = add(event) else { check("create deadline fixture", false); return }
        let count = calendar.rescheduleCount
        model.shiftSavedReceipt(task, minutes: 60)
        guard let later = model.batchReceipts.first else { check("find changed deadline", false); return }
        check("moving a deadline preserves plan and absolute alarm", later.draft.event.deadlineLocal == "2035-06-20T18:00:00"
              && later.draft.event.plannedLocal == event.plannedLocal && later.draft.event.remindAtLocal == event.remindAtLocal)
        var changes = later.draft.event
        changes.remindAtLocal = "2035-06-21T07:30:00"
        model.updateSavedReceiptTime(later, start: date("2035-06-20T18:00:00"), end: nil, allDay: false, edited: changes)
        check("alarm after deadline is rejected before touching the calendar", calendar.rescheduleCount == count + 1 && model.errorMessage != nil)
        changes.remindAtLocal = "2035-06-19T07:30:00"
        model.updateSavedReceiptTime(later, start: date("2035-06-20T18:00:00"), end: nil, allDay: false, edited: changes)
        let stored = fresh().receipts.first { $0.id == task.id }?.draft.event
        check("changing just the alarm survives restart without moving plan or deadline", stored?.deadlineLocal == later.draft.event.deadlineLocal
              && stored?.plannedLocal == event.plannedLocal && stored?.remindAtLocal == changes.remindAtLocal && calendar.rescheduleCount == count + 2)

        model.shiftSavedReceipt(task, minutes: 60)
        check("a stale button cannot reschedule after another edit", calendar.rescheduleCount == count + 2 && model.errorMessage != nil)
        guard let current = model.batchReceipts.first else { check("find current task", false); return }
        calendar.rescheduleError = CalendarRejection(message: "Synthetic local rejection")
        model.shiftSavedReceipt(current, minutes: 60)
        check("a preflight refusal keeps the original saved item editable", fresh().receipts.first { $0.id == current.id }?.status == "saved")
        calendar.rescheduleError = AppError("Synthetic interrupted commit")
        model.shiftSavedReceipt(current, minutes: 60)
        let unknown = fresh().receipts.first { $0.id == current.id }
        check("an interrupted edit preserves both proposed and previously confirmed times across relaunches",
              unknown?.status == "rescheduling" && unknown?.pendingEvent?.deadlineLocal == "2035-06-20T19:00:00"
              && unknown?.draft.event.deadlineLocal == "2035-06-20T18:00:00")
        let edits = calendar.rescheduleCount
        model.shiftSavedReceipt(current, minutes: 60)
        model.undo(current)
        check("an edit with an unknown outcome cannot be repeated or undone from a stale receipt",
              calendar.rescheduleCount == edits && model.batchReceipts.first?.status == "rescheduling")
    }
}
