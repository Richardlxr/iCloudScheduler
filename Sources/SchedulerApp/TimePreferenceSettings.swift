import SwiftUI
import SchedulerCore

struct TimePreferenceSettings: View {
    @ObservedObject var model: AppModel
    @ViewState private var confirmForget = false
    private var rules: TimePreferences { model.preferences.timePreferences }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("没说几点时按这里的习惯安排，写明钟点时以原话为准。开启「按时段提前提醒」后，早上、上午和中午的时间也用于当天的提醒。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            GroupBox("时段与安排") {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(TimeSlot.allCases, id: \.self) { slot in
                        if slot == .lunch { Divider() }
                        row(slot)
                    }
                }.padding(8)
            }
            GroupBox("从调整中学习") {
                VStack(alignment: .leading, spacing: 10) {
                    Toggle("在这台 Mac 上学习常用时间", isOn: Binding(
                        get: { rules.learningEnabled },
                        set: { enabled in model.changeTimePreferences { $0.learningEnabled = enabled } }
                    ))
                    Text("把同一类安排连续三次调到相同时间并保存后，下次就用这个时间。只计算当天手动改过的钟点，跳过截止时间、重复安排和你已设置的时段。")
                        .fixedSize(horizontal: false, vertical: true)
                    Text("每类最多保留三次调整的时间和操作编号，不保存标题或地点。关闭后停止学习和使用，手动设置仍然生效。")
                        .fixedSize(horizontal: false, vertical: true)
                    Button("忘记所有学习记录") { confirmForget = true }
                        .disabled(TimeSlot.allCases.allSatisfy { rules.sampleCount(for: $0) == 0 })
                        .confirmationDialog("忘记学习记录？手动设置的时间会保留。", isPresented: $confirmForget) {
                            Button("忘记", role: .destructive) { model.changeTimePreferences { $0.forgetAll() } }
                        }
                }.frame(maxWidth: .infinity, alignment: .leading).font(.caption).foregroundStyle(.secondary).padding(8)
            }
        }
    }

    private func row(_ slot: TimeSlot) -> some View {
        let count = rules.sampleCount(for: slot)
        let explicit = rules.override(for: slot) != nil
        let status = explicit ? "已设置" : rules.learned(for: slot) != nil ? "已学习" : "默认"
        return HStack(spacing: 10) {
            Text(slot.label).frame(width: 42, alignment: .leading)
            DatePicker(slot.label, selection: Binding(
                get: { time(rules.minutes(for: slot)) },
                set: { date in
                    let value = Int(date.timeIntervalSinceReferenceDate / 60)
                    model.changeTimePreferences { $0.set(value, for: slot) }
                }
            ), in: time(slot.range.lowerBound)...time(slot.range.upperBound), displayedComponents: .hourAndMinute)
            .environment(\.timeZone, TimeZone(secondsFromGMT: 0)!)
            .labelsHidden().accessibilityLabel(slot.label)
            Text(status + (count > 0 ? " · \(count) 次调整" : "")).font(.caption).foregroundStyle(.secondary)
            Spacer(minLength: 0)
            if explicit {
                Button("恢复自动") { model.changeTimePreferences { $0.set(nil, for: slot) } }.buttonStyle(.link)
            }
            if count > 0 {
                Button("忘记") { model.changeTimePreferences { $0.forget(slot) } }.buttonStyle(.link)
            }
        }
    }

    // The picker represents a clock, not a real calendar date. A fixed zone avoids DST gaps.
    private func time(_ minutes: Int) -> Date { Date(timeIntervalSinceReferenceDate: TimeInterval(minutes * 60)) }
}
