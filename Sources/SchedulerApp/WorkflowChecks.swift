import AppKit
import SchedulerCore

@MainActor
final class FixtureCalendar: CalendarAccess {
    var hasAccess = true
    var hasReminderAccess = true
    var accessRequests = 0
    var reminderAccessRequests = 0
    var saveCount = 0
    var reminderSaveCount = 0
    var rescheduleCount = 0
    var rescheduleError: Error?
    var outcome = "saved"
    var conflictTitles: [String] = []
    var reminder: AllDayReminder?
    func requestAccess() async throws { accessRequests += 1; hasAccess = true }
    func requestReminderAccess() async throws { reminderAccessRequests += 1; hasReminderAccess = true }
    func calendars() -> [CalendarChoice] { [.init(id: "fixture-calendar", title: "测试日历", source: "本地测试")] }
    func reminderLists() -> [CalendarChoice] { hasReminderAccess ? [.init(id: "fixture-list", title: "测试清单", source: "本地测试")] : [] }
    func refresh() {}
    func conflicts(for draft: Draft) throws -> [String] { conflictTitles }
    var duplicateMatch: CalendarMatch?
    var overwritten: [String] = []
    func duplicate(for draft: Draft) throws -> CalendarMatch? { draft.intent == .add ? duplicateMatch : nil }
    var candidates: [CalendarMatch] = []
    var changed: [(String, Draft)] = []
    func matches(for draft: Draft, now: Date) throws -> [CalendarMatch] {
        draft.intent.touchesExistingEvent ? candidates : []
    }
    func save(_ receipt: OperationReceipt, allDayReminder: AllDayReminder) throws -> OperationReceipt {
        if outcome == "reject" { throw CalendarRejection(message: "Destination not writable") }
        saveCount += 1; reminder = allDayReminder
        if receipt.draft.usesReminders { reminderSaveCount += 1 }
        if receipt.draft.intent.touchesExistingEvent {
            changed.append((receipt.draft.intent.rawValue, receipt.draft))
            guard let target = receipt.draft.target else { throw AppError("Synthetic change without a target") }
            var result = receipt; result.status = outcome == "throw" ? "uncertain" : "saved"
            result.eventID = target.id
            result.previous = EventSnapshot(title: target.title, startLocal: target.startLocal,
                                            endLocal: target.endLocal ?? target.startLocal, allDay: target.allDay,
                                            timeZone: target.timeZone, location: "", notes: "",
                                            calendarID: "fixture-calendar", partOfSeries: target.partOfSeries)
            result.message = "Synthetic \(receipt.draft.intent.rawValue)"
            if outcome == "throw" { throw AppError("Synthetic calendar failure") }
            return result
        }
        if outcome == "throw" { throw AppError("Synthetic calendar failure") }
        var result = receipt; result.status = outcome == "savedWarning" ? "saved" : outcome; result.message = "Synthetic \(outcome)"
        if let target = receipt.draft.overwrites {
            overwritten.append(target.id)
            result.previous = EventSnapshot(title: target.title, startLocal: target.startLocal,
                                            endLocal: target.endLocal ?? target.startLocal, allDay: target.allDay,
                                            timeZone: target.timeZone, location: "", notes: "",
                                            calendarID: "fixture-calendar", partOfSeries: false)
        }
        if result.status == "saved" { result.fingerprint = "fp-\(saveCount)" }
        if outcome == "savedWarning" { result.warning = "Synthetic alarm mismatch" }
        return result
    }
    func reschedule(_ receipt: OperationReceipt, event: ExtractedEvent, allDayReminder: AllDayReminder) throws -> OperationReceipt {
        rescheduleCount += 1
        if let rescheduleError { throw rescheduleError }
        var result = receipt
        result.draft.event = event
        result.fingerprint = "fp-rescheduled"
        result.message = "Synthetic rescheduled"
        return result
    }
    var reconcileCount = 0
    var foundByMarker = false
    func reconcile(_ receipt: OperationReceipt) async throws -> OperationReceipt {
        reconcileCount += 1
        var result = receipt
        if foundByMarker { result.status = "saved"; result.readBack = true }
        return result
    }
    func undo(_ receipt: OperationReceipt) throws -> OperationReceipt {
        var result = receipt
        result.status = "undone"
        result.message = "Synthetic undone"
        return result
    }
}

@MainActor
private final class FixtureRequest {
    var calls = 0
    var response = Extraction(events: [.init(title: "Synthetic meeting", startLocal: "2035-06-18T14:00:00", endLocal: "2035-06-18T15:00:00", timeZone: "Asia/Shanghai")])
    var error: Error?
    var gate: CheckedContinuation<Void, Never>?
    func run() async throws -> Extraction {
        calls += 1
        await withCheckedContinuation { gate = $0 }
        if let error { throw error }
        return response
    }
    func finish() { gate?.resume(); gate = nil }
}

@MainActor
enum WorkflowChecks {
    static func reviewFixture() -> AppModel {
        let calendar = FixtureCalendar(); calendar.conflictTitles = ["已有安排 · 20:00 – 21:00"]
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("dist/validation/ui-fixtures/\(UUID().uuidString)")
        let model = AppModel(directory: root, calendar: calendar, readKey: { _ in "fixture" }, extractor: { _, _, _, _, _, _ in
            Extraction(events: [.init(title: "班会", startLocal: "2035-09-14T20:00:00", endLocal: "2035-09-14T21:00:00", timeZone: "Asia/Shanghai", reminderMinutes: 60, assumptions: ["采用 60 分钟时长，请核对。"], source: "9.14晚上8点班会")])
        }, integrateSystem: false)
        model.calendarAuthorized = true; model.calendars = calendar.calendars(); model.preferences.calendarID = "fixture-calendar"
        model.text = "9.14晚上8点班会，提前1小时提醒"
        model.preferences.runInBackground = true
        return model
    }
    static func run() async -> Int32 {
        var passed = 0, failed = 0
        func check(_ name: String, _ value: Bool) {
            if value { passed += 1; print("PASS \(name)") } else { failed += 1; print("FAIL \(name)") }
        }
        func settle(_ predicate: () -> Bool) async {
            for _ in 0..<200 { if predicate() { return }; try? await Task.sleep(nanoseconds: 10_000_000) }
        }
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("dist/validation/workflow-fixtures/\(UUID().uuidString)")
        for scenario in ["confirm", "automatic", "requestFailure", "saveFailure", "uncertain", "permission", "cancel", "settingChange", "empty", "missing", "confirmConflict", "automaticConflict", "backgroundConfirmation", "savedWarning"] {
            let calendar = FixtureCalendar(), request = FixtureRequest()
            let model = AppModel(directory: root.appendingPathComponent(scenario), calendar: calendar,
                                 readKey: { _ in "synthetic-not-a-key" }, extractor: { _, _, _, _, _, _ in try await request.run() }, integrateSystem: false)
            model.text = "Synthetic input"; model.preferences.calendarID = "fixture-calendar"
            model.preferences.confirmBeforeAdding = ["confirm", "confirmConflict", "backgroundConfirmation"].contains(scenario)
            model.preferences.runInBackground = !["confirm", "confirmConflict", "settingChange"].contains(scenario)
            model.preferences.allDayReminder = AllDayReminder(daysBefore: 2, hour: 8, minute: 17)
            if scenario == "requestFailure" { request.error = URLError(.timedOut) }
            if scenario == "saveFailure" { calendar.outcome = "throw" }
            if scenario == "uncertain" { calendar.outcome = "uncertain" }
            if scenario == "savedWarning" { calendar.outcome = "savedWarning" }
            if scenario == "permission" { calendar.hasAccess = false }
            if scenario == "empty" { request.response = Extraction(events: []) }
            if scenario == "missing" { request.response.events[0].startLocal = nil }
            if scenario.hasSuffix("Conflict") { calendar.conflictTitles = ["Synthetic existing meeting"] }
            var hides = 0, alerts = 0
            var notices: [WriteNotice] = []
            model.presentSuccess = { notices.append($0) }
            model.hidePanel = { hides += 1 }
            model.panelIsVisible = { hides == 0 }
            model.presentFailure = { _, _ in alerts += 1 }
            model.analyze()
            await settle { request.gate != nil }
            if scenario == "confirm" { model.hidePanel?() }
            if scenario == "automatic" { model.analyze() }
            if scenario == "cancel" { model.cancelAnalysis() }
            if scenario == "settingChange" { model.preferences.confirmBeforeAdding = true }
            request.finish()
            await settle { !model.isGenerating }
            // Allow a cancelled task to unwind and exercise its stale-result guard.
            await Task.yield()
            switch scenario {
            case "confirm": check("manual hide preserves generation and alerts when confirmation is still required", model.stage == .review && hides == 1 && calendar.saveCount == 0 && alerts == 1)
            case "backgroundConfirmation": check("background submission overrides foreground confirmation preference", hides == 1 && calendar.saveCount == 1 && alerts == 0 && model.stage == .input && model.text.isEmpty)
            case "automatic":
                check("background submit hides and writes exactly once", hides == 1 && calendar.saveCount == 1 && request.calls == 1 && alerts == 0 && model.stage == .input && model.text.isEmpty && model.drafts.isEmpty && model.batchReceipts.isEmpty)
                check("custom all-day schedule reaches calendar writer", calendar.reminder == model.preferences.allDayReminder)
                check("background success has a single actionable receipt", notices.count == 1 && notices.first?.title == "已写入日历" && notices.first?.detail.contains("14:00") == true)
                if let notice = notices.first {
                    check("notification opens exactly the completed batch", model.openReceipt(notice.batchID) && model.batchReceipts.count == 1 && model.stage == .receipt)
                    model.setStage(.input)
                }
            case "requestFailure": check("background model failure raises alert and preserves input without retry", alerts == 1 && hides == 1 && request.calls == 1 && calendar.saveCount == 0 && model.text == "Synthetic input" && model.stage == .input)
            case "saveFailure": check("calendar exception raises alert and retains uncertain journal receipt", alerts == 1 && calendar.saveCount == 1 && model.batchReceipts.first?.status == "uncertain")
            case "uncertain": check("unconfirmed readback raises alert even without thrown error", alerts == 1 && calendar.saveCount == 1 && model.batchReceipts.first?.status == "uncertain")
            case "savedWarning": check("saved event with altered reminder still raises attention alert", alerts == 1 && calendar.saveCount == 1 && model.batchReceipts.first?.warning != nil)
            case "permission": check("revoked calendar permission alerts without writing", alerts == 1 && calendar.saveCount == 0 && !model.drafts.isEmpty)
            case "cancel": check("explicit cancellation neither writes nor raises failure alert", alerts == 0 && calendar.saveCount == 0 && model.stage == .input)
            case "settingChange": check("enabling confirmation during request prevents automatic write", alerts == 0 && calendar.saveCount == 0 && model.stage == .review)
            case "empty": check("empty extraction cannot fail silently in background", alerts == 1 && calendar.saveCount == 0)
            case "confirmConflict": check("conflict stays in review without modal alert in \(scenario) mode", alerts == 0 && calendar.saveCount == 0 && model.stage == .review && model.drafts.first?.conflictAcknowledged == false)
            case "automaticConflict": check("automatic conflict writes optimistically and opens receipt notice", alerts == 1 && calendar.saveCount == 1 && model.stage == .receipt && model.batchReceipts.count == 1)
            default: check("incomplete extraction opens attention path without partial writes", alerts == 1 && calendar.saveCount == 0 && model.stage == .review)
            }
            if ["saveFailure", "uncertain", "savedWarning"].contains(scenario) {
                check("\(scenario) shows the receipt without leaving a duplicate submission", model.text.isEmpty && model.drafts.isEmpty && model.stage == .receipt && notices.isEmpty)
                if scenario == "savedWarning" {
                    check("alarm adjustment is described as saved", model.activityLabel.contains("已写入") && model.errorMessage?.contains("未全部完成") == false)
                }
                if scenario == "uncertain", let receipt = model.batchReceipts.first {
                    calendar.foundByMarker = true
                    await model.reconcile(receipt)
                    await model.reconcile(receipt)
                    check("read-only recovery updates the receipt exactly once", calendar.saveCount == 1 && calendar.reconcileCount == 1 && model.batchReceipts.first?.readBack == true && model.errorMessage == nil)
                }
            }
            if scenario == "automatic" {
                model.persistDraft() // Closing/reopening or quitting must not resurrect completed input.
                let reopened = AppModel(directory: root.appendingPathComponent(scenario), calendar: calendar, integrateSystem: false)
                check("background success remains blank after restart while history survives", reopened.text.isEmpty && reopened.drafts.isEmpty && reopened.stage == .input && reopened.receipts.count == 1)
            }
        }
        let parkedRoot = root.appendingPathComponent("parked")
        let parkedCalendar = FixtureCalendar()
        let parked = AppModel(directory: parkedRoot, calendar: parkedCalendar, integrateSystem: false)
        parked.text = "Keep until later"
        parked.deferText()
        let unpark = AppModel(directory: parkedRoot, calendar: parkedCalendar, integrateSystem: false)
        check("local inbox survives restart without any calendar operation", unpark.text.isEmpty && unpark.pendingTexts.count == 1 && parkedCalendar.saveCount == 0)
        if let item = unpark.pendingTexts.first {
            unpark.takePending(item.id)
            check("restoring original reference time never silently resubmits", unpark.referenceDate == item.submitted && unpark.text == item.text && !unpark.isGenerating)
            unpark.text = "New"
            unpark.inputChanged()
            check("editing restored text resets the reference date", unpark.referenceDate == nil)
        }
        let missingRoot = root.appendingPathComponent("missingAttachment")
        let hasAttachment = AppModel(directory: missingRoot, calendar: parkedCalendar, integrateSystem: false)
        hasAttachment.text = "See the attachment"
        hasAttachment.addPastedImage(Data([0, 1, 2]))
        let noAttachment = AppModel(directory: missingRoot, calendar: parkedCalendar, integrateSystem: false)
        check("interrupted attachment cannot silently become a text-only submission", noAttachment.needsOriginalAttachment && !noAttachment.canAnalyze && noAttachment.attachments.isEmpty)
        noAttachment.clearMissingAttachment()
        check("dropping the missing attachment is explicit", noAttachment.canAnalyze && !noAttachment.needsOriginalAttachment)
        let queueRoot = root.appendingPathComponent("queue")
        let queueCalendar = FixtureCalendar()
        let queueRequest = FixtureRequest()
        var received: [(String, Date)] = []
        let queue = AppModel(directory: queueRoot, calendar: queueCalendar, readKey: { _ in "fixture" },
                             extractor: { input, _, _, date, _, _ in
            received.append((input.text, date))
            var next = try await queueRequest.run()
            next.events[0].title = input.text
            return next
        }, integrateSystem: false)
        queue.preferences.runInBackground = true
        queue.preferences.calendarID = "fixture-calendar"
        queue.panelIsVisible = { false }
        queue.text = "First"
        queue.analyze()
        await settle { queueRequest.gate != nil }
        queue.nextText = "Second"
        queue.enqueueText()
        let queuedAt = queue.pendingTexts.first?.submitted
        let recoveredQueue = AppModel(directory: queueRoot, calendar: FixtureCalendar(), integrateSystem: false)
        check("queued and active text survive interruption without an unattended restart write",
              recoveredQueue.text == "First" && recoveredQueue.pendingTexts.first?.text == "Second" && !recoveredQueue.isGenerating && queueCalendar.saveCount == 0)
        queueRequest.finish()
        await settle { queueRequest.calls == 2 && queueRequest.gate != nil }
        check("background queue consumes in order with the original reference date", received.map(\.0) == ["First", "Second"] && received.last?.1 == queuedAt)
        if let firstID = queue.receipts.first?.batchID {
            check("an earlier notice remains readable while the next item is running", queue.openReceipt(firstID)
                  && queue.inspectingBatchID == firstID && queue.stage == .analyzing && queue.text == "Second" && queue.isGenerating)
            queue.inspectingBatchID = nil
        } else { check("first queued item has a receipt", false) }
        queueRequest.finish()
        await settle { !queue.isGenerating }
        let drained = AppModel(directory: queueRoot, calendar: queueCalendar, integrateSystem: false)
        check("every queued text saves once and completed entries do not return", queueCalendar.saveCount == 2 && drained.pendingTexts.isEmpty && drained.text.isEmpty && drained.receipts.count == 2)

        let ephemeralRoot = root.appendingPathComponent("ephemeralQueue")
        let ephemeralRequest = FixtureRequest()
        let ephemeral = AppModel(directory: ephemeralRoot, calendar: FixtureCalendar(), readKey: { _ in "fixture" },
                                 extractor: { _, _, _, _, _, _ in try await ephemeralRequest.run() }, integrateSystem: false)
        ephemeral.preferences.keepDraft = false
        ephemeral.text = "Ephemeral"
        ephemeral.analyze()
        await settle { ephemeralRequest.gate != nil }
        ephemeral.nextText = "Queued"
        ephemeral.enqueueText()
        ephemeral.cancelAnalysis()
        ephemeralRequest.finish()
        let noDraft = AppModel(directory: ephemeralRoot, calendar: FixtureCalendar(), integrateSystem: false)
        check("disabled retention never persists the active or queued text", noDraft.text.isEmpty && noDraft.pendingTexts.isEmpty && ephemeral.pendingTexts.count == 1)
        if let item = ephemeral.pendingTexts.first {
            ephemeral.takePending(item.id)
            check("taking a queued text cannot overwrite the active input", ephemeral.text == "Ephemeral" && ephemeral.pendingTexts.count == 1)
            ephemeral.resetInput()
            ephemeral.takePending(item.id)
            check("manual resume only loads the selected text", ephemeral.text == "Queued" && ephemeral.pendingTexts.isEmpty && !ephemeral.isGenerating)
        }

        for scenario in ["recover", "limitedAgain", "longWait", "cancelRetry"] {
            let calls = FixtureCalendar()
            var attempts: [Date] = []
            var waits: [TimeInterval] = []
            let retry = AppModel(directory: root.appendingPathComponent(scenario), calendar: calls, readKey: { _ in "fixture" },
                                 extractor: { _, config, _, date, _, _ in
                attempts.append(date)
                if attempts.count == 1 || scenario == "limitedAgain" {
                    let diagnostic = DiagnosticEntry(providerID: config.id, providerName: "fixture", model: "fixture", httpStatus: 429)
                    throw LLMClientError("Limited", diagnostic: diagnostic, retryAfter: scenario == "longWait" ? 180 : 12)
                }
                return Extraction(events: [.init(title: "Recovered", startLocal: "2035-06-18T14:00:00")])
            }, integrateSystem: false)
            retry.waitForRetry = { [weak retry] delay in
                waits.append(delay)
                if scenario == "cancelRetry" { retry?.cancelAnalysis() }
            }
            retry.preferences.calendarID = "fixture-calendar"
            retry.text = "Retry"
            retry.analyze()
            await settle { !retry.isGenerating }
            switch scenario {
            case "recover":
                check("rate-limit retry preserves time and writes only once", waits == [12] && attempts.count == 2 && Set(attempts).count == 1 && calls.saveCount == 1)
            case "limitedAgain":
                check("persistent rate limiting stops after one retry", waits == [12] && attempts.count == 2 && calls.saveCount == 0 && retry.text == "Retry")
            case "longWait":
                check("a long Retry-After never causes an early retry", waits.isEmpty && attempts.count == 1 && calls.saveCount == 0)
            default:
                check("cancelling a pending retry prevents inference and writes", waits == [12] && attempts.count == 1 && calls.saveCount == 0)
            }
        }

        for scenario in ["reconnected", "stillOffline", "cancelOffline", "settingsWhileOffline", "timeout"] {
            let offlineCalendar = FixtureCalendar()
            var attempts: [Date] = [], waits = 0
            let offline = AppModel(directory: root.appendingPathComponent(scenario), calendar: offlineCalendar, readKey: { _ in "fixture" },
                extractor: { _, config, _, now, _, _ in
                    attempts.append(now)
                    if attempts.count == 1 {
                        if scenario == "timeout" { throw URLError(.timedOut) }
                        let diagnostic = DiagnosticEntry(providerID: config.id, providerName: "fixture", model: "fixture")
                        throw LLMClientError("Offline", diagnostic: diagnostic, offline: true)
                    }
                    return Extraction(events: [.init(title: "Reconnected", startLocal: "2035-01-02T15:30:00")])
                }, integrateSystem: false)
            offline.waitForConnection = { [weak offline] in
                waits += 1
                if scenario == "cancelOffline" { offline?.cancelAnalysis() }
                if scenario == "settingsWhileOffline" { offline?.preferences.calendarID = "different" }
                return scenario != "stillOffline"
            }
            offline.preferences.calendarID = "fixture-calendar"
            offline.text = "Recover"
            offline.analyze()
            await settle { !offline.isGenerating }
            if scenario == "reconnected" {
                check("reconnection preserves submission time and writes once", attempts.count == 2 && Set(attempts).count == 1 && waits == 1 && offlineCalendar.saveCount == 1)
            } else {
                check("\(scenario) never blindly retries inference or writing", attempts.count == 1 && waits == (scenario == "timeout" ? 0 : 1) && offlineCalendar.saveCount == 0 && offline.text == "Recover")
            }
        }
        let duplicateCalendar = FixtureCalendar()
        let duplicate = AppModel(directory: root.appendingPathComponent("duplicate"), calendar: duplicateCalendar, readKey: { _ in "fixture" },
            extractor: { _, _, _, _, zone, _ in
                Extraction(events: [.init(title: "重复测试", startLocal: "2035-07-15T18:30:00", timeZone: zone)])
            }, integrateSystem: false)
        duplicate.preferences.calendarID = "fixture-calendar"
        duplicate.preferences.runInBackground = true
        for _ in 0..<2 {
            duplicate.text = "重复测试"
            duplicate.analyze()
            await settle { !duplicate.isGenerating }
        }
        check("re-pasting an already saved entry cannot auto-write it twice",
              duplicateCalendar.saveCount == 1 && duplicate.stage == .review && duplicate.reviewActionTitle == "确认再次添加")
        duplicate.confirmAndWriteSelected()
        check("the user may deliberately add the same schedule again", duplicateCalendar.saveCount == 2)
        let existingWeekly = CalendarMatch(id: "existing-1", title: "周会", startLocal: "2035-07-16T10:00:00", endLocal: "2035-07-16T11:00:00",
                                           allDay: false, timeZone: "Asia/Shanghai", calendarName: "测试日历", partOfSeries: false)
        for ask in [false, true] {
            let overwriteCalendar = FixtureCalendar(); overwriteCalendar.duplicateMatch = existingWeekly
            let overwrite = AppModel(directory: root.appendingPathComponent("overwrite-\(ask)"), calendar: overwriteCalendar, readKey: { _ in "fixture" },
                extractor: { _, _, _, _, zone, _ in
                    Extraction(events: [.init(title: "周会", startLocal: "2035-07-16T10:00:00", endLocal: "2035-07-16T11:00:00", timeZone: zone)])
                }, integrateSystem: false)
            overwrite.preferences.calendarID = "fixture-calendar"
            overwrite.preferences.runInBackground = true
            overwrite.preferences.confirmBeforeOverwriting = ask
            overwrite.text = "周会"
            overwrite.analyze()
            await settle { !overwrite.isGenerating }
            if ask {
                check("overwrite confirmation keeps a near-duplicate in review",
                      overwriteCalendar.saveCount == 0 && overwrite.stage == .review && overwrite.reviewActionTitle == "覆盖已有日程"
                        && overwrite.drafts.first.map { DraftValidator.reviewNotes($0).contains { $0.contains("将直接覆盖") } } == true)
                overwrite.confirmAndWriteSelected()
                check("confirmed overwrite targets the existing event once",
                      overwriteCalendar.saveCount == 1 && overwriteCalendar.overwritten == ["existing-1"])
            } else {
                check("silent overwrite targets the existing event without review",
                      overwriteCalendar.saveCount == 1 && overwriteCalendar.overwritten == ["existing-1"] && overwrite.stage != .review
                        && overwrite.receipts.first?.previous?.title == "周会")
            }
        }
        let rejectedCalendar = FixtureCalendar()
        rejectedCalendar.outcome = "reject"
        let rejected = AppModel(directory: root.appendingPathComponent("rejected"), calendar: rejectedCalendar, integrateSystem: false)
        rejected.drafts = [Draft(event: .init(title: "Rejected", startLocal: "2035-07-15T10:30:00"), calendarID: "fixture-calendar")]
        rejected.stage = .review
        rejected.confirmAndWriteSelected()
        check("known pre-write rejection is retryable and never presented as saved or uncertain",
              rejectedCalendar.saveCount == 0 && rejected.receipts.first?.status == "failed" && rejected.selectedDrafts.count == 1)
        rejectedCalendar.outcome = "saved"
        rejected.confirmAndWriteSelected()
        check("a corrected pre-write rejection can be committed once", rejectedCalendar.saveCount == 1 && rejected.drafts.isEmpty)
        let splitCalendar = FixtureCalendar()
        let splitRoot = root.appendingPathComponent("split")
        let split = AppModel(directory: splitRoot, calendar: splitCalendar, readKey: { _ in "fixture" },
                             extractor: { _, _, _, _, zone, _ in
            Extraction(events: [.init(title: "Ready", startLocal: "2035-06-18T14:00:00", timeZone: zone),
                                .init(title: "Pending", timeZone: zone)])
        }, integrateSystem: false)
        split.preferences.calendarID = "fixture-calendar"
        split.preferences.runInBackground = true
        split.text = "Two items"
        split.analyze()
        await settle { !split.isGenerating }
        check("unresolved date does not block an independent addition",
              splitCalendar.saveCount == 1 && split.stage == .receipt && split.drafts.map(\.event.title) == ["Pending"]
              && split.drafts.first?.selected == true && split.batchReceipts.count == 1)
        let resumed = AppModel(directory: splitRoot, calendar: splitCalendar, integrateSystem: false)
        check("split batch restart keeps only the unresolved draft", resumed.stage == .review && resumed.drafts.map(\.event.title) == ["Pending"])
        resumed.returnToInput()
        check("partial review returns to a clean input without re-parsing the original batch",
              resumed.stage == .input && resumed.text.isEmpty && resumed.pendingTexts.first?.drafts?.count == 1 && !resumed.canAnalyze)
        let savedAside = AppModel(directory: splitRoot, calendar: splitCalendar, integrateSystem: false)
        if let queued = savedAside.pendingTexts.first {
            savedAside.takePending(queued.id)
            check("parked draft keeps its identity after restart", savedAside.sourceLocked && savedAside.stage == .review
                  && savedAside.drafts.first?.id == split.drafts.first?.id && savedAside.pendingTexts.isEmpty)
            savedAside.analyze()
            savedAside.saveRawTextFallback()
            check("no alternate input path bypasses pending review", !savedAside.isGenerating && splitCalendar.saveCount == 1 && savedAside.sourceLocked)
        }
        if let parked = resumed.pendingTexts.first { resumed.takePending(parked.id) }
        if let id = resumed.drafts.first?.id {
            resumed.applyQuickTime(DueWindow(day: .tomorrow), to: id)
            resumed.confirmAndWriteSelected()
            check("finishing the pending item never duplicates its sibling", splitCalendar.saveCount == 2 && resumed.receipts.count == 2)
        }
        let calendar = FixtureCalendar()
        let model = AppModel(directory: root.appendingPathComponent("reviewActions"), calendar: calendar, integrateSystem: false)
        var draft = Draft(event: .init(title: "班会", startLocal: "2035-09-14T20:00:00", endLocal: "2035-09-14T21:00:00", timeZone: "Asia/Shanghai", assumptions: ["具体地点未提供", "按上下文推断年份"]), calendarID: "fixture-calendar")
        calendar.conflictTitles = ["已有安排"]; draft.conflicts = calendar.conflictTitles
        var closes = 0; model.hidePanel = { closes += 1 }
        model.text = "Synthetic completed input"
        model.attachments = [Attachment(name: "synthetic.txt", data: Data("fixture".utf8), kind: "txt")]
        model.questions = ["Synthetic question"]
        model.drafts = [draft]; model.stage = .review; model.persistDraft()
        check("conflict plus model assumptions expose one actionable confirmation", model.reviewActionTitle == "仍然添加" && model.canWrite)
        model.confirmAndWriteSelected()
        check("one explicit confirmation acknowledges visible assumptions and conflicts and saves", calendar.saveCount == 1 && model.receipts.first?.status == "saved")
        check("successful explicit confirmation closes the window", closes == 1)
        check("successful confirmation clears the complete capture session", model.stage == .input && model.text.isEmpty && model.attachments.isEmpty && model.drafts.isEmpty && model.questions.isEmpty && model.batchReceipts.isEmpty && model.editingID == nil)
        model.persistDraft()
        let afterAdd = AppModel(directory: root.appendingPathComponent("reviewActions"), calendar: calendar, integrateSystem: false)
        check("confirmed add cannot reappear after restart and retains history", afterAdd.stage == .input && afterAdd.text.isEmpty && afterAdd.drafts.isEmpty && afterAdd.receipts.count == 1)
        model.confirmAndWriteSelected()
        check("repeated explicit confirmation does not duplicate a saved event", calendar.saveCount == 1)
        var incomplete = draft; incomplete.id = UUID(); incomplete.event.startLocal = nil
        model.drafts = [incomplete]; model.stage = .review
        model.confirmAndWriteSelected()
        check("incomplete schedule opens editor instead of leaving a disabled button", model.editingID == incomplete.id && calendar.saveCount == 1)
        model.editingID = nil; draft.id = UUID(); model.drafts = [draft]
        calendar.conflictTitles = ["刚刚新增的安排"]
        var alerts = 0; model.presentFailure = { _, _ in alerts += 1 }
        model.confirmAndWriteSelected()
        check("conflict changed since display requires a fresh explicit choice", alerts == 1 && calendar.saveCount == 1 && model.drafts[0].conflicts == calendar.conflictTitles)
        model.confirmAndWriteSelected()
        check("updated conflict can be added with next explicit choice", calendar.saveCount == 2)
        var keep = draft; keep.id = UUID(); keep.selected = false
        var remove = draft; remove.id = UUID()
        model.text = "Synthetic pending input"
        model.attachments = [Attachment(name: "synthetic.txt", data: Data("fixture".utf8), kind: "txt")]
        model.drafts = [keep, remove]; model.questions = ["Synthetic pending question"]; model.stage = .review
        let closesBeforeDeletion = closes
        model.deleteSelectedDrafts()
        check("delete removes only selected pending drafts without touching calendar", model.drafts.map(\.id) == [keep.id] && calendar.saveCount == 2)
        check("deleting selected drafts closes the window even with unselected drafts remaining", closes == closesBeforeDeletion + 1)
        check("partial deletion preserves unfinished input and attachments", model.stage == .review && model.text == "Synthetic pending input" && model.attachments.count == 1 && model.questions.count == 1)
        model.deleteSelectedDrafts()
        check("deleting with no selection does not finish another operation", closes == closesBeforeDeletion + 1 && model.drafts.map(\.id) == [keep.id])
        model.drafts[0].selected = true; model.deleteSelectedDrafts()
        check("deleting final pending draft returns to input", model.stage == .input && model.drafts.isEmpty && calendar.saveCount == 2)
        check("deleting final pending draft closes the window", closes == closesBeforeDeletion + 2)
        check("final deletion clears text attachments and prior results", model.text.isEmpty && model.attachments.isEmpty && model.questions.isEmpty && model.batchReceipts.isEmpty)
        model.persistDraft()
        let afterDelete = AppModel(directory: root.appendingPathComponent("reviewActions"), calendar: calendar, integrateSystem: false)
        check("deleted session cannot reappear after restart and history is retained", afterDelete.stage == .input && afterDelete.text.isEmpty && afterDelete.drafts.isEmpty && afterDelete.receipts.count == 2)

        let partialDirectory = root.appendingPathComponent("partialAdd")
        let partial = AppModel(directory: partialDirectory, calendar: FixtureCalendar(), integrateSystem: false)
        partial.preferences.checkConflicts = false; partial.text = "Synthetic two-event input"
        partial.drafts = [remove, keep]; partial.stage = .review
        partial.refreshConflicts(notify: false)
        partial.confirmAndWriteSelected()
        check("partial add removes only completed drafts and keeps unfinished review", partial.stage == .review && partial.drafts.map(\.id) == [keep.id] && partial.text == "Synthetic two-event input" && partial.batchReceipts.isEmpty && partial.receipts.count == 1)
        let afterPartial = AppModel(directory: partialDirectory, calendar: FixtureCalendar(), integrateSystem: false)
        check("restart restores only unprocessed drafts after partial add", afterPartial.drafts.map(\.id) == [keep.id] && afterPartial.stage == .review)
        do {
            let legacyDirectory = root.appendingPathComponent("completedRecovery")
            let local = try LocalStore(directory: legacyDirectory)
            var completedReceipt = OperationReceipt(batchID: UUID(), draft: remove); completedReceipt.status = "saved"
            try local.record(completedReceipt)
            try local.saveDraft(.init(text: "Synthetic previously completed input", drafts: [remove], questions: []))
            let recovered = AppModel(directory: legacyDirectory, calendar: FixtureCalendar(), integrateSystem: false)
            let saved = try local.loadDraft()
            check("journal recovery clears completed input left by older versions or interrupted cleanup", recovered.stage == .input && recovered.text.isEmpty && recovered.drafts.isEmpty && saved == nil && recovered.receipts.count == 1)
        } catch { check("journal recovery clears completed input left by older versions or interrupted cleanup", false) }
        calendar.hasAccess = false; model.drafts = [draft]; model.stage = .review
        check("missing permission gives the primary button a concrete authorization action", model.reviewActionTitle == "允许日历访问")
        model.confirmAndWriteSelected()
        await settle { calendar.accessRequests == 1 }
        check("permission request refreshes calendars without silently adding the draft", calendar.accessRequests == 1 && model.calendarAuthorized && calendar.saveCount == 2)
        let updateDirectory = root.appendingPathComponent("updateRestart")
        let updateModel = AppModel(directory: updateDirectory, calendar: FixtureCalendar(), integrateSystem: false)
        func restartRejected() -> Bool {
            do { try updateModel.prepareForUpdateRestart(); return false } catch { return true }
        }
        updateModel.text = "Synthetic unsent input"; updateModel.preferences.keepDraft = false
        check("update cannot discard input when draft retention is disabled", restartRejected())
        updateModel.preferences.keepDraft = true
        updateModel.attachments = [Attachment(name: "synthetic.txt", data: Data("fixture".utf8), kind: "txt")]
        check("update cannot discard an unprocessed attachment", restartRejected())
        updateModel.attachments = []; updateModel.editingID = UUID()
        check("update cannot interrupt an open event editor", restartRejected())
        updateModel.editingID = nil; updateModel.writing = true
        check("update restart is blocked during calendar write", restartRejected())
        let updater = AppUpdater(model: updateModel)
        var installs = 0
        check("Sparkle installation is deferred while app work is active", updater.postponeInstallationIfBusy { installs += 1 } && installs == 0)
        updateModel.writing = false; updateModel.testing = true
        await Task.yield()
        check("deferred update still waits for model connection testing", installs == 0)
        updateModel.testing = false
        await settle { installs == 1 }
        updateModel.activityLabel = "idle"
        await Task.yield()
        check("deferred install resumes exactly once after work finishes", installs == 1)
        do {
            try updateModel.prepareForUpdateRestart()
            let reopened = AppModel(directory: updateDirectory, calendar: FixtureCalendar(), integrateSystem: false)
            check("update persists and restores unfinished text", reopened.text == "Synthetic unsent input" && reopened.preferences.keepDraft)
        } catch { check("update persists and restores unfinished text", false) }
        updateModel.preferences.keepDraft = false; updateModel.text = ""; updateModel.drafts = []
        check("idle update respects disabled draft retention", !restartRejected())
        for scenario in ["success", "failure", "cancel", "multiple", "missing", "emptyInput", "reset"] {
            let request = FixtureRequest(), calendar = FixtureCalendar()
            var capturedInput = ""
            let model = AppModel(directory: root.appendingPathComponent("refine-" + scenario), calendar: calendar,
                readKey: { _ in "fixture" }, extractor: { input, _, _, _, _, _ in
                    capturedInput = input.text; return try await request.run()
                }, integrateSystem: false)
            let original = Draft(event: .init(title: "待补充安排", timeZone: "Asia/Shanghai", missing: ["具体时间"]), calendarID: "fixture-calendar")
            let other = Draft(event: .init(title: "无关安排", startLocal: "2035-06-19T14:00:00", endLocal: "2035-06-19T15:00:00", timeZone: "Asia/Shanghai"), calendarID: "other-calendar")
            model.drafts = [original, other]; model.text = "两条原始安排"; model.stage = .review
            model.preferences.runInBackground = true; model.preferences.confirmBeforeAdding = false
            if scenario == "failure" { request.error = URLError(.timedOut) }
            if scenario == "multiple" { request.response.events.append(request.response.events[0]) }
            if scenario == "missing" { request.response.events[0].startLocal = nil; request.response.events[0].missing = ["日期"] }
            if scenario == "emptyInput" { model.drafts = []; model.questions = ["请补充安排"] }
            model.refineDraft(scenario == "emptyInput" ? nil : original.id, instruction: "2035年6月18日下午2点提醒我")
            await settle { request.gate != nil }
            check("refinement blocks writes while active \(scenario)", model.isGenerating && !model.canWrite)
            if scenario == "cancel" { model.cancelAnalysis() }
            if scenario == "reset" { model.resetInput() }
            request.finish(); await settle { !model.isGenerating }; await Task.yield()
            check("refinement never writes automatically \(scenario)", calendar.saveCount == 0)
            if scenario == "reset" {
                check("reset discards stale refinement response", model.drafts.isEmpty && model.text.isEmpty && model.stage == .input)
            } else if scenario == "emptyInput" {
                check("empty extraction can be completed in place", model.drafts.count == 1 && model.questions.isEmpty && model.stage == .review)
            } else {
                check("refinement preserves unrelated draft and excludes it from model context \(scenario)", model.drafts[1] == other && !capturedInput.contains("无关安排"))
                if ["failure", "cancel", "multiple"].contains(scenario) {
                    check("unsuccessful refinement retains original \(scenario)", model.drafts[0] == original && model.stage == .review)
                } else {
                    check("refinement preserves draft identity and destination \(scenario)", model.drafts[0].id == original.id && model.drafts[0].calendarID == original.calendarID && !model.drafts[0].reviewed)
                    if scenario == "missing" { check("unresolved refinement remains blocked", !model.canWrite) }
                }
            }
        }
        // A group-chat chase-up carries no clock time: the timeframe is resolved locally and stays addable.
        for mode in ["background", "confirm"] {
            let hintCalendar = FixtureCalendar()
            var calls = 0, hides = 0, hintAlerts = 0
            let hintModel = AppModel(directory: root.appendingPathComponent("dueHint-" + mode), calendar: hintCalendar,
                                     readKey: { _ in "fixture" }, extractor: { _, _, _, now, zone, _ in
                calls += 1
                // Mirrors LLMClient.extract, which resolves the timeframe against the same reference clock.
                return TimingResolver.apply(to: Extraction(events: [.init(title: "办理团组织关系转入", startLocal: nil, endLocal: nil,
                                                                         timeZone: zone, reminderMinutes: 0, missing: ["具体时间"],
                                                                         source: "请尽快办理", kind: "task", dueDay: "asap")]),
                                            now: now, fallbackTimeZone: zone)
            }, integrateSystem: false)
            hintModel.preferences.calendarID = "fixture-calendar"
            hintModel.preferences.runInBackground = mode == "background"
            hintModel.preferences.confirmBeforeAdding = mode == "confirm"
            hintModel.hidePanel = { hides += 1 }; hintModel.panelIsVisible = { hides == 0 }
            hintModel.presentFailure = { _, _ in hintAlerts += 1 }
            hintModel.text = "@胡家瑜 计科2631 @刘欣睿 计科2631 两位还没有办理团组织关系转入，请尽快办理"
            hintModel.analyze()
            await settle { !hintModel.isGenerating && (hintCalendar.saveCount > 0 || hintModel.stage == .review) }
            await Task.yield()
            if mode == "background" {
                check("a chase-up with only 尽快 is added from one model call", hintCalendar.saveCount == 1 && calls == 1 && hintAlerts == 0 && hintModel.stage == .input)
            } else {
                check("a resolved timeframe reaches confirmation with its origin visible",
                      hintModel.stage == .review && hintCalendar.saveCount == 0 && hintModel.canWrite
                      && DraftValidator.reviewNotes(hintModel.drafts[0]).contains { $0.contains("尽快") })
            }
        }
        let quickModel = AppModel(directory: root.appendingPathComponent("quickTime"), calendar: FixtureCalendar(), integrateSystem: false)
        quickModel.preferences.calendarID = "fixture-calendar"
        quickModel.preferences.checkConflicts = false
        let undated = Draft(event: .init(title: "交材料", startLocal: nil, timeZone: "Asia/Shanghai", reminderMinutes: nil, missing: ["具体时间"]), calendarID: "fixture-calendar")
        quickModel.drafts = [undated]; quickModel.stage = .review
        quickModel.applyQuickTime(DueWindow(day: .tomorrow), to: undated.id)
        check("one tap fills a missing time locally and leaves the draft addable",
              quickModel.drafts[0].event.startLocal != nil && quickModel.drafts[0].event.missing.isEmpty
              && quickModel.drafts[0].event.isPointReminder && quickModel.canWrite && !quickModel.drafts[0].reviewed)
        check("the local timing choice explains itself in the review note",
              DraftValidator.reviewNotes(quickModel.drafts[0]).contains { $0.contains("明天") })
        let filled = quickModel.drafts[0].event
        quickModel.isDemo = true
        quickModel.applyQuickTime(DueWindow(day: .asap), to: undated.id)
        check("the interface example cannot be edited by the timing shortcuts", quickModel.drafts[0].event == filled)
        quickModel.isDemo = false
        let attachmentModel = AppModel(directory: root.appendingPathComponent("visionGate"), calendar: FixtureCalendar(),
                                       readKey: { _ in "fixture" }, extractor: { _, _, _, _, _, _ in Extraction(events: []) }, integrateSystem: false)
        attachmentModel.text = "看附件"
        let noticeView = NSTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
        noticeView.string = "教务通知：请各班在本周内完成学业指导会的报名登记，逾期不再受理。"
        attachmentModel.attachments = [Attachment(name: "notice.pdf", data: noticeView.dataWithPDF(inside: noticeView.bounds),
                                                  kind: "pdf", pageCount: 1, firstPage: 1, lastPage: 1,
                                                  hasTextLayer: true, sendAsText: true)]
        var gateAlerts: [String] = []
        attachmentModel.presentFailure = { title, _ in gateAlerts.append(title) }
        attachmentModel.analyze()
        await settle { !attachmentModel.isGenerating }
        check("a text PDF does not require a verified vision model", !gateAlerts.contains("无法开始生成"))
        attachmentModel.attachments[0].sendAsText = false
        gateAlerts = []
        attachmentModel.analyze()
        await settle { !attachmentModel.isGenerating }
        check("a rasterized PDF is allowed without prior image verification", !gateAlerts.contains("无法开始生成"))
        // Tasks belong in Reminders once the user has authorized a list, and nowhere else before that.
        func taskModel(_ name: String, authorized: Bool, list: String?, enabled: Bool = true) -> (AppModel, FixtureCalendar) {
            let calendar = FixtureCalendar(); calendar.hasReminderAccess = authorized
            let model = AppModel(directory: root.appendingPathComponent(name), calendar: calendar,
                                 readKey: { _ in "fixture" }, extractor: { _, _, _, now, zone, _ in
                TimingResolver.apply(to: Extraction(events: [.init(title: "办理团组织关系转入", startLocal: nil, endLocal: nil,
                                                                  timeZone: zone, reminderMinutes: 0, source: "请尽快办理",
                                                                  kind: "task", dueDay: "asap")]),
                                     now: now, fallbackTimeZone: zone)
            }, integrateSystem: false)
            model.preferences.calendarID = "fixture-calendar"
            model.preferences.sendTasksToReminders = enabled
            model.preferences.reminderListID = list
            model.refreshCalendars()
            model.text = "还没有办理团组织关系转入，请尽快办理"
            return (model, calendar)
        }
        let (taskReady, taskCalendar) = taskModel("taskReminders", authorized: true, list: "fixture-list")
        taskReady.preferences.runInBackground = true; taskReady.preferences.confirmBeforeAdding = false
        var taskHides = 0; taskReady.hidePanel = { taskHides += 1 }; taskReady.panelIsVisible = { taskHides == 0 }
        taskReady.analyze()
        await settle { !taskReady.isGenerating && taskCalendar.saveCount > 0 }
        await Task.yield()
        check("a task goes to the chosen Reminders list once it is authorized",
              taskCalendar.reminderSaveCount == 1 && taskCalendar.saveCount == 1
              && taskReady.receipts.first?.draft.usesReminders == true
              && taskReady.receipts.first?.draft.calendarID == "fixture-list")
        let (taskUnauthorized, unauthorizedCalendar) = taskModel("taskCalendarFallback", authorized: false, list: nil)
        taskUnauthorized.preferences.runInBackground = true; taskUnauthorized.preferences.confirmBeforeAdding = false
        var fallbackHides = 0; taskUnauthorized.hidePanel = { fallbackHides += 1 }; taskUnauthorized.panelIsVisible = { fallbackHides == 0 }
        taskUnauthorized.analyze()
        await settle { !taskUnauthorized.isGenerating && unauthorizedCalendar.saveCount > 0 }
        await Task.yield()
        check("without Reminders access the task still reaches the calendar instead of being lost",
              unauthorizedCalendar.saveCount == 1 && unauthorizedCalendar.reminderSaveCount == 0
              && taskUnauthorized.receipts.first?.draft.usesReminders == false)
        let (switchModel, switchCalendar) = taskModel("taskSwitch", authorized: true, list: "fixture-list")
        switchModel.preferences.confirmBeforeAdding = true
        switchModel.analyze()
        await settle { switchModel.stage == .review && !switchModel.isGenerating }
        let switched = switchModel.drafts[0].id
        check("a task draft names its Reminders destination", switchModel.destinationName(switchModel.drafts[0]).contains("测试清单"))
        switchModel.setDestination(false, for: switched)
        check("one click moves a task back to the calendar",
              switchModel.drafts[0].usesReminders == false && switchModel.drafts[0].calendarID == "fixture-calendar"
              && switchModel.destinationName(switchModel.drafts[0]).contains("测试日历"))
        switchModel.setDestination(true, for: switched)
        switchModel.confirmAndWriteSelected()
        await settle { switchCalendar.saveCount > 0 }
        check("the destination chosen in review is the one written", switchCalendar.reminderSaveCount == 1)
        let (blockedModel, blockedCalendar) = taskModel("taskNeedsPermission", authorized: false, list: "fixture-list")
        blockedModel.remindersAuthorized = true // A stale authorization must not be trusted at write time.
        blockedModel.preferences.confirmBeforeAdding = true
        blockedModel.analyze()
        await settle { blockedModel.stage == .review && !blockedModel.isGenerating }
        check("a Reminders draft asks for its own permission instead of the calendar's",
              blockedModel.reviewActionTitle == "允许提醒事项访问")
        blockedModel.confirmAndWriteSelected()
        await settle { blockedCalendar.reminderAccessRequests == 1 }
        check("confirming without Reminders access requests it without writing",
              blockedCalendar.reminderAccessRequests == 1 && blockedCalendar.saveCount == 0)

        // Repeats and deadlines reach the writer as one series with the alarms they promised.
        let seriesCalendar = FixtureCalendar()
        let seriesModel = AppModel(directory: root.appendingPathComponent("series"), calendar: seriesCalendar, integrateSystem: false)
        seriesModel.preferences.calendarID = "fixture-calendar"; seriesModel.preferences.checkConflicts = false
        let lesson = Draft(event: .init(title: "高等数学", startLocal: "2035-09-17T08:00:00", endLocal: "2035-09-17T09:40:00",
                                        timeZone: "Asia/Shanghai", reminderMinutes: 15,
                                        repeatRule: "weekly", repeatDays: [3, 5], repeatUntil: "2036-01-15"),
                           calendarID: "fixture-calendar")
        seriesModel.drafts = [lesson]; seriesModel.stage = .review
        check("a timetable is addable as one repeating draft", seriesModel.canWrite && lesson.event.recurrence?.days == [3, 5])
        seriesModel.confirmAndWriteSelected()
        await settle { seriesCalendar.saveCount > 0 }
        check("the repeating draft is written once and recorded with its rule",
              seriesCalendar.saveCount == 1 && seriesModel.receipts.first?.draft.event.recurrence?.rule == .weekly)
        var broken = lesson; broken.id = UUID(); broken.event.repeatUntil = "2020-01-01"
        seriesModel.drafts = [broken]; seriesModel.stage = .review
        check("a repeat that ends before it starts blocks instead of writing a single event",
              !DraftValidator.errorsAfterReview(broken).isEmpty && !seriesModel.canWrite)
        // A message that changes or cancels an existing event never acts on its own.
        let original = CalendarMatch(id: "existing-1", title: "组会", startLocal: "2035-09-23T14:00:00",
                                     endLocal: "2035-09-23T15:00:00", allDay: false, timeZone: "Asia/Shanghai",
                                     calendarName: "工作", partOfSeries: false)
        let sibling = CalendarMatch(id: "existing-2", title: "组会准备", startLocal: "2035-09-23T16:00:00",
                                    endLocal: "2035-09-23T17:00:00", allDay: false, timeZone: "Asia/Shanghai",
                                    calendarName: "课程", partOfSeries: false)
        func changeModel(_ name: String, action: EventAction, candidates: [CalendarMatch],
                         start: String? = "2035-09-25T15:00:00") -> (AppModel, FixtureCalendar) {
            let calendar = FixtureCalendar(); calendar.candidates = candidates
            let model = AppModel(directory: root.appendingPathComponent(name), calendar: calendar,
                                 readKey: { _ in "fixture" }, extractor: { _, _, _, _, zone, _ in
                var event = ExtractedEvent(title: "组会", startLocal: start, endLocal: nil, timeZone: zone,
                                           source: "组会改期", action: action.rawValue, targetTitle: "组会",
                                           targetStartLocal: "2035-09-23")
                if action == .cancel { event.startLocal = nil; event.reminderMinutes = nil }
                return Extraction(events: [event])
            }, integrateSystem: false)
            model.preferences.calendarID = "fixture-calendar"; model.preferences.checkConflicts = false
            model.text = "组会改到周四下午三点"
            return (model, calendar)
        }
        for action in [EventAction.update, EventAction.cancel] {
            let (model, calendar) = changeModel("auto-" + action.rawValue, action: action, candidates: [original])
            model.preferences.runInBackground = true; model.preferences.confirmBeforeAdding = false
            var alerts: [String] = []; var hides = 0
            model.presentFailure = { title, _ in alerts.append(title) }
            model.hidePanel = { hides += 1 }; model.panelIsVisible = { hides == 0 }
            model.analyze()
            await settle { !model.isGenerating }
            await Task.yield()
            check("a \(action.rawValue) is never carried out in the background",
                  calendar.saveCount == 0 && calendar.changed.isEmpty && model.stage == .review
                  && alerts == ["需要你确认的改动"])
            check("the \(action.rawValue) draft waits with its target selected",
                  model.drafts.count == 1 && model.drafts[0].target?.id == original.id && model.canWrite)
        }
        let (single, singleCalendar) = changeModel("changeSingle", action: .update, candidates: [original])
        single.preferences.confirmBeforeAdding = true
        single.analyze()
        await settle { single.stage == .review && !single.isGenerating }
        check("one clear candidate is preselected and named on the button",
              single.drafts.first?.target?.id == original.id && single.reviewActionTitle == "确认改期")
        single.confirmAndWriteSelected()
        await settle { singleCalendar.changed.count == 1 }
        check("confirming a reschedule sends exactly one change with its target",
              singleCalendar.changed.count == 1 && singleCalendar.changed[0].0 == "update"
              && singleCalendar.changed[0].1.target?.id == original.id
              && single.receipts.first?.previous?.startLocal == original.startLocal)
        let (ambiguous, ambiguousCalendar) = changeModel("changeAmbiguous", action: .cancel, candidates: [original, sibling])
        ambiguous.preferences.confirmBeforeAdding = true
        ambiguous.analyze()
        await settle { ambiguous.stage == .review && !ambiguous.isGenerating }
        check("two candidates are never resolved by guessing",
              ambiguous.drafts.first?.targetID == nil && !ambiguous.canWrite && ambiguous.drafts.first?.matches?.count == 2)
        ambiguous.confirmAndWriteSelected()
        check("confirming without a chosen target writes nothing", ambiguousCalendar.changed.isEmpty)
        if let draft = ambiguous.drafts.first { ambiguous.selectTarget(sibling.id, for: draft.id) }
        check("the chosen candidate is the one that will be acted on",
              ambiguous.drafts.first?.target?.id == sibling.id && ambiguous.canWrite
              && ambiguous.reviewActionTitle == "确认取消这条日程")
        ambiguous.confirmAndWriteSelected()
        await settle { ambiguousCalendar.changed.count == 1 }
        check("a cancellation removes only the event that was chosen",
              ambiguousCalendar.changed.count == 1 && ambiguousCalendar.changed[0].0 == "cancel"
              && ambiguousCalendar.changed[0].1.target?.id == sibling.id)
        let (moved, movedCalendar) = changeModel("changeMoved", action: .update, candidates: [original])
        moved.preferences.confirmBeforeAdding = true
        moved.analyze()
        await settle { moved.stage == .review && !moved.isGenerating }
        var movedTarget = original; movedTarget.startLocal = "2035-09-23T17:30:00"
        movedCalendar.candidates = [movedTarget]
        var movedAlerts: [String] = []; moved.presentFailure = { title, _ in movedAlerts.append(title) }
        moved.confirmAndWriteSelected()
        check("a target that moved since it was shown stops the operation",
              movedCalendar.changed.isEmpty && movedAlerts == ["目标日程已变化"])
        let (orphan, orphanCalendar) = changeModel("changeOrphan", action: .update, candidates: [])
        orphan.preferences.confirmBeforeAdding = true
        orphan.analyze()
        await settle { orphan.stage == .review && !orphan.isGenerating }
        check("a change with no match refuses to act", !orphan.canWrite && (orphan.drafts.first?.matches ?? []).isEmpty)
        if let draft = orphan.drafts.first { orphan.convertToAddition(draft.id) }
        check("an unmatched reschedule can become a plain new event",
              orphan.drafts.first?.intent == .add && orphan.drafts.first?.calendarID == "fixture-calendar" && orphan.canWrite)
        orphan.confirmAndWriteSelected()
        await settle { orphanCalendar.saveCount == 1 }
        check("the converted draft is written as an addition, not a change",
              orphanCalendar.saveCount == 1 && orphanCalendar.changed.isEmpty)

        // Foreground optimistic add -> lightweight receipt -> shift time -> instant undo.
        let optCalendar = FixtureCalendar()
        let optModel = AppModel(directory: root.appendingPathComponent("optimisticReceipt"), calendar: optCalendar,
                                readKey: { _ in "fixture" }, extractor: { _, _, _, _, zone, _ in
            Extraction(events: [.init(title: "产品讨论", startLocal: "2035-06-18T14:00:00", endLocal: nil, timeZone: zone, reminderMinutes: 15)])
        }, integrateSystem: false)
        optModel.preferences.calendarID = "fixture-calendar"
        optModel.preferences.confirmBeforeAdding = false
        optModel.preferences.runInBackground = false
        optModel.text = "明天下午两点产品讨论"
        optModel.analyze()
        await settle { !optModel.isGenerating && optModel.stage == .receipt }
        check("foreground optimistic add writes once and presents receipt verification",
              optCalendar.saveCount == 1 && optModel.stage == .receipt && optModel.text.isEmpty && optModel.batchReceipts.count == 1)
        if let receipt = optModel.batchReceipts.first {
            optModel.shiftSavedReceipt(receipt, minutes: 60)
            check("saved receipt can be shifted in place",
                  optModel.batchReceipts.first?.draft.event.startLocal == "2035-06-18T15:00:00"
                  && optModel.batchReceipts.first?.fingerprint == "fp-rescheduled")
            if let shifted = optModel.batchReceipts.first {
                optModel.undo(shifted)
                check("saved receipt can be undone directly",
                      optModel.batchReceipts.first?.status == "undone")
            }
        }

        // Vision OCR fallback on HTTP 400 unsupported-image error.
        let ocrCalendar = FixtureCalendar()
        let probeJPEG = (try? AttachmentProcessor.probeImage(code: "OCR888")) ?? Data()
        var ocrCalls = 0
        let ocrModel = AppModel(directory: root.appendingPathComponent("ocrFallback"), calendar: ocrCalendar,
                                readKey: { _ in "fixture" }, extractor: { input, config, _, _, zone, _ in
            ocrCalls += 1
            if !input.images.isEmpty {
                let diag = DiagnosticEntry(providerID: config.id, providerName: config.name, model: config.model,
                                           httpStatus: 400, rawResponseSnippet: "image not supported", errorMessage: "HTTP 400")
                throw LLMClientError("HTTP 400：不支持图片", diagnostic: diag)
            }
            guard input.text.contains("OCR888") else { throw AppError("missing OCR text") }
            return Extraction(events: [.init(title: "截图日程", startLocal: "2035-06-19T10:00:00", endLocal: nil, timeZone: zone)])
        }, integrateSystem: false)
        ocrModel.preferences.calendarID = "fixture-calendar"
        ocrModel.preferences.confirmBeforeAdding = false
        ocrModel.attachments = [Attachment(name: "shot.jpg", data: probeJPEG, kind: "image")]
        ocrModel.text = "看截图"
        ocrModel.analyze()
        await settle { !ocrModel.isGenerating && ocrModel.stage == .receipt }
        check("image request automatically falls back to Vision OCR and succeeds",
              ocrCalls == 2 && ocrCalendar.saveCount == 1
              && (ocrModel.batchReceipts.first?.draft.event.timingNote?.contains("本机文字识别") == true)
              && ocrModel.diagnostics.first?.usedLocalOCR == true)

        // Raw text fallback saves directly when model fails or returns empty.
        let fallbackCalendar = FixtureCalendar()
        let fallbackModel = AppModel(directory: root.appendingPathComponent("rawFallback"), calendar: fallbackCalendar, integrateSystem: false)
        fallbackModel.preferences.calendarID = "fixture-calendar"
        fallbackModel.text = "周五交报销单"
        fallbackModel.saveRawTextFallback()
        check("raw text fallback saves as a task and opens receipt",
              fallbackCalendar.saveCount == 1 && fallbackModel.stage == .receipt && fallbackModel.batchReceipts.first?.draft.event.title == "周五交报销单")

        for scenario in ["emptyLocal", "offlineLocal", "limitLocal", "timeoutLocal", "unconfigured", "reviewLocal", "noCaption", "duplicateLocal"] {
            let fixture = FixtureCalendar()
            var calls = 0, waits = 0
            let local = AppModel(directory: root.appendingPathComponent(scenario), calendar: fixture,
                                 readKey: { _ in ["unconfigured", "noCaption"].contains(scenario) ? "" : "fixture" },
                                 extractor: { _, config, _, _, _, _ in
                calls += 1
                if scenario == "timeoutLocal" { throw URLError(.timedOut) }
                if scenario == "offlineLocal" { throw URLError(.notConnectedToInternet) }
                if scenario == "limitLocal" {
                    let diagnostic = DiagnosticEntry(providerID: config.id, providerName: "fixture", model: "fixture", httpStatus: 429)
                    throw LLMClientError("Limited", diagnostic: diagnostic, retryAfter: 15)
                }
                return Extraction(events: [])
            }, integrateSystem: false)
            local.waitForConnection = { waits += 1; return false }
            local.waitForRetry = { _ in waits += 1 }
            local.preferences.calendarID = "fixture-calendar"
            local.preferences.confirmBeforeAdding = scenario == "reviewLocal"
            local.preferences.runInBackground = false
            local.text = "明天下午三点开会，提前半小时提醒我"
            if scenario == "noCaption" { local.addPastedImage(Data([0, 1, 2])) }
            local.analyze()
            await settle { !local.isGenerating }
            if scenario == "noCaption" {
                check("a failed caption with attachments cannot become a local write", fixture.saveCount == 0 && local.attachments.count == 1 && calls == 0)
            } else if scenario == "reviewLocal" {
                check("local recovery respects manual review", fixture.saveCount == 0 && local.stage == .review && local.drafts.first?.event.title == "开会")
            } else {
                check("\(scenario) handles a simple appointment locally without another model request",
                      fixture.saveCount == 1 && local.stage == .receipt && waits == 0 && calls == (scenario == "unconfigured" ? 0 : 1)
                      && local.batchReceipts.first?.draft.event.allReminderMinutes == [30]
                      && local.batchReceipts.first?.draft.event.timingNote?.contains("本机整理") == true)
            }
            if scenario == "duplicateLocal" {
                local.returnToInput()
                local.text = "明天下午三点开会，提前半小时提醒我"
                local.analyze()
                await settle { !local.isGenerating }
                check("a repeated restored local item requires confirmation", fixture.saveCount == 1 && local.stage == .review && local.drafts.first?.duplicateReason != nil)
            }
        }
        let settingGate = FixtureRequest()
        let settingCalendar = FixtureCalendar()
        let changed = AppModel(directory: root.appendingPathComponent("capturePolicy"), calendar: settingCalendar,
                               readKey: { _ in "fixture" }, extractor: { _, _, _, _, _, _ in try await settingGate.run() },
                               integrateSystem: false)
        changed.panelIsVisible = { false }
        changed.preferences.runInBackground = true
        changed.preferences.calendarID = "fixture-calendar"
        changed.text = "Synthetic policy test"; changed.analyze()
        await settle { settingGate.gate != nil }
        changed.nextText = "Second"; changed.enqueueText()
        changed.preferences.reminderListID = "new-list"
        settingGate.finish()
        await settle { !changed.isGenerating }
        check("a destination switch during extraction pauses both the current write and the remaining queue",
              settingCalendar.saveCount == 0 && changed.stage == .review && changed.pendingTexts.count == 1 && settingGate.calls == 1)

        runTimingChecks(root: root, check: check)
        runDayPartWorkflowChecks(root: root, check: check)
        runLocalChecks(root: root, check: check)
        print("\n\(passed) workflow checks passed, \(failed) failed. Injected model and calendar only; no network, Keychain or real calendar access.")
        return failed == 0 ? 0 : 1
    }
}
