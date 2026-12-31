import Foundation

/// A small, anchored grammar for corrections. These commands never create an item.
public struct FollowUp: Equatable, Sendable {
    public enum Change: Equatable, Sendable {
        case move(String)
        case reminder(Int?)
    }

    public let subject: String?
    public let change: Change

    public init?(_ raw: String) {
        guard raw.count <= 70, !raw.contains("\n") else { return nil }
        let text = raw.filter { !$0.isWhitespace }
            .replacingOccurrences(of: #"^(?:哦对了|噢对了|对了|哦|那就|麻烦|请|帮我)[,，]?"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"^(?:把)?(?:刚才那条|上一条|刚才的|刚刚那个|这条|这个|那个)[,，]?"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"(?:吧|就行|好了|一下)?[。!！]*$"#, with: "", options: .regularExpression)
        if let lead = LocalClock.captures("^(?:改成|改为)?" + LocalClock.leadPattern + "(?:我)?$", in: text),
           let minutes = LocalClock.offsetMinutes(lead) {
            subject = nil; change = .reminder(minutes)
        } else if ["不用提醒", "不用提醒了", "不用提醒我", "不用提醒我了", "取消提醒", "别提醒我了", "不要提醒了", "不提醒"].contains(text) {
            subject = nil; change = .reminder(nil)
        } else if ["到点提醒我", "准时提醒我", "改成准时提醒", "开始时提醒我"].contains(text) {
            subject = nil; change = .reminder(0)
        } else {
            let instant = "(?:" + LocalClock.expression + "|" + LocalClock.partPattern + "(?:" + LocalClock.clockPattern + ")?|" + LocalClock.clockPattern + ")"
            let pattern = #"^(?:把)?([^，,。！？?！；;]{0,16}?)(?:改到|改在|改成|改为|挪到|换到|推迟到|提前到|改)("# + instant + ")$"
            guard let found = LocalClock.captures(pattern, in: text), !found[1].contains("不"), !found[1].contains("别") else { return nil }
            subject = found[1].isEmpty ? nil : found[1]
            change = .move(found[2])
        }
    }

    /// Restrict unqualified corrections to the latest batch, even if a newer
    /// operation failed. A stale or ambiguous context must not select an older event.
    public func candidates(in history: [OperationReceipt], now: Date) -> [OperationReceipt] {
        guard let latest = history.first else { return [] }
        return history.filter { receipt in
            let age = now.timeIntervalSince(receipt.createdAt)
            guard (0...1800).contains(age), receipt.status == "saved", receipt.draft.intent == .add,
                  receipt.fingerprint != nil, receipt.draft.event.recurrence == nil, !receipt.draft.event.allDay else { return false }
            if let subject {
                guard subject.count >= 2 else { return false }
                return receipt.draft.event.title.localizedCaseInsensitiveContains(subject)
            }
            return receipt.batchID == latest.batchID
        }
    }

    public func applying(to original: ExtractedEvent, now: Date, preferences: TimePreferences) throws -> ExtractedEvent {
        let interval = try Temporal.interval(original)
        guard interval.end > now, !original.allDay, original.recurrence == nil, original.intent == .add,
              let zone = TimeZone(identifier: original.timeZone) else { throw AppError("请打开原安排核对时间。") }
        var event = original
        switch change {
        case .reminder(let minutes):
            if let minutes, interval.start.addingTimeInterval(-Double(minutes) * 60) <= now {
                throw AppError("这个提醒时刻已经过去，请换一个时间。")
            }
            event.reminderMinutes = minutes
            event.remindAtLocal = nil
            event.extraReminderMinutes = []
            event.explicitReminder = true
            event.dayPartReminder = nil
        case .move(let phrase):
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = zone
            guard let parsed = LocalClock.parse(phrase, now: now, calendar: calendar, preferences: preferences,
                                                 deadline: original.isDeadline == true, relativeTo: interval.start) else {
                throw AppError("没有读懂新的时间，请写明上午或下午。")
            }
            let dateOnly = LocalClock.captures("^" + LocalClock.dayPattern + "$", in: phrase) != nil
                && !phrase.hasSuffix("晚") && !phrase.hasSuffix("早")
            let value = dateOnly ? String(parsed.value.prefix(10)) + String((original.startLocal ?? "").dropFirst(10)) : parsed.value
            let start = try Temporal.parse(value, timeZone: original.timeZone, allDay: false)
            guard start > now else { throw AppError("新时间已经过去，请核对日期。") }
            event.startLocal = value
            if !original.isPointReminder {
                event.endLocal = Temporal.format(start.addingTimeInterval(interval.duration), timeZone: event.timeZone)
            }
            event.refreshDayPartReminder(now: now, preferences: preferences, part: parsed.part)
        }
        if let error = event.independentTimeErrors.first { throw AppError(error) }
        guard event.startLocal != original.startLocal || event.remindAtLocal != original.remindAtLocal ||
              event.allReminderMinutes != original.allReminderMinutes else { throw AppError("原安排已经是这个设置。") }
        return event
    }
}
