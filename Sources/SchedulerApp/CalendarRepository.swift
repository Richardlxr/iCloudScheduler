import Foundation
import EventKit
import CryptoKit
import SchedulerCore

/// Only local checks which definitely ran before any system mutation may throw this.
struct CalendarRejection: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

@MainActor
protocol CalendarAccess {
    var hasAccess: Bool { get }
    var hasReminderAccess: Bool { get }
    func requestAccess() async throws
    func requestReminderAccess() async throws
    func calendars() -> [CalendarChoice]
    func reminderLists() -> [CalendarChoice]
    func refresh()
    func conflicts(for draft: Draft) throws -> [String]
    /// A near-identical existing event that adding this draft would overwrite.
    func duplicate(for draft: Draft) throws -> CalendarMatch?
    func matches(for draft: Draft, now: Date) throws -> [CalendarMatch]
    func save(_ receipt: OperationReceipt, allDayReminder: AllDayReminder) throws -> OperationReceipt
    func reschedule(_ receipt: OperationReceipt, event: ExtractedEvent, allDayReminder: AllDayReminder) throws -> OperationReceipt
    func reconcile(_ receipt: OperationReceipt) async throws -> OperationReceipt
    func undo(_ receipt: OperationReceipt) throws -> OperationReceipt
}

extension CalendarAccess {
    func duplicate(for draft: Draft) throws -> CalendarMatch? { nil }
}

@MainActor
final class CalendarRepository: CalendarAccess {
    private let store = EKEventStore()
    var hasAccess: Bool { EKEventStore.authorizationStatus(for: .event) == .fullAccess }
    var hasReminderAccess: Bool { EKEventStore.authorizationStatus(for: .reminder) == .fullAccess }
    func requestAccess() async throws { guard try await store.requestFullAccessToEvents() else { throw AppError("日历访问未允许。可以继续编辑草稿，稍后在系统设置中授权。") } }
    func requestReminderAccess() async throws {
        guard try await store.requestFullAccessToReminders() else { throw AppError("提醒事项访问未允许。待办会继续写入日历，可稍后在系统设置中授权。") }
    }
    func reminderLists() -> [CalendarChoice] {
        guard hasReminderAccess else { return [] }
        return store.calendars(for: .reminder).filter(\.allowsContentModifications).map {
            CalendarChoice(id: $0.calendarIdentifier, title: $0.title, source: $0.source.title)
        }.sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
    }
    func calendars() -> [CalendarChoice] {
        guard hasAccess else { return [] }
        return store.calendars(for: .event).filter(\.allowsContentModifications).map {
            CalendarChoice(id: $0.calendarIdentifier, title: $0.title, source: $0.source.title)
        }.sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
    }
    func refresh() { if hasAccess { store.refreshSourcesIfNecessary() } }
    private func calendar(_ id: String, reminders: Bool = false) throws -> EKCalendar {
        if reminders {
            guard hasReminderAccess else { throw AppError("尚未获得提醒事项访问权限。") }
        } else {
            guard hasAccess else { throw AppError("尚未获得日历完整访问权限。") }
        }
        let entity: EKEntityMask = reminders ? .reminder : .event
        guard let calendar = store.calendar(withIdentifier: id), calendar.allowsContentModifications,
              calendar.allowedEntityTypes.contains(entity) else {
            throw AppError(reminders ? "目标提醒事项清单不存在或不可写，请重新选择。" : "目标日历不存在或不可写，请重新选择。")
        }
        return calendar
    }
    func conflicts(for draft: Draft) throws -> [String] {
        // A reminder occupies no time, and a point reminder is marked free.
        guard hasAccess, !draft.usesReminders, !draft.event.isPointReminder else { return [] }
        let interval = try Temporal.interval(draft.event)
        let predicate = store.predicateForEvents(withStart: interval.start, end: interval.end, calendars: nil)
        let overlapping = store.events(matching: predicate).filter {
            $0.availability != .free && $0.status != .canceled && $0.startDate < interval.end && $0.endDate > interval.start
        }
        // Holidays, birthdays and the same entry recorded earlier are not conflicts.
        return ConflictFilter.blocking(overlapping.map(Self.entry), title: draft.event.title,
                                       interval: interval, allDay: draft.event.allDay)
    }
    private static func entry(_ event: EKEvent) -> ExistingEntry {
        let source: ExistingEntry.Source
        switch event.calendar?.type {
        case .birthday: source = .birthday
        case .subscription: source = .subscription
        default: source = event.calendar?.allowsContentModifications == false ? .readOnly : .normal
        }
        return ExistingEntry(title: event.title ?? "", start: event.startDate, end: event.endDate,
                             allDay: event.isAllDay, source: source,
                             editable: event.calendar?.allowsContentModifications == true && !event.hasAttendees
                                 && !event.hasRecurrenceRules)
    }
    func duplicate(for draft: Draft) throws -> CalendarMatch? {
        guard hasAccess, draft.intent == .add, !draft.usesReminders, draft.duplicateReason == nil,
              draft.event.recurrence == nil else { return nil }
        let interval = try Temporal.interval(draft.event)
        let predicate = store.predicateForEvents(withStart: interval.start.addingTimeInterval(-86400),
                                                 end: interval.end.addingTimeInterval(86400), calendars: nil)
        let events = store.events(matching: predicate).filter { $0.status != .canceled }
        guard let index = ConflictFilter.overwriteIndex(events.map(Self.entry), title: draft.event.title,
                                                        interval: interval, allDay: draft.event.allDay) else { return nil }
        return Self.match(events[index])
    }
    /// The event shown for overwriting, only if it still looks exactly as it did and may be edited.
    private func overwritable(_ target: CalendarMatch) -> EKEvent? {
        guard let event = store.event(withIdentifier: target.id), event.status != .canceled,
              !event.hasRecurrenceRules, event.calendar?.allowsContentModifications == true else { return nil }
        let current = Self.match(event)
        guard current.title == target.title, current.startLocal == target.startLocal, current.isEditable else { return nil }
        return event
    }
    private static let markerPattern = try! NSRegularExpression(pattern: #"\n*\[iCloudScheduler:[0-9A-Fa-f-]+\]"#)
    /// New notes replace the old ones; without new notes the old text stays. Old markers are dropped
    /// so earlier receipts can no longer claim (and undo) this event.
    static func overwriteNotes(existing: String?, event: ExtractedEvent, marker: String) -> String {
        let fresh = [event.notes, event.plannedSummary ?? ""].filter { !$0.isEmpty }
        if !fresh.isEmpty { return calendarNotes(event, marker: marker) }
        let old = existing ?? ""
        let kept = markerPattern.stringByReplacingMatches(in: old, range: NSRange(old.startIndex..., in: old), withTemplate: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return [kept, marker].filter { !$0.isEmpty }.joined(separator: "\n\n")
    }
    private func overwriteEvent(_ receipt: OperationReceipt, existing event: EKEvent, allDayReminder: AllDayReminder) throws -> OperationReceipt {
        let draft = receipt.draft
        let interval = try Temporal.interval(draft.event)
        _ = try calendar(event.calendar.calendarIdentifier)
        var result = receipt
        let previous = snapshot(event)
        result.previous = previous
        event.title = draft.event.title
        Self.applyTime(interval: interval, allDay: draft.event.allDay, timeZone: draft.event.timeZone, to: event)
        event.availability = draft.event.isPointReminder ? .free : .busy
        let place = draft.event.location.trimmingCharacters(in: .whitespacesAndNewlines)
        if !place.isEmpty { event.location = place }
        event.notes = Self.overwriteNotes(existing: event.notes, event: draft.event, marker: receipt.marker)
        for alarm in event.alarms ?? [] { event.removeAlarm(alarm) }
        for alarm in try Self.alarms(draft.event, start: interval.start, allDayReminder: allDayReminder, absolute: false) {
            event.addAlarm(alarm)
        }
        let intendedAlarms = alarmValues(event.alarms)
        try store.save(event, span: .thisEvent, commit: true)
        // The event stays in its own calendar; later reads and edits look there.
        result.draft.calendarID = event.calendar.calendarIdentifier
        result.eventID = event.eventIdentifier
        let fetched = try? find(result)
        let verified = fetched?.count == 1 ? fetched?.first : nil
        result.readBack = verified != nil
        let confirmed = verified ?? event
        result.eventID = confirmed.eventIdentifier ?? result.eventID
        result.status = "saved"; result.fingerprint = fingerprint(confirmed)
        result.message = "已覆盖日历里原有的〈\(previous.title)〉\(previous.when)，没有新增重复日程。"
        if alarmValues(confirmed.alarms) != intendedAlarms {
            result.warning = "已覆盖原有日程，但系统调整了提醒，请在日历中核对。"
            result.message = result.warning!
        }
        return result
    }
    func save(_ receipt: OperationReceipt, allDayReminder: AllDayReminder) throws -> OperationReceipt {
        do {
            let errors = DraftValidator.errors(receipt.draft)
            guard errors.isEmpty else { throw AppError(errors.joined(separator: "\n")) }
            switch receipt.draft.intent {
            case .add:
                return receipt.draft.usesReminders ? try saveReminder(receipt, allDayReminder: allDayReminder)
                                                   : try saveEvent(receipt, allDayReminder: allDayReminder)
            case .update: return try applyUpdate(receipt)
            case .cancel: return try applyCancel(receipt)
            }
        } catch let error as AppError {
            // All local validation runs before store.save/remove. EventKit errors remain uncertain.
            throw CalendarRejection(message: error.localizedDescription)
        }
    }
    /// Existing events a change message might mean. Titles stay on this machine.
    func matches(for draft: Draft, now: Date) throws -> [CalendarMatch] {
        guard hasAccess, draft.intent.touchesExistingEvent else { return [] }
        let event = draft.event
        let zone = TimeZone(identifier: event.timeZone) ?? .current
        var gregorian = Calendar(identifier: .gregorian); gregorian.timeZone = zone
        let window: DateInterval
        if let anchor = event.targetStartLocal, let day = Self.day(anchor, timeZone: event.timeZone, calendar: gregorian) {
            // The message named the day the original was on, so only that day is searched.
            window = DateInterval(start: day, end: day.addingTimeInterval(86400))
        } else {
            // Otherwise: anything still ahead, plus yesterday for a change that arrives late.
            window = DateInterval(start: gregorian.startOfDay(for: now).addingTimeInterval(-86400),
                                  end: gregorian.startOfDay(for: now).addingTimeInterval(31 * 86400))
        }
        let needle = Self.normalize(event.targetTitle ?? event.title)
        guard !needle.isEmpty else { return [] }
        let predicate = store.predicateForEvents(withStart: window.start, end: window.end, calendars: nil)
        return store.events(matching: predicate)
            .filter { $0.status != .canceled }
            .filter { candidate in
                let title = Self.normalize(candidate.title ?? "")
                return !title.isEmpty && (title.contains(needle) || needle.contains(title))
            }
            .sorted { $0.startDate < $1.startDate }
            .prefix(8)
            .map { Self.match($0) }
    }
    private static func day(_ value: String, timeZone: String, calendar: Calendar) -> Date? {
        let text = String(value.prefix(10))
        guard let parsed = try? Temporal.parse(text, timeZone: timeZone, allDay: true) else { return nil }
        return calendar.startOfDay(for: parsed)
    }
    private static func normalize(_ value: String) -> String {
        value.lowercased().filter { !$0.isWhitespace && !$0.isPunctuation && !$0.isSymbol }
    }
    private static func match(_ event: EKEvent) -> CalendarMatch {
        let zone = event.timeZone?.identifier ?? TimeZone.current.identifier
        var blocked: String?
        if !event.calendar.allowsContentModifications { blocked = "这条日程所在的日历不可修改，请在系统日历处理。" }
        else if event.hasAttendees { blocked = "这条日程有参与者，改动会通知他们，请在系统日历处理。" }
        return CalendarMatch(id: event.eventIdentifier ?? UUID().uuidString,
                             title: event.title ?? "未命名日程",
                             startLocal: Temporal.format(event.startDate, timeZone: zone, allDay: event.isAllDay),
                             endLocal: Temporal.format(event.endDate, timeZone: zone, allDay: event.isAllDay),
                             allDay: event.isAllDay, timeZone: zone,
                             calendarName: event.calendar.title, partOfSeries: event.hasRecurrenceRules,
                             blockedReason: blocked)
    }
    /// Re-checks that the event still looks the way it did when the user confirmed it.
    private func locateTarget(_ receipt: OperationReceipt) throws -> (EKEvent, CalendarMatch) {
        guard hasAccess else { throw AppError("需要日历权限才能修改已有日程。") }
        guard let target = receipt.draft.target else { throw AppError("没有选择要处理的日程。") }
        guard let event = store.event(withIdentifier: target.id), event.status != .canceled else {
            throw AppError("目标日程已不存在，可能已被删除或同步移除，已停止操作。")
        }
        let current = Self.match(event)
        guard current.startLocal == target.startLocal, current.title == target.title else {
            throw AppError("目标日程已变化（现在是 \(current.when)），请重新确认后再操作。")
        }
        if let reason = current.blockedReason { throw AppError(reason) }
        return (event, current)
    }
    private func snapshot(_ event: EKEvent) -> EventSnapshot {
        let zone = event.timeZone?.identifier ?? TimeZone.current.identifier
        return EventSnapshot(title: event.title ?? "",
                             startLocal: Temporal.format(event.startDate, timeZone: zone, allDay: event.isAllDay),
                             endLocal: Temporal.format(event.endDate, timeZone: zone, allDay: event.isAllDay),
                             allDay: event.isAllDay, timeZone: zone,
                             location: event.location ?? "", notes: event.notes ?? "",
                             calendarID: event.calendar.calendarIdentifier, partOfSeries: event.hasRecurrenceRules,
                             alarms: alarmValues(event.alarms), availability: event.availability.rawValue)
    }
    /// Applies normalized EventKit timing. All-day events in EventKit are floating (timeZone = nil)
    /// and normalized against `TimeZone.current`, so calendar day components are mapped into local time.
    static func applyTime(interval: DateInterval, allDay: Bool, timeZone: String, to event: EKEvent) {
        if allDay {
            let sourceZone = TimeZone(identifier: timeZone) ?? .current
            var sourceCalendar = Calendar(identifier: .gregorian)
            sourceCalendar.timeZone = sourceZone
            let startParts = sourceCalendar.dateComponents([.year, .month, .day], from: interval.start)
            let inclusiveEnd = max(interval.start, interval.end.addingTimeInterval(-1))
            let endParts = sourceCalendar.dateComponents([.year, .month, .day], from: inclusiveEnd)
            var localCalendar = Calendar(identifier: .gregorian)
            localCalendar.timeZone = .current
            let localStart = localCalendar.date(from: DateComponents(
                year: startParts.year, month: startParts.month, day: startParts.day, hour: 0, minute: 0, second: 0
            )) ?? interval.start
            let localEnd = localCalendar.date(from: DateComponents(
                year: endParts.year, month: endParts.month, day: endParts.day, hour: 23, minute: 59, second: 59
            )) ?? inclusiveEnd
            event.timeZone = nil
            event.isAllDay = true
            event.startDate = localStart
            event.endDate = max(localStart, localEnd)
        } else {
            event.timeZone = TimeZone(identifier: timeZone)
            event.isAllDay = false
            event.startDate = interval.start
            event.endDate = interval.end
        }
    }
    /// Moves an existing event. Only the time and place change; reminders and everything else stay.
    private func applyUpdate(_ receipt: OperationReceipt) throws -> OperationReceipt {
        let (event, current) = try locateTarget(receipt)
        var result = receipt
        result.previous = snapshot(event)
        result.eventID = current.id
        let draft = receipt.draft
        if draft.event.startLocal != nil {
            let interval = try Temporal.interval(draft.event)
            Self.applyTime(interval: interval, allDay: draft.event.allDay, timeZone: draft.event.timeZone, to: event)
        }
        let place = draft.event.location.trimmingCharacters(in: .whitespacesAndNewlines)
        if !place.isEmpty { event.location = place }
        // One occurrence of a series moves on its own; the rest of the series is left alone.
        try store.save(event, span: .thisEvent, commit: true)
        let saved = store.event(withIdentifier: current.id)
            ?? event.eventIdentifier.flatMap { store.event(withIdentifier: $0) }
            ?? event
        result.eventID = saved.eventIdentifier ?? current.id
        let after = Self.match(saved)
        result.status = "saved"; result.fingerprint = fingerprint(saved)
        result.message = "已把〈\(after.title)〉从 \(result.previous?.when ?? "原时间") 改到 \(after.when)。"
            + (current.partOfSeries ? "仅改动了重复日程的这一次。" : "")
        return result
    }
    /// Removes the occurrence a message cancelled, keeping enough to put it back.
    private func applyCancel(_ receipt: OperationReceipt) throws -> OperationReceipt {
        let (event, current) = try locateTarget(receipt)
        var result = receipt
        let previous = snapshot(event)
        result.previous = previous
        result.eventID = current.id
        try store.remove(event, span: .thisEvent, commit: true)
        if let leftover = store.event(withIdentifier: current.id), leftover.status != .canceled,
           Self.match(leftover).startLocal == current.startLocal {
            result.status = "uncertain"; result.message = "取消已提交，但这条日程仍能读到，请在系统日历核对。"
            return result
        }
        result.status = "saved"; result.fingerprint = nil
        result.message = "已取消〈\(previous.title)〉\(previous.when)。"
            + (current.partOfSeries ? "仅取消了重复日程的这一次。" : "可在近期记录中恢复。")
        return result
    }
    private func saveEvent(_ receipt: OperationReceipt, allDayReminder: AllDayReminder) throws -> OperationReceipt {
        let draft = receipt.draft
        if let target = draft.overwrites, let existing = overwritable(target) {
            return try overwriteEvent(receipt, existing: existing, allDayReminder: allDayReminder)
        }
        let interval = try Temporal.interval(draft.event)
        let target = try calendar(draft.calendarID)
        let event = EKEvent(eventStore: store)
        event.calendar = target; event.title = draft.event.title
        Self.applyTime(interval: interval, allDay: draft.event.allDay, timeZone: draft.event.timeZone, to: event)
        if draft.event.isPointReminder { event.availability = .free }
        event.location = draft.event.location
        event.notes = Self.calendarNotes(draft.event, marker: receipt.marker)
        for alarm in try Self.alarms(draft.event, start: interval.start, allDayReminder: allDayReminder, absolute: false) {
            event.addAlarm(alarm)
        }
        let recurrence = draft.event.recurrence
        if let recurrence { event.recurrenceRules = [try Self.rule(recurrence, timeZone: draft.event.timeZone)] }
        let intendedAlarms = alarmValues(event.alarms)
        // A new series must be saved across its future occurrences, not just the first one.
        try store.save(event, span: recurrence == nil ? .thisEvent : .futureEvents, commit: true)
        var result = receipt
        result.eventID = event.eventIdentifier
        let fetched = try? find(result)
        let verified = fetched?.count == 1 ? fetched?.first : nil
        result.readBack = verified != nil
        let confirmed = verified ?? event
        result.eventID = confirmed.eventIdentifier ?? result.eventID
        result.status = "saved"; result.fingerprint = fingerprint(confirmed)
        let actualAlarms = alarmValues(confirmed.alarms)
        result.message = actualAlarms == intendedAlarms ? "已保存，iCloud 同步由系统完成。" : "已保存，但系统调整了提醒，请在日历中核对。"
        if actualAlarms != intendedAlarms { result.warning = result.message }
        if let recurrence { result.message += "（\(recurrence.label)）" }
        return result
    }
    /// A task written to Reminders stays until it is ticked off, which a calendar event cannot do.
    private func saveReminder(_ receipt: OperationReceipt, allDayReminder: AllDayReminder) throws -> OperationReceipt {
        let draft = receipt.draft
        let interval = try Temporal.interval(draft.event)
        let list = try calendar(draft.calendarID, reminders: true)
        let reminder = EKReminder(eventStore: store)
        reminder.calendar = list; reminder.title = draft.event.title
        reminder.notes = draft.event.notes + (draft.event.notes.isEmpty ? "" : "\n\n") + receipt.marker
        try Self.applyReminderTime(draft.event, start: interval.start, to: reminder)
        // Reminders notify from an absolute date; a due date on its own stays silent.
        for alarm in try Self.alarms(draft.event, start: interval.start, allDayReminder: allDayReminder, absolute: true) {
            reminder.addAlarm(alarm)
        }
        let recurrence = draft.event.recurrence
        if let recurrence { reminder.recurrenceRules = [try Self.rule(recurrence, timeZone: draft.event.timeZone)] }
        let intendedAlarms = alarmValues(reminder.alarms)
        try store.save(reminder, commit: true)
        var result = receipt
        result.eventID = reminder.calendarItemIdentifier
        let fetched = store.calendarItem(withIdentifier: reminder.calendarItemIdentifier) as? EKReminder
        let verified = fetched?.notes?.contains(receipt.marker) == true ? fetched : nil
        result.readBack = verified != nil
        let confirmed = verified ?? reminder
        result.eventID = confirmed.calendarItemIdentifier
        result.status = "saved"; result.fingerprint = fingerprint(confirmed)
        let actualAlarms = alarmValues(confirmed.alarms)
        result.message = actualAlarms == intendedAlarms ? "已加入提醒事项，完成后可直接勾掉。" : "已加入提醒事项，但系统调整了提醒，请在提醒事项中核对。"
        if actualAlarms != intendedAlarms { result.warning = result.message }
        if let recurrence { result.message += "（\(recurrence.label)）" }
        return result
    }
    static func calendarNotes(_ event: ExtractedEvent, marker: String) -> String {
        [event.notes, event.plannedSummary ?? "", marker].filter { !$0.isEmpty }.joined(separator: "\n\n")
    }

    static func applyReminderTime(_ event: ExtractedEvent, start: Date, to reminder: EKReminder) throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: event.timeZone) ?? .current
        let date: Set<Calendar.Component> = [.calendar, .year, .month, .day]
        let timed = date.union([.hour, .minute, .timeZone])
        let plan = try event.plannedLocal.map { try Temporal.parse($0, timeZone: event.timeZone, allDay: false) }
        // Assigning the due date can copy it into an empty start. Apply the independent plan last.
        reminder.dueDateComponents = calendar.dateComponents(event.allDay ? date : timed, from: start)
        reminder.startDateComponents = plan.map { calendar.dateComponents(timed, from: $0) }
    }

    static func alarms(_ event: ExtractedEvent, start: Date, allDayReminder: AllDayReminder, absolute: Bool) throws -> [EKAlarm] {
        var result: [EKAlarm] = []
        let fixed = try event.remindAtLocal.map { try Temporal.parse($0, timeZone: event.timeZone, allDay: false) }
        if let fixed { result.append(EKAlarm(absoluteDate: fixed)) }
        if event.allDay && event.explicitReminder != true {
            if event.reminderMinutes != nil,
               let date = try Temporal.allDayAlarm(start: start, timeZone: event.timeZone, reminder: allDayReminder), date != fixed {
                result.append(EKAlarm(absoluteDate: date))
            }
        } else {
            for minutes in event.allReminderMinutes {
                let offset = -Double(minutes) * 60
                let date = start.addingTimeInterval(offset)
                if date != fixed { result.append(absolute ? EKAlarm(absoluteDate: date) : EKAlarm(relativeOffset: offset)) }
            }
        }
        return result
    }
    static func rule(_ recurrence: Recurrence, timeZone: String) throws -> EKRecurrenceRule {
        var end: EKRecurrenceEnd?
        if let until = recurrence.until {
            // The end date is inclusive for the user, so the series may still fire on that day.
            let day = try Temporal.parse(until, timeZone: timeZone, allDay: true)
            end = EKRecurrenceEnd(end: day.addingTimeInterval(86399))
        } else if let count = recurrence.count {
            end = EKRecurrenceEnd(occurrenceCount: count)
        }
        let days = recurrence.gregorianWeekdays.compactMap { EKWeekday(rawValue: $0) }.map { EKRecurrenceDayOfWeek($0) }
        switch recurrence.rule {
        case .daily:
            return EKRecurrenceRule(recurrenceWith: .daily, interval: 1, end: end)
        case .monthly:
            return EKRecurrenceRule(recurrenceWith: .monthly, interval: 1, end: end)
        case .yearly:
            return EKRecurrenceRule(recurrenceWith: .yearly, interval: 1, end: end)
        case .weekdays, .weekly, .biweekly:
            return EKRecurrenceRule(recurrenceWith: .weekly, interval: recurrence.rule == .biweekly ? 2 : 1,
                                    daysOfTheWeek: days.isEmpty ? nil : days, daysOfTheMonth: nil, monthsOfTheYear: nil,
                                    weeksOfTheYear: nil, daysOfTheYear: nil, setPositions: nil, end: end)
        }
    }
    /// A crash after EventKit accepted a reminder may leave only its operation marker.
    /// Fetch within the original list and return identifiers only. Never infer identity from a title.
    private func reminderIDs(for receipt: OperationReceipt) async throws -> [String] {
        if let id = receipt.eventID, let reminder = store.calendarItem(withIdentifier: id) as? EKReminder,
           reminder.notes?.contains(receipt.marker) == true { return [id] }
        guard let list = store.calendar(withIdentifier: receipt.draft.calendarID),
              list.allowedEntityTypes.contains(.reminder) else {
            throw AppError("无法读取原提醒事项清单，请在提醒事项中核对。")
        }
        let predicate = store.predicateForReminders(in: [list])
        let marker = receipt.marker
        return try await withCheckedThrowingContinuation { continuation in
            store.fetchReminders(matching: predicate) { items in
                guard let items else {
                    continuation.resume(throwing: AppError("暂时无法读取提醒事项，未重新写入。"))
                    return
                }
                let matches = items.lazy.filter { $0.notes?.contains(marker) == true }.prefix(2)
                continuation.resume(returning: matches.map(\.calendarItemIdentifier))
            }
        }
    }

    static func readBackResult(_ receipt: OperationReceipt, matchingIDs: [String]) -> OperationReceipt {
        var result = receipt
        let target = receipt.draft.usesReminders ? "提醒事项" : "日历"
        if matchingIDs.count == 1, let id = matchingIDs.first {
            result.readBack = true
            result.eventID = id
            result.message = "已在\(target)找到这项记录。"
            if receipt.status != "saved" {
                result.status = "saved"
                result.fingerprint = nil
                result.message = "已在\(target)找到这项记录。恢复前的修改无法核实，请在系统中调整。"
            }
        } else if receipt.status != "saved" {
            result.status = "uncertain"
            result.message = matchingIDs.isEmpty
                ? "暂未在\(target)找到，可能仍在同步。请勿重复提交。"
                : "在\(target)发现多个相同标记，请在系统中核对。"
        }
        return result
    }

    func reconcile(_ receipt: OperationReceipt) async throws -> OperationReceipt {
        guard receipt.draft.intent == .add, ["prepared", "uncertain", "saved"].contains(receipt.status) else { return receipt }
        if receipt.draft.usesReminders {
            guard hasReminderAccess else { throw AppError("需要提醒事项权限才能核对写入结果。") }
            let ids = try await reminderIDs(for: receipt)
            return Self.readBackResult(receipt, matchingIDs: ids)
        }
        let events = try find(receipt)
        return Self.readBackResult(receipt, matchingIDs: events.compactMap(\.eventIdentifier))
    }
    func reschedule(_ receipt: OperationReceipt, event updatedEvent: ExtractedEvent, allDayReminder: AllDayReminder) throws -> OperationReceipt {
        do { return try applyReschedule(receipt, event: updatedEvent, allDayReminder: allDayReminder) }
        catch let error as AppError { throw CalendarRejection(message: error.localizedDescription) }
    }

    private func applyReschedule(_ receipt: OperationReceipt, event updatedEvent: ExtractedEvent, allDayReminder: AllDayReminder) throws -> OperationReceipt {
        guard receipt.status == "saved", receipt.draft.intent == .add,
              let originalFingerprint = receipt.fingerprint else {
            throw AppError("这条记录无法直接改时间，请在系统日历处理。")
        }
        let allDay = updatedEvent.allDay
        if let error = updatedEvent.independentTimeErrors.first { throw AppError(error) }
        let interval = try Temporal.interval(updatedEvent)
        var result = receipt
        result.draft.event = updatedEvent
        result.warning = nil

        if receipt.draft.usesReminders {
            guard hasReminderAccess else { throw AppError("需要提醒事项权限。") }
            guard let id = receipt.eventID, let reminder = store.calendarItem(withIdentifier: id) as? EKReminder,
                  reminder.notes?.contains(receipt.marker) == true, fingerprint(reminder) == originalFingerprint else {
                throw AppError("这条待办已被修改、完成或删除，无法从这里改时间。")
            }
            _ = try calendar(reminder.calendar.calendarIdentifier, reminders: true)
            let requestedAlarms = try Self.alarms(updatedEvent, start: interval.start, allDayReminder: allDayReminder, absolute: true)
            try Self.applyReminderTime(updatedEvent, start: interval.start, to: reminder)
            for existingAlarm in reminder.alarms ?? [] { reminder.removeAlarm(existingAlarm) }
            for alarm in requestedAlarms {
                reminder.addAlarm(alarm)
            }
            try store.save(reminder, commit: true)
            let saved = store.calendarItem(withIdentifier: reminder.calendarItemIdentifier) as? EKReminder
            result.readBack = saved?.notes?.contains(receipt.marker) == true
            result.fingerprint = fingerprint(result.readBack == true ? (saved ?? reminder) : reminder)
            result.message = "已调整时间，并更新到提醒事项。"
            if let saved, alarmValues(saved.alarms) != alarmValues(requestedAlarms) { result.warning = "已保存，但系统调整了提醒。请在提醒事项中核对。" }
            return result
        }

        guard hasAccess else { throw AppError("需要日历权限。") }
        let matches = try find(receipt)
        let series = receipt.draft.event.recurrence != nil
        guard matches.count == 1, let event = matches.first, event.hasRecurrenceRules == series,
              fingerprint(event) == originalFingerprint else {
            throw AppError("事件已被修改、删除或无法唯一定位，无法从这里改时间。")
        }
        _ = try calendar(event.calendar.calendarIdentifier)
        let requestedAlarms = try Self.alarms(updatedEvent, start: interval.start, allDayReminder: allDayReminder, absolute: false)
        Self.applyTime(interval: interval, allDay: allDay, timeZone: updatedEvent.timeZone, to: event)
        if updatedEvent.plannedLocal != receipt.draft.event.plannedLocal {
            event.notes = Self.calendarNotes(updatedEvent, marker: receipt.marker)
        }
        event.availability = updatedEvent.isPointReminder ? .free : .busy
        for existingAlarm in event.alarms ?? [] { event.removeAlarm(existingAlarm) }
        for alarm in requestedAlarms {
            event.addAlarm(alarm)
        }
        try store.save(event, span: series ? .futureEvents : .thisEvent, commit: true)
        let fetched = event.eventIdentifier.flatMap { store.event(withIdentifier: $0) }
        result.readBack = fetched?.notes?.contains(receipt.marker) == true
        let saved = result.readBack == true ? (fetched ?? event) : event
        result.eventID = saved.eventIdentifier ?? result.eventID
        result.fingerprint = fingerprint(saved)
        result.message = "已调整时间，iCloud 同步由系统完成。"
        if alarmValues(saved.alarms) != alarmValues(requestedAlarms) { result.warning = "已保存，但系统调整了提醒。请在日历中核对。" }
        return result
    }
    func undo(_ receipt: OperationReceipt) throws -> OperationReceipt {
        guard receipt.status == "saved" else { throw AppError("这条记录无法安全自动撤销，请在系统日历处理。") }
        switch receipt.draft.intent {
        case .update: return try undoUpdate(receipt)
        case .cancel: return try undoCancel(receipt)
        case .add: break
        }
        if receipt.previous != nil, !receipt.draft.usesReminders { return try undoOverwrite(receipt) }
        guard let originalFingerprint = receipt.fingerprint else { throw AppError("这条记录无法安全自动撤销，请在系统日历处理。") }
        if receipt.draft.usesReminders {
            guard hasReminderAccess else { throw AppError("需要提醒事项权限。") }
            guard let id = receipt.eventID, let saved = store.calendarItem(withIdentifier: id) as? EKReminder,
                  saved.notes?.contains(receipt.marker) == true, fingerprint(saved) == originalFingerprint else {
                throw AppError("这条待办已被修改、完成或删除，已停止撤销。")
            }
            _ = try calendar(saved.calendar.calendarIdentifier, reminders: true)
            try store.remove(saved, commit: true)
            var result = receipt; result.status = "undone"; result.message = "已撤销本应用创建且未被修改的待办。"
            return result
        }
        let matches = try find(receipt)
        let series = receipt.draft.event.recurrence != nil
        guard matches.count == 1, let event = matches.first, event.hasRecurrenceRules == series,
              fingerprint(event) == originalFingerprint else { throw AppError("事件已被修改、删除或无法唯一定位，已停止撤销。") }
        _ = try calendar(event.calendar.calendarIdentifier)
        // Removing a series we created takes its future occurrences with it.
        try store.remove(event, span: series ? .futureEvents : .thisEvent, commit: true)
        var result = receipt; result.status = "undone"
        result.message = series ? "已撤销本应用创建的整个重复日程。" : "已撤销本应用创建且未被修改的事件。"
        return result
    }
    /// Puts an overwritten event back, but only if it is still exactly as this app left it.
    private func undoOverwrite(_ receipt: OperationReceipt) throws -> OperationReceipt {
        guard hasAccess else { throw AppError("需要日历权限。") }
        guard let previous = receipt.previous, let fingerprint = receipt.fingerprint else {
            throw AppError("没有保留覆盖前的内容，无法恢复。")
        }
        let matches = try find(receipt)
        guard matches.count == 1, let event = matches.first, !event.hasRecurrenceRules,
              self.fingerprint(event) == fingerprint else { throw AppError("这条日程在覆盖之后又被改动过，已停止恢复。") }
        _ = try calendar(event.calendar.calendarIdentifier)
        event.title = previous.title
        event.startDate = try Temporal.parse(previous.startLocal, timeZone: previous.timeZone, allDay: previous.allDay)
        event.endDate = try Temporal.parse(previous.endLocal, timeZone: previous.timeZone, allDay: previous.allDay)
        event.isAllDay = previous.allDay
        event.timeZone = previous.allDay ? nil : TimeZone(identifier: previous.timeZone)
        event.location = previous.location.isEmpty ? nil : previous.location
        event.notes = previous.notes.isEmpty ? nil : previous.notes
        if let raw = previous.availability, let value = EKEventAvailability(rawValue: raw) { event.availability = value }
        if let alarms = previous.alarms {
            for alarm in event.alarms ?? [] { event.removeAlarm(alarm) }
            for value in alarms { if let alarm = Self.alarm(from: value) { event.addAlarm(alarm) } }
        }
        try store.save(event, span: .thisEvent, commit: true)
        var result = receipt; result.status = "undone"
        result.message = "已把〈\(previous.title)〉恢复为覆盖前的内容（\(previous.when)）。"
        return result
    }
    static func alarm(from value: String) -> EKAlarm? {
        let parts = value.split(separator: ":", maxSplits: 1)
        guard parts.count == 2, let number = Double(parts[1]) else { return nil }
        switch parts[0] {
        case "absolute": return EKAlarm(absoluteDate: Date(timeIntervalSince1970: number))
        case "relative": return EKAlarm(relativeOffset: number)
        default: return nil
        }
    }
    /// Puts a moved event back, but only if it is still exactly where this app left it.
    private func undoUpdate(_ receipt: OperationReceipt) throws -> OperationReceipt {
        guard hasAccess else { throw AppError("需要日历权限。") }
        guard let previous = receipt.previous, let id = receipt.eventID, let fingerprint = receipt.fingerprint,
              let event = store.event(withIdentifier: id), event.status != .canceled else {
            throw AppError("找不到被修改的日程，已停止撤销。")
        }
        guard self.fingerprint(event) == fingerprint else { throw AppError("这条日程在修改之后又被改动过，已停止撤销。") }
        _ = try calendar(event.calendar.calendarIdentifier)
        event.startDate = try Temporal.parse(previous.startLocal, timeZone: previous.timeZone, allDay: previous.allDay)
        event.endDate = try Temporal.parse(previous.endLocal, timeZone: previous.timeZone, allDay: previous.allDay)
        event.isAllDay = previous.allDay
        event.timeZone = TimeZone(identifier: previous.timeZone)
        event.location = previous.location.isEmpty ? nil : previous.location
        try store.save(event, span: .thisEvent, commit: true)
        var result = receipt; result.status = "undone"
        result.message = "已把〈\(previous.title)〉改回 \(previous.when)。"
        return result
    }
    /// Recreates a cancelled event from the snapshot taken before it was removed.
    private func undoCancel(_ receipt: OperationReceipt) throws -> OperationReceipt {
        guard hasAccess else { throw AppError("需要日历权限。") }
        guard let previous = receipt.previous else { throw AppError("没有保留原日程内容，无法恢复。") }
        guard !previous.partOfSeries else { throw AppError("重复日程的单次取消无法在这里恢复，请在系统日历处理。") }
        if let id = receipt.eventID, let existing = store.event(withIdentifier: id), existing.status != .canceled {
            throw AppError("这条日程已经存在，无需恢复。")
        }
        let target = try calendar(previous.calendarID)
        let event = EKEvent(eventStore: store)
        event.calendar = target; event.title = previous.title
        event.startDate = try Temporal.parse(previous.startLocal, timeZone: previous.timeZone, allDay: previous.allDay)
        event.endDate = try Temporal.parse(previous.endLocal, timeZone: previous.timeZone, allDay: previous.allDay)
        event.isAllDay = previous.allDay
        event.timeZone = TimeZone(identifier: previous.timeZone)
        event.location = previous.location.isEmpty ? nil : previous.location
        event.notes = previous.notes.isEmpty ? nil : previous.notes
        try store.save(event, span: .thisEvent, commit: true)
        var result = receipt; result.status = "undone"; result.eventID = event.eventIdentifier
        // The restored event is a new entry: alarms and invitees from the original are not recreated.
        result.message = "已按取消前的内容重新建立〈\(previous.title)〉\(previous.when)；提醒等其他设置需要自行核对。"
        return result
    }
    private func find(_ receipt: OperationReceipt) throws -> [EKEvent] {
        guard hasAccess else { throw AppError("需要日历权限。") }
        if let id = receipt.eventID, let event = store.event(withIdentifier: id), event.notes?.contains(receipt.marker) == true { return [event] }
        let interval = try Temporal.interval(receipt.draft.event)
        let predicate = store.predicateForEvents(withStart: interval.start.addingTimeInterval(-86400), end: interval.end.addingTimeInterval(86400), calendars: nil)
        return store.events(matching: predicate).filter { $0.notes?.contains(receipt.marker) == true }
    }
    private func fingerprint(_ event: EKEvent) -> String {
        let values: [String] = [event.calendar.calendarIdentifier, event.title ?? "", String(event.startDate.timeIntervalSince1970),
                               String(event.endDate.timeIntervalSince1970), String(event.isAllDay), event.timeZone?.identifier ?? "",
                               event.location ?? "", event.notes ?? "", event.url?.absoluteString ?? "",
                               String(event.availability.rawValue), String(event.hasRecurrenceRules),
                               String(describing: event.lastModifiedDate),
                               alarmValues(event.alarms).joined(separator: ",")]
        return digest(values)
    }
    private func fingerprint(_ reminder: EKReminder) -> String {
        var values: [String] = [reminder.calendar.calendarIdentifier, reminder.title ?? "",
                               String(describing: reminder.dueDateComponents), String(reminder.isCompleted),
                               reminder.notes ?? "", reminder.url?.absoluteString ?? "",
                               String(reminder.hasRecurrenceRules), String(describing: reminder.lastModifiedDate),
                               alarmValues(reminder.alarms).joined(separator: ",")]
        if let plan = reminder.startDateComponents { values.append(String(describing: plan)) }
        return digest(values)
    }
    private func digest(_ values: [String]) -> String {
        let data = (try? JSONEncoder().encode(values)) ?? Data()
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
    private func alarmValues(_ alarms: [EKAlarm]?) -> [String] {
        (alarms ?? []).map { alarm in
            if let date = alarm.absoluteDate { return "absolute:\(Int(round(date.timeIntervalSince1970)))" }
            return "relative:\(Int(round(alarm.relativeOffset)))"
        }.sorted()
    }
}
