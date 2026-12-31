import Foundation

/// Keep the user's ordinary lead for late submissions and subsequent moves.
/// The actual alarm remains a single relative offset, including for a series.
public struct DayPartReminder: Codable, Equatable, Sendable {
    public let fallbackMinutes: Int
    let startMinute: Int
    let slot: TimeSlot
    public let scheduledMinute: Int?

    static func slot(for minute: Int, part: DayPart?) -> TimeSlot {
        // At the edges, prefer "下午六点" or "傍晚五点" to a clock-only guess.
        if part == .noon, TimeSlot.noon.range.contains(minute) { return .morning }
        if part == .afternoon, TimeSlot.afternoon.range.contains(minute) { return .morning }
        if part == .evening, TimeSlot.evening.range.contains(minute) { return .noon }
        if minute >= 18 * 60 { return .noon }
        if minute >= 12 * 60 { return .morning }
        return .earlyMorning
    }
}

extension ExtractedEvent {
    public var isAppointment: Bool {
        intent == .add && !allDay && !isTask && isDeadline != true && title != "日程提醒" && title != "提醒"
    }

    private var usesDefaultAlarm: Bool {
        explicitReminder != true && reminderMinutes != nil && remindAtLocal == nil && (extraReminderMinutes ?? []).isEmpty
    }

    /// Only newly resolved appointments can opt into this policy. Legacy drafts and
    /// manually edited reminders must not be reinterpreted when they are reopened.
    mutating func inferDayPartReminder(now: Date, preferences: TimePreferences, part: DayPart?) {
        guard preferences.useDayPartReminders, isAppointment, usesDefaultAlarm,
              let lead = dayPartReminder?.fallbackMinutes ?? reminderMinutes,
              (1...10080).contains(lead), let startLocal,
              let start = try? Temporal.parse(startLocal, timeZone: timeZone, allDay: false),
              let zone = TimeZone(identifier: timeZone) else { return }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let minute = calendar.component(.hour, from: start) * 60 + calendar.component(.minute, from: start)
        let slot: TimeSlot
        if let previous = dayPartReminder, previous.startMinute == minute, part == nil {
            slot = previous.slot
        } else {
            let meal: DayPart? = inferredSlot == .dinner ? .evening : inferredSlot == .lunch ? .noon : nil
            slot = DayPartReminder.slot(for: minute, part: part ?? meal)
        }
        let target = preferences.minutes(for: slot)
        let stamp = String(startLocal.prefix(10)) + "T" + TimePreferences.clock(target) + ":00"
        let scheduled: Int?
        if target < minute, let alert = try? Temporal.parse(stamp, timeZone: timeZone, allDay: false),
           alert > now, alert < start {
            reminderMinutes = Int(start.timeIntervalSince(alert) / 60)
            scheduled = target
        } else {
            reminderMinutes = start.addingTimeInterval(-Double(lead) * 60) > now ? lead : 0
            scheduled = nil
        }
        dayPartReminder = DayPartReminder(fallbackMinutes: lead, startMinute: minute, slot: slot, scheduledMinute: scheduled)
    }

    /// Recalculate only an existing automatic choice. If a user has taken control
    /// of the alarm, retire the local policy without modifying the new choice.
    public mutating func refreshDayPartReminder(now: Date, preferences: TimePreferences, part: DayPart? = nil,
                                               onlyIfExpired: Bool = false) {
        guard let rule = dayPartReminder else { return }
        guard usesDefaultAlarm else {
            dayPartReminder = nil
            return
        }
        if onlyIfExpired, let startLocal, let lead = reminderMinutes,
           let start = try? Temporal.parse(startLocal, timeZone: timeZone, allDay: false),
           start.addingTimeInterval(-Double(lead) * 60) > now { return }
        guard isAppointment, preferences.useDayPartReminders else {
            reminderMinutes = rule.fallbackMinutes
            dayPartReminder = nil
            return
        }
        inferDayPartReminder(now: now, preferences: preferences, part: part)
    }
}
