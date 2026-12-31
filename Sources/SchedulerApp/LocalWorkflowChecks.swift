import Foundation
import SchedulerCore

extension WorkflowChecks {
    static func runLocalChecks(root: URL, check: (String, Bool) -> Void) {
        let calendar = FixtureCalendar()
        var reads = 0
        func fresh(_ name: String) -> AppModel {
            let model = AppModel(directory: root.appendingPathComponent(name), calendar: calendar, readKey: { _ in
                reads += 1; return ""
            }, integrateSystem: false)
            model.preferences.calendarID = "fixture-calendar"
            return model
        }

        let notes = fresh("notes")
        notes.preferences.keepDraft = false
        notes.text = "小记：资料放在蓝色文件夹里。\n记得拿原件。"
        notes.analyze()
        notes.analyze()
        check("explicit notes bypass credentials, the model and the calendar",
              reads == 0 && calendar.saveCount == 0 && notes.stage == .notes && notes.localNotes.count == 1)
        let restored = fresh("notes")
        restored.showNotes()
        guard let note = restored.localNotes.first else { check("restore an explicit note", false); return }
        check("explicit long-term notes survive disabled draft retention",
              note.body == "资料放在蓝色文件夹里。\n记得拿原件。" && restored.text.isEmpty)
        restored.useNote(note)
        check("taking a note back to input never submits or removes it", restored.text == note.body && restored.stage == .input
              && restored.localNotes.count == 1 && reads == 0)
        restored.text = "这句文字不能被覆盖"; restored.inputChanged()
        restored.showNotes(); restored.useNote(note)
        check("a note cannot replace active text", restored.text == "这句文字不能被覆盖" && restored.stage == .notes)
        restored.deleteNote(note)
        let afterDeletion = fresh("notes")
        afterDeletion.showNotes()
        check("removing an isolated note keeps the unrelated draft and calendar", afterDeletion.localNotes.isEmpty
              && afterDeletion.text == "这句文字不能被覆盖" && calendar.saveCount == 0)
        check("only a request to store a note has local-note semantics",
              LocalNote.explicitContent("明天开会，不用提醒") == nil && LocalNote.explicitContent("存为小记：开会纪要") == "开会纪要"
              && LocalNote.explicitContent("车位在 B3，不用提醒我，记一下就行") == "车位在 B3")
        do {
            let store = try LocalStore(directory: root.appendingPathComponent("note-crash"))
            let note = LocalNote(id: UUID(), created: Date().addingTimeInterval(-365 * 86400), body: "只留在本机")
            try store.saveDraft(SavedDraft(text: note.body, drafts: [], questions: [], activeID: note.id, nextText: "下一个输入"))
            try store.saveNote(note)
            try store.saveNote(note)
            let recovered = fresh("note-crash")
            recovered.showNotes()
            check("a crash between saving a note and clearing input cannot resurrect the same request",
                  recovered.text.isEmpty && recovered.nextText == "下一个输入" && recovered.localNotes.count == 1)
            check("the operation history retention cutoff never removes notes", recovered.localNotes.first?.id == note.id)
        } catch { check("note interruption fixture", false) }

        let zone = "Asia/Shanghai"
        let original = ExtractedEvent(title: "去医院", startLocal: "2035-06-18T14:00:00", endLocal: "2035-06-18T15:30:00",
                                      timeZone: zone, location: "门诊楼", reminderMinutes: 15)
        let model = fresh("follow-up")
        model.drafts = [Draft(event: original, calendarID: "fixture-calendar")]
        model.writeSelected(dismissWhenClean: false)
        guard let saved = model.batchReceipts.first else { check("follow-up fixture write", false); return }
        model.returnToInput()
        model.preferences.runInBackground = true
        model.text = "哦对了，提前两个小时提醒我"
        model.inputChanged(); model.analyze()
        check("a contextual reminder change must be confirmed even in background mode", model.stage == .adjustment
              && model.adjustments.first?.proposed?.allReminderMinutes == [120] && calendar.rescheduleCount == 0
              && calendar.saveCount == 1 && reads == 0)
        model.confirmAdjustment()
        model.confirmAdjustment()
        guard let withAlarm = model.batchReceipts.first else { check("confirm in place", false); return }
        check("a confirmed correction updates the existing receipt exactly once",
              model.stage == .receipt && calendar.rescheduleCount == 1 && calendar.saveCount == 1 && model.text.isEmpty
              && saved.id == withAlarm.id && withAlarm.draft.event.allReminderMinutes == [120])
        model.returnToInput()
        model.text = "改到晚上吧"; model.inputChanged(); model.analyze()
        check("a bare part of day keeps the original day and preserves duration, location and alarms",
              model.adjustments.first?.proposed?.startLocal == "2035-06-18T20:00:00"
              && model.adjustments.first?.proposed?.endLocal == "2035-06-18T21:30:00"
              && model.adjustments.first?.proposed?.location == original.location
              && model.adjustments.first?.proposed?.allReminderMinutes == [120])
        model.returnToInput()
        check("returning from a correction keeps the words without modifying the event", model.text == "改到晚上吧" && calendar.rescheduleCount == 1)
        model.analyze()
        do {
            let store = try LocalStore(directory: root.appendingPathComponent("follow-up"))
            guard let pending = try store.loadDraft() else { throw AppError("Missing submitted correction") }
            model.confirmAdjustment()
            try store.saveDraft(pending)
            let interrupted = fresh("follow-up")
            check("a submitted edit cannot return as a fresh instruction after a crash",
                  interrupted.text.isEmpty && interrupted.receipts.first?.draft.event.startLocal == "2035-06-18T20:00:00")
        } catch { check("interruption after confirmed correction", false) }
        let older = fresh("no-context")
        older.text = "改到晚上吧"
        older.analyze()
        check("a relative change without context is never interpreted as a new event",
              !older.isGenerating && older.stage == .input && older.errorMessage != nil && calendar.saveCount == 1 && reads == 0)

        let batch = fresh("multi-context")
        var other = original; other.title = "开组会"
        batch.drafts = [Draft(event: original, calendarID: "fixture-calendar"), Draft(event: other, calendarID: "fixture-calendar")]
        batch.writeSelected(dismissWhenClean: false); batch.returnToInput()
        batch.text = "改到晚上吧"; batch.inputChanged(); batch.analyze()
        let before = calendar.rescheduleCount
        batch.confirmAdjustment()
        check("multiple candidates require an explicit selection",
              batch.adjustments.count == 2 && batch.adjustmentID == nil && calendar.rescheduleCount == before)
        batch.adjustmentID = batch.adjustments.first { $0.receipt.draft.event.title == "开组会" }?.id
        batch.confirmAdjustment()
        check("only the selected member of a batch changes", calendar.rescheduleCount == before + 1
              && batch.receipts.first { $0.draft.event.title == "开组会" }?.draft.event.startLocal == "2035-06-18T20:00:00"
              && batch.receipts.first { $0.draft.event.title == "去医院" }?.draft.event.startLocal == original.startLocal)
        batch.returnToInput(); batch.text = "医院改后天吧"; batch.inputChanged(); batch.analyze()
        check("a named correction retains the previous clock on a new date", batch.adjustments.count == 1
              && batch.adjustments.first?.proposed?.startLocal?.hasSuffix("T14:00:00") == true && reads == 0)
        if let index = batch.receipts.firstIndex(where: { $0.id == batch.adjustmentID }) {
            batch.receipts[index].fingerprint = "external-change"
        }
        batch.confirmAdjustment()
        check("a changed receipt prevents a stale follow-up", batch.stage == .adjustment && batch.errorMessage != nil
              && calendar.rescheduleCount == before + 1)
        var stale = saved
        stale.createdAt = Date().addingTimeInterval(-1801)
        var uncertain = saved
        uncertain.status = "uncertain"
        uncertain.batchID = UUID()
        let command = FollowUp("改到晚上吧")
        check("a stale, uncertain, or unrelated prior item is not silently targeted",
              command?.candidates(in: [stale], now: Date()).isEmpty == true
              && command?.candidates(in: [uncertain, saved], now: Date()).isEmpty == true)
    }
}
