import AppKit
import SwiftUI
import SchedulerCore

struct WriteNotice {
    let batchID: UUID
    let title: String
    let detail: String
    let reminder: String?

    init?(_ items: [OperationReceipt]) {
        guard let first = items.first, items.allSatisfy({
            $0.batchID == first.batchID && $0.status == "saved" && $0.draft.intent == .add
        }) else { return nil }
        batchID = first.batchID
        let tasks = items.filter { $0.draft.usesReminders }.count
        if items.count == 1 {
            title = tasks == 1 ? "已加入提醒事项" : "已写入日历"
            let event = first.draft.event
            let time = event.startLocal.map { String($0.prefix(16)).replacingOccurrences(of: "T", with: " ") } ?? ""
            detail = (event.isDeadline == true ? "截止 " : "") + time + (event.allDay ? " 全天" : "") + " · " + event.title
            reminder = event.reminderSummary
        } else {
            reminder = nil
            title = "已添加 \(items.count) 项"
            detail = "日历 \(items.count - tasks) 项 · 提醒事项 \(tasks) 项"
        }
    }
}

struct WriteNoticeView: View {
    let notice: WriteNotice
    let open: () -> Void
    var body: some View {
        Button(action: open) {
            HStack(spacing: 12) {
                Image(systemName: "checkmark.circle.fill").font(.title).foregroundStyle(.green)
                VStack(alignment: .leading, spacing: 4) {
                    Text(notice.title).font(.headline)
                    Text(notice.detail).font(.caption).lineLimit(1)
                    if let reminder = notice.reminder {
                        Text(reminder).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer(minLength: 2)
                Text("查看").font(.caption).foregroundStyle(Color.accentColor)
            }
            .padding(.horizontal, 16).frame(width: 360, height: 82)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
            .contentShape(Rectangle())
        }.buttonStyle(.plain)
    }
}

/// A notice can outlive its capture session. This sheet leaves the new input, its
/// keyboard handling and its extraction task intact.
struct ReceiptInspector: View {
    @ObservedObject var model: AppModel
    let batchID: UUID

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("刚才的写入结果", systemImage: "checkmark.circle").font(.headline)
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(model.receipts.filter { $0.batchID == batchID }) { receipt in
                        let event = receipt.draft.event
                        VStack(alignment: .leading, spacing: 6) {
                            Text(event.title).font(.headline)
                            Text((event.isDeadline == true ? "截止 " : "") + ExtractedEvent.shortTime(event.startLocal ?? "") + " · " + model.destinationName(receipt.draft))
                            if let plan = event.plannedSummary { Text(plan) }
                            Text(event.reminderSummary)
                            if let note = event.timingNote { Text(note).foregroundStyle(.secondary) }
                            Text(receipt.status == "saved" ? (receipt.readBack == true ? "已读回" : "系统已保存") : receipt.message)
                                .foregroundStyle(.secondary)
                            if let warning = receipt.warning { Text(warning).foregroundStyle(.orange) }
                        }.font(.callout).padding(12).frame(maxWidth: .infinity, alignment: .leading).appCard()
                    }
                }
            }
            HStack {
                Text("当前输入会保留，稍后可从近期记录调整。").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("返回") { model.inspectingBatchID = nil }.keyboardShortcut(.defaultAction)
            }
        }.padding(18).frame(width: 460, height: 324)
            .background(Color(nsColor: .windowBackgroundColor))
    }
}

/// A floating receipt never becomes the key window. Only a deliberate click opens the editor.
@MainActor
final class WriteNoticePanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    private var expiration: Task<Void, Never>?

    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 360, height: 82),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        level = .floating
        hidesOnDeactivate = false
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .transient, .ignoresCycle]
    }

    func present(_ notice: WriteNotice, open: @escaping () -> Void) {
        dismiss()
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main else { return }
        let visible = screen.visibleFrame
        setFrameTopLeftPoint(NSPoint(x: visible.maxX - frame.width - 16, y: visible.maxY - 16))
        contentView = NSHostingView(rootView: WriteNoticeView(notice: notice) { [weak self] in
            self?.dismiss()
            open()
        })
        orderFrontRegardless()
        expiration = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            self?.dismiss()
        }
    }

    func dismiss() {
        expiration?.cancel()
        expiration = nil
        orderOut(nil)
        contentView = nil
    }
}
