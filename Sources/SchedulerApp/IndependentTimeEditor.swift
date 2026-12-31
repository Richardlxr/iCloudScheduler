import SwiftUI
import SchedulerCore

/// Shared by unsaved drafts and saved receipts. Toggling an absolute reminder does
/// not alter the deadline. Explicit relative alarms can coexist with it.
struct IndependentTimeEditor: View {
    @Binding var event: ExtractedEvent
    let anchor: Date
    let preferences: TimePreferences

    private var preview: ExtractedEvent {
        var item = event
        if item.dayPartReminder != nil {
            item.startLocal = Temporal.format(anchor, timeZone: event.timeZone, allDay: event.allDay)
            item.refreshDayPartReminder(now: Date(), preferences: preferences)
        }
        return item
    }

    private func chooseRelativeAlarm(_ minutes: Int?) {
        event.dayPartReminder = nil
        event.reminderMinutes = minutes
        event.extraReminderMinutes = []
        event.explicitReminder = !event.allDay || minutes == nil
    }

    var body: some View {
        let item = preview
        VStack(alignment: .leading, spacing: 9) {
            if event.isDeadline == true || event.plannedLocal != nil {
                dateRow("计划执行", path: \.plannedLocal, offset: -3600)
            }
            dateRow("指定时刻提醒", path: \.remindAtLocal,
                    offset: item.dayPartReminder == nil ? -1800 : -Double(item.reminderMinutes ?? 30) * 60)
            if let rule = item.dayPartReminder {
                HStack(spacing: 12) {
                    Label(item.reminderSummary, systemImage: "bell")
                    Button("自定义提前量") { chooseRelativeAlarm(rule.fallbackMinutes) }.buttonStyle(.link)
                    Button("不提醒") { chooseRelativeAlarm(nil) }.buttonStyle(.link)
                }
            } else {
                HStack {
                    Toggle(event.allDay && event.explicitReminder != true ? "全天提醒" : "相对提醒", isOn: Binding(
                        get: { event.reminderMinutes != nil },
                        set: { chooseRelativeAlarm($0 ? 0 : nil) }
                    ))
                    if event.reminderMinutes != nil {
                        if event.allDay && event.explicitReminder != true {
                            Text("按全天设置").foregroundStyle(.secondary)
                        } else {
                            TextField("分钟", value: Binding(get: { item.reminderMinutes ?? 0 }, set: {
                                event.dayPartReminder = nil
                                event.reminderMinutes = $0; event.explicitReminder = true
                            }), format: .number.grouping(.never)).frame(width: 64)
                            Text(event.isDeadline == true ? "分钟前，0 为截止时" : "分钟前，0 为开始时").foregroundStyle(.secondary)
                        }
                    }
                }
            }
            if let additional = event.extraReminderMinutes, !additional.isEmpty, event.reminderMinutes != nil {
                HStack {
                    Text("另提前 " + additional.map(String.init).joined(separator: "、") + " 分钟提醒")
                    Button("移除额外提醒") { event.extraReminderMinutes = []; event.explicitReminder = true }.buttonStyle(.link)
                }
            }
        }.font(.caption)
    }

    @ViewBuilder
    private func dateRow(_ title: String, path: WritableKeyPath<ExtractedEvent, String?>, offset: TimeInterval) -> some View {
        let value = event[keyPath: path]
        let current = value.flatMap { try? Temporal.parse($0, timeZone: event.timeZone, allDay: false) }
        let fallback = anchor.addingTimeInterval(offset)
        HStack {
            Toggle(title, isOn: Binding(get: { value != nil }, set: { enabled in
                event[keyPath: path] = enabled ? Temporal.format(fallback, timeZone: event.timeZone) : nil
                if path == \.remindAtLocal {
                    event.dayPartReminder = nil
                    if event.explicitReminder != true {
                        event.reminderMinutes = nil
                        event.extraReminderMinutes = []
                    }
                    event.explicitReminder = true
                }
            }))
            if value != nil {
                DatePicker(title, selection: Binding(
                    get: { current ?? fallback },
                    set: { event[keyPath: path] = Temporal.format($0, timeZone: event.timeZone) }
                ), displayedComponents: [.date, .hourAndMinute])
                .labelsHidden().accessibilityLabel(title)
                if current == nil { Text("请选择日期").foregroundStyle(.orange) }
            }
        }
    }
}
