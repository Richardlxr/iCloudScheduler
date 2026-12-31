import AppKit
import SwiftUI
import SchedulerCore

/// Exercise the shipping SwiftUI views in unshown windows. All key events are sent
/// directly to the test view; none are posted to a system event queue.
@MainActor
enum InterfaceChecks {
    private static func editor(in view: NSView) -> CaptureTextView? {
        if let input = view as? CaptureTextView { return input }
        for child in view.subviews {
            if let input = editor(in: child) { return input }
        }
        return nil
    }

    static func run() async -> Int32 {
        var passed = 0, failed = 0
        func check(_ name: String, _ value: Bool) {
            if value { passed += 1; print("PASS \(name)") } else { failed += 1; print("FAIL \(name)") }
        }
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("dist/validation/offscreen")
        let calendar = FixtureCalendar()
        var calls = 0
        let source = "周五之前交报告，明天晚上提醒我写"
        let event = ExtractedEvent(title: "提交报告", startLocal: "2035-06-21T23:59:00", timeZone: "Asia/Shanghai",
                                   reminderMinutes: nil, source: source, kind: "task", isDeadline: true,
                                   timingNote: "“周五之前”按前一天 23:59 截止。", plannedLocal: "2035-06-20T20:00:00",
                                   remindAtLocal: "2035-06-20T20:00:00")
        let model = AppModel(directory: root.appendingPathComponent(UUID().uuidString), calendar: calendar,
                             readKey: { _ in "fixture" }, extractor: { _, _, _, _, _, _ in
            calls += 1
            return Extraction(events: [event])
        }, integrateSystem: false)
        model.calendars = calendar.calendars(); model.calendarAuthorized = true
        model.remindersAuthorized = true; model.reminderLists = calendar.reminderLists()
        model.preferences.calendarID = "fixture-calendar"; model.preferences.reminderListID = "fixture-list"
        model.preferences.sendTasksToReminders = true
        model.preferences.confirmBeforeAdding = true
        model.preferences.runInBackground = false
        model.text = source
        var hides = 0
        model.hidePanel = { hides += 1 }
        func render<V: View>(_ name: String, _ content: V, width: CGFloat = 480, height: CGFloat,
                             interact: ((NSView) -> Void)? = nil) async {
            let rect = NSRect(x: 0, y: 0, width: width, height: height)
            let window = NSWindow(contentRect: rect, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: .aqua)
            let view = NSHostingView(rootView: content.environment(\.locale, Locale(identifier: "zh_CN")))
            view.sizingOptions = []
            window.contentView = view
            window.setContentSize(rect.size)
            view.layoutSubtreeIfNeeded()
            await Task.yield()
            view.layoutSubtreeIfNeeded()
            check("\(name) fits the panel and stays off screen", abs(view.bounds.width - width) < 1 && abs(view.bounds.height - height) < 1 && !window.isVisible)
            if CommandLine.arguments.contains("--snapshots") {
                do {
                    guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { throw AppError("No bitmap") }
                    view.cacheDisplay(in: view.bounds, to: rep)
                    guard let png = rep.representation(using: .png, properties: [:]) else { throw AppError("No PNG") }
                    try png.write(to: root.appendingPathComponent(name + ".png"), options: .atomic)
                    check("\(name) rendered", png.count > 1000)
                } catch { check("\(name) rendered", false) }
            }
            interact?(view)
            window.contentView = nil
            window.close()
        }
        func capture(_ name: String, interact: ((NSView) -> Void)? = nil) async {
            await render(name, CaptureView(model: model), height: model.panelHeight, interact: interact)
        }
        await capture("input") { view in
            guard let field = editor(in: view), let window = field.window else { check("find capture editor", false); return }
            check("editor contains original words", field.string == source)
            @MainActor func key(_ code: UInt16, _ modifiers: NSEvent.ModifierFlags = []) {
                guard let key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
                                                 windowNumber: window.windowNumber, context: nil, characters: "\r",
                                                 charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: code) else { return }
                field.keyDown(with: key)
            }
            key(53)
            check("Escape hides once and keeps text", hides == 1 && model.text == source)
            key(36, .command)
            key(36, .command)
            check("double submit enters one analysis", model.stage == .analyzing && model.isGenerating)
        }
        for _ in 0..<100 where model.isGenerating { try? await Task.sleep(for: .milliseconds(10)) }
        check("one extraction opens review without writing", calls == 1 && calendar.saveCount == 0 && model.stage == .review)
        await capture("review")
        model.editingID = model.drafts.first?.id
        await capture("editor")
        model.editingID = nil
        model.setReviewAside()
        await capture("pending")
        if let pending = model.pendingTexts.first { model.takePending(pending.id) }
        check("opening a pending draft does not repeat extraction", calls == 1 && model.stage == .review)
        model.writeSelected(dismissWhenClean: false)
        check("selected task writes once to the fixture list", calendar.saveCount == 1 && calendar.reminderSaveCount == 1 && model.stage == .receipt)
        await capture("receipt")
        if let notice = WriteNotice(model.batchReceipts) {
            check("floating receipt shows the cutoff, title and alarm", notice.detail.contains("截止") && notice.detail.contains(event.title)
                  && notice.reminder?.contains("20:00") == true)
            await render("notice", WriteNoticeView(notice: notice, open: {}), width: 360, height: 82)
            await render("inspector", ReceiptInspector(model: model, batchID: notice.batchID), width: 460, height: 324)
        } else { check("notice contains a saved batch", false) }
        model.setStage(.history)
        await capture("history")
        model.setStage(.input)
        model.text = "哦对了，提前两个小时提醒我"
        model.inputChanged()
        model.analyze()
        check("follow-up opens an offline review instead of a second addition", model.stage == .adjustment && calls == 1 && calendar.saveCount == 1)
        await capture("adjustment")
        model.returnToInput()
        model.text = "周五上午带上纸质材料"
        model.errorMessage = "本次请求超时，输入已保留。"
        await capture("failure")
        model.errorMessage = nil
        model.text = "小记：报名材料放在蓝色文件夹里。"
        model.inputChanged()
        model.analyze()
        check("an explicit note bypasses generation and scheduling", calls == 1 && calendar.saveCount == 1 && model.stage == .notes)
        await capture("notes")
        model.returnToInput()
        model.statusMessage = "网络已断开，90 秒内恢复后再试一次。"
        model.setStage(.analyzing)
        model.nextText = "下周三下午组会"
        await capture("queue")
        model.nextText = ""
        model.resetInput()
        model.preferences.timeZone = "Asia/Shanghai"
        let appointment = "明天下午去医院"
        if let visit = LocalCapture.recover(appointment, now: Date(), timeZone: model.preferences.timeZone, defaultReminder: 15) {
            model.text = appointment
            model.drafts = [Draft(event: visit, calendarID: "fixture-calendar")]
            model.setStage(.review)
            await capture("appointment-review")
            model.editingID = model.drafts.first?.id
            await capture("appointment-editor")
            model.editingID = nil
            model.writeSelected(dismissWhenClean: false)
            await capture("appointment-receipt")
            if let notice = WriteNotice(model.batchReceipts) {
                check("the notice shows the visit and an earlier clock with no duplicated alert",
                      notice.detail.contains("15:00") && notice.reminder == "当天 09:00 提醒"
                      && model.batchReceipts.first?.draft.event.allReminderMinutes == [360])
                await render("appointment-notice", WriteNoticeView(notice: notice, open: {}), width: 360, height: 82)
            } else { check("create the appointment notice", false) }
        } else { check("create the appointment fixture", false) }
        await render("reminder-settings", GroupBox("默认提醒") { TimedReminderSettings(model: model).padding(8) }
            .groupBoxStyle(SettingsCardStyle()).textFieldStyle(.roundedBorder).padding(20)
            .background(Color(nsColor: .windowBackgroundColor)), width: 500, height: 280)
        model.changeTimePreferences {
            $0.learningEnabled = true
            $0.set(945, for: .afternoon)
            for _ in 0..<3 { $0.observe(slot: .dinner, minute: 1140, id: UUID()) }
        }
        await render("time-settings", ScrollView { TimePreferenceSettings(model: model).groupBoxStyle(SettingsCardStyle()).padding(20) }.background(Color(nsColor: .windowBackgroundColor)),
                     width: 560, height: 610)
        print("\n\(passed) interface checks passed, \(failed) failed. Unshown windows and synthetic data only.")
        return failed == 0 ? 0 : 1
    }
}
