import SwiftUI
import SchedulerCore

struct AdjustmentView: View {
    @ObservedObject var model: AppModel
    private var ready: Bool {
        model.adjustments.contains { $0.id == model.adjustmentID && $0.proposed != nil }
    }
    private func summary(_ event: ExtractedEvent) -> String {
        let start = (event.isDeadline == true ? "截止 " : "") + ExtractedEvent.shortTime(event.startLocal ?? "")
        let end = event.endLocal.map { value in
            value.prefix(10) == event.startLocal?.prefix(10) ? " – " + String(value.dropFirst(11).prefix(5)) : " – " + ExtractedEvent.shortTime(value)
        } ?? ""
        return [start + end, event.plannedSummary, event.reminderSummary].compactMap { $0 }.joined(separator: " · ")
    }
    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text("“\(model.text)”").font(.headline).textSelection(.enabled)
                    Text(model.adjustments.count > 1 ? "这批有多项安排，选择要改的那一项。" : "根据最近 30 分钟的本机记录找到以下安排。")
                        .font(.caption).foregroundStyle(.secondary)
                    ForEach(model.adjustments) { item in
                        let selected = model.adjustmentID == item.id
                        Button { model.adjustmentID = item.id } label: {
                            VStack(alignment: .leading, spacing: 10) {
                                HStack {
                                    if model.adjustments.count > 1 {
                                        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                            .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                                    }
                                    Text(item.receipt.draft.event.title).font(.headline)
                                    Spacer()
                                    Text(item.receipt.draft.usesReminders ? "提醒事项" : "日历").font(.caption).foregroundStyle(.secondary)
                                }
                                Label(summary(item.receipt.draft.event), systemImage: "clock").foregroundStyle(.secondary)
                                if let proposed = item.proposed {
                                    Label(summary(proposed), systemImage: "arrow.turn.down.right").foregroundStyle(Color.accentColor)
                                } else if let problem = item.problem {
                                    Text(problem).foregroundStyle(.orange)
                                }
                            }.padding(14).frame(maxWidth: .infinity, alignment: .leading)
                                .appCard(border: selected ? Color.accentColor.opacity(0.6) : AppStyle.border)
                                .contentShape(Rectangle())
                        }.buttonStyle(.plain).disabled(item.proposed == nil)
                    }
                }.padding(.horizontal, 16).padding(.bottom, 14)
            }
            Divider()
            HStack {
                Text("确认后修改原记录，不会另加一条。").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("返回") { model.returnToInput() }
                Button("确认调整") { model.confirmAdjustment() }
                    .buttonStyle(.borderedProminent).disabled(!ready || model.writing)
            }.padding(14).background(AppStyle.surface)
        }
    }
}
