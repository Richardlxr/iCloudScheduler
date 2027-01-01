import AppKit
import Combine
import UniformTypeIdentifiers
import EventKit
import ServiceManagement
import SchedulerCore

enum CaptureStage { case input, analyzing, review, receipt, history, notes, adjustment }

struct AdjustmentPreview: Identifiable {
    var id: UUID { receipt.id }
    let receipt: OperationReceipt
    let proposed: ExtractedEvent?
    let problem: String?
}
enum SettingsPage: String, CaseIterable, Identifiable {
    case general = "通用", models = "模型配置", calendar = "日历与提醒", time = "常用时间", privacy = "隐私与数据", updates = "软件更新"
    var id: String { rawValue }
    var icon: String { switch self { case .general: "slider.horizontal.3"; case .models: "cpu"; case .calendar: "calendar"; case .time: "clock"; case .privacy: "checkmark.shield"; case .updates: "arrow.triangle.2.circlepath" } }
}

@MainActor
final class AppModel: ObservableObject {
    typealias Extractor = (PreparedInput, ProviderConfig, String, Date, String, Int) async throws -> Extraction
    @Published var preferences = AppPreferences()
    @Published var text = ""
    @Published private(set) var localNotes: [LocalNote] = []
    @Published private(set) var recentNoteID: UUID?
    @Published private(set) var adjustments: [AdjustmentPreview] = []
    @Published var adjustmentID: UUID?
    private var activeID = UUID()
    @Published var nextText = ""
    @Published private(set) var pendingTexts: [PendingText] = []
    private var submitted: Date?
    // Never persist providers, endpoints or learning history with the queue.
    private struct CapturePolicy: Equatable {
        let config: ProviderConfig
        let calendarID: String
        let reminderListID: String?
        let tasksToReminders: Bool
        let timeZone: String
        let reminder: Int
        let allDay: AllDayReminder
        let timePreferences: TimePreferences
        let background: Bool
        let confirm: Bool
    }

    private var capturePolicy: CapturePolicy {
        CapturePolicy(config: activeConfig, calendarID: preferences.calendarID,
                      reminderListID: preferences.reminderListID, tasksToReminders: preferences.sendTasksToReminders,
                      timeZone: preferences.timeZone, reminder: preferences.reminderMinutes, allDay: preferences.allDayReminder,
                      timePreferences: preferences.timePreferences, background: preferences.runInBackground,
                      confirm: preferences.confirmBeforeAdding)
    }
    private var queuedPolicies: [UUID: CapturePolicy] = [:]
    private var pendingAttachments: [UUID: [Attachment]] = [:]
    @Published private(set) var needsOriginalAttachment = false
    @Published var attachments: [Attachment] = []
    @Published var drafts: [Draft] = []
    @Published var questions: [String] = []
    @Published var stage = CaptureStage.input
    @Published var errorMessage: String?
    @Published var statusMessage = ""
    @Published var calendars: [CalendarChoice] = []
    @Published var calendarAuthorized = false
    @Published var reminderLists: [CalendarChoice] = []
    @Published var remindersAuthorized = false
    @Published var settingsPage = SettingsPage.models
    @Published var selectedPreset = "kimi"
    @Published var configDraft = ProviderConfig(preset: ProviderPreset.all[1])
    @Published var keyDraft = ""
    @Published var configMessage = ""
    @Published var testing = false
    @Published var availableModels: [String] = []
    @Published private var configuredProviderIDs: Set<String> = []
    @Published var writing = false
    @Published private(set) var isGenerating = false
    @Published var activityLabel = "准备就绪"
    @Published var receipts: [OperationReceipt] = []
    @Published var batchReceipts: [OperationReceipt] = []
    @Published var inspectingBatchID: UUID?
    @Published private(set) var verifyingIDs = Set<UUID>()
    @Published var diagnostics: [DiagnosticEntry] = []
    @Published var editingID: UUID?
    @Published var expandingEditor = false
    @Published var isDemo = false
    @Published var loginEnabled = false
    @Published var shortcutRecording = false
    @Published var shortcutError = ""
    var showSettings: (() -> Void)?
    var hidePanel: (() -> Void)?
    var resizePanel: (() -> Void)?
    var presentSuccess: ((WriteNotice) -> Void)?
    var presentFailure: ((String, String) -> Void)?
    var panelIsVisible: () -> Bool = { true }
    var registerShortcut: ((UInt32, UInt32) -> Bool)?
    private var store: LocalStore?
    let calendar: any CalendarAccess
    private let readKey: (String) throws -> String
    private let extractWithDiag: (PreparedInput, ProviderConfig, String, Date, String, Int, Bool, TimePreferences) async throws -> ExtractionResult
    private let client = LLMClient()
    var waitForConnection: () async -> Bool = { await Connectivity.waitForPath() }
    var waitForRetry: (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }
    private var generation: Task<Void, Never>?
    private var revision = UUID()
    private var configRevision = UUID()
    private var configTask: Task<Void, Never>?
    private var storeObserver: NSObjectProtocol?
    let smokeMode: Bool

    init(directory: URL? = nil, calendar: (any CalendarAccess)? = nil,
         readKey: @escaping (String) throws -> String = { try KeychainStore.read(provider: $0) },
         extractor: Extractor? = nil, integrateSystem: Bool = true) {
        self.calendar = calendar ?? CalendarRepository(); self.readKey = readKey
        if let custom = extractor {
            self.extractWithDiag = { input, config, key, now, zone, reminder, usedLocalOCR, _ in
                let result = try await custom(input, config, key, now, zone, reminder)
                let diag = DiagnosticEntry(providerID: config.id, providerName: config.name, model: config.model,
                                           httpStatus: 200, usedFallbackParams: false, usedLocalOCR: usedLocalOCR,
                                           parsedEventCount: result.events.count, rawResponseSnippet: "")
                return ExtractionResult(extraction: result, diagnostic: diag)
            }
        } else {
            self.extractWithDiag = { input, config, key, now, zone, reminder, usedLocalOCR, timeRules in
                try await LLMClient().extractWithDiagnostics(input: input, config: config, key: key, now: now, timeZone: zone, reminder: reminder, usedLocalOCR: usedLocalOCR, preferences: timeRules)
            }
        }
        smokeMode = !integrateSystem || CommandLine.arguments.contains("--ui-smoke")
        do {
            let local = try LocalStore(directory: directory); store = local
            preferences = try local.loadPreferences()
            try local.prune(); receipts = try local.receipts()
            diagnostics = local.loadDiagnostics()
            if preferences.keepDraft, let saved = try local.loadDraft() {
                pendingTexts = (saved.pendingTexts ?? []).filter { $0.submitted > Date().addingTimeInterval(-7 * 86400) }
                submitted = saved.submitted
                nextText = saved.nextText ?? ""
                // Never restore a consumed draft: the journal is authoritative after a crash.
                let consumed = Set(receipts.filter { $0.status != "failed" }.map { $0.draft.id })
                pendingTexts = pendingTexts.compactMap { item in
                    guard let list = item.drafts, !list.isEmpty else { return item }
                    var copy = item
                    copy.drafts = Self.remaining(list, removing: consumed)
                    return copy.drafts?.isEmpty == true ? nil : copy
                }
                let savedNote = try saved.activeID.map { try !local.notes(id: $0).isEmpty } ?? false
                let submittedChange = saved.activeID.map { id in receipts.contains { $0.adjustmentRequestID == id } } ?? false
                if savedNote || submittedChange || (!saved.drafts.isEmpty && saved.drafts.allSatisfy({ consumed.contains($0.id) })) {
                    submitted = nil
                    if pendingTexts.isEmpty && nextText.isEmpty { try local.clearDraft() }
                    else { try local.saveDraft(.init(text: "", drafts: [], questions: [], pendingTexts: pendingTexts, nextText: nextText)) }
                } else {
                    activeID = saved.activeID ?? UUID()
                    text = saved.text
                    drafts = Self.remaining(saved.drafts, removing: consumed)
                    needsOriginalAttachment = saved.needsOriginalAttachment == true
                    questions = saved.questions
                    if !drafts.isEmpty {
                        refreshExpiredDayPartReminders()
                        stage = .review
                    }
                }
            }
        } catch { errorMessage = error.localizedDescription; store = nil }
        selectedPreset = preferences.activeProvider
        configDraft = preferences.providers.first { $0.id == selectedPreset } ?? ProviderConfig(preset: ProviderPreset.all[1])
        if !smokeMode {
            configuredProviderIDs = Set(preferences.providers.filter { KeychainStore.contains(provider: $0.id) }.map(\.id))
        }
        if !smokeMode {
            refreshCalendars()
            for receipt in receipts where receipt.status == "prepared" || receipt.status == "uncertain" || receipt.readBack == false {
                scheduleReadBack(receipt)
            }
        }
        loginEnabled = !smokeMode && SMAppService.mainApp.status == .enabled
        storeObserver = NotificationCenter.default.addObserver(forName: .EKEventStoreChanged, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.refreshCalendars(); self?.refreshConflicts() }
        }
    }
    var activeConfig: ProviderConfig { preferences.providers.first { $0.id == preferences.activeProvider } ?? configDraft }
    var configuredProviders: [ProviderConfig] {
        preferences.providers.filter { configuredProviderIDs.contains($0.id) && !$0.model.isEmpty && !$0.baseURL.isEmpty }
    }
    func activateProvider(_ id: String) {
        guard stage != .analyzing, !writing, configuredProviders.contains(where: { $0.id == id }) else { return }
        do {
            guard let store else { throw AppError("本机配置存储不可用。") }
            var updated = preferences; updated.activeProvider = id
            try store.savePreferences(updated); preferences = updated
        } catch { errorMessage = error.localizedDescription }
    }
    var referenceDate: Date? { submitted }
    var sourceLocked: Bool { drafts.contains { $0.hasProcessedSiblings == true } }
    var canAnalyze: Bool { !writing && !isGenerating && stage == .input && drafts.isEmpty && !needsOriginalAttachment && (!text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty) }
    var selectedDrafts: [Draft] { drafts.filter(\.selected) }
    var canWrite: Bool {
        !isDemo && !writing && !isGenerating && editingID == nil && !selectedDrafts.isEmpty &&
        selectedDrafts.allSatisfy { DraftValidator.errors($0).isEmpty }
    }
    var reviewNeedsAcknowledgment: Bool {
        !questions.isEmpty || selectedDrafts.contains { !$0.conflicts.isEmpty || !DraftValidator.reviewNotes($0).isEmpty }
    }
    /// What the selected drafts will do, used for the button and for the warnings around it.
    var selectedIntents: Set<EventAction> { Set(selectedDrafts.map(\.intent)) }
    var reviewActionTitle: String {
        if writing { return "正在处理…" }
        if selectedDrafts.contains(where: { !$0.usesReminders }), !calendar.hasAccess { return "允许日历访问" }
        if selectedDrafts.contains(where: \.usesReminders), !calendar.hasReminderAccess { return "允许提醒事项访问" }
        if editingID != nil { return "请先完成编辑" }
        if selectedDrafts.contains(where: { !DraftValidator.errorsAfterReview($0).isEmpty }) { return "补全后处理" }
        let intents = selectedIntents
        if intents == [.cancel] { return selectedDrafts.count == 1 ? "确认取消这条日程" : "确认取消 \(selectedDrafts.count) 条日程" }
        if intents == [.update] { return selectedDrafts.count == 1 ? "确认改期" : "确认改期 \(selectedDrafts.count) 项" }
        if intents.contains(where: \.touchesExistingEvent) { return "确认处理 \(selectedDrafts.count) 项" }
        if selectedDrafts.contains(where: { $0.duplicateReason != nil }) { return "确认再次添加" }
        if selectedDrafts.contains(where: { $0.overwrites != nil }) {
            return selectedDrafts.count == 1 ? "覆盖已有日程" : "确认处理 \(selectedDrafts.count) 项（含覆盖）"
        }
        if selectedDrafts.contains(where: { !$0.conflicts.isEmpty }) { return selectedDrafts.count == 1 ? "仍然添加" : "仍然添加 \(selectedDrafts.count) 项" }
        if selectedDrafts.allSatisfy(\.usesReminders) { return "加入提醒事项" }
        if selectedDrafts.contains(where: \.usesReminders) { return "添加 \(selectedDrafts.count) 项" }
        return selectedDrafts.count == 1 ? "添加到日历" : "添加 \(selectedDrafts.count) 项到日历"
    }
    func confirmAndWriteSelected() {
        guard !writing, !isGenerating, editingID == nil, !selectedDrafts.isEmpty else { return }
        if selectedDrafts.contains(where: { !$0.usesReminders }) {
            guard calendar.hasAccess else { authorizeCalendar(); return }
        }
        if selectedDrafts.contains(where: \.usesReminders), !calendar.hasReminderAccess { authorizeReminders(); return }
        if let incomplete = selectedDrafts.first(where: { !DraftValidator.errorsAfterReview($0).isEmpty }) {
            // A change is fixed by choosing the right existing event, not by editing fields.
            guard !incomplete.intent.touchesExistingEvent else {
                reportFailure("还不能执行这项改动", DraftValidator.errorsAfterReview(incomplete).joined(separator: "\n"))
                return
            }
            editingID = incomplete.id; resizePanel?()
            return
        }
        // Refresh before acknowledging. If the conflict changed since it was shown, display it first.
        let previous = selectedDrafts.map { $0.conflicts }
        let priorDuplicates = selectedDrafts.map(\.duplicateReason)
        let priorOverwrites = selectedDrafts.map(\.overwrites)
        detectRepeatedAdditions()
        refreshConflicts(notify: false)
        guard previous == selectedDrafts.map({ $0.conflicts }) else {
            reportFailure("冲突已变化", "请检查更新后的冲突，再选择仍然添加。"); return
        }
        guard priorOverwrites == selectedDrafts.map(\.overwrites) else {
            reportFailure("已有日程已变化", "日历里可覆盖的相同日程有变化，请核对后再确认。"); return
        }
        if selectedDrafts.map(\.duplicateReason) != priorDuplicates && selectedDrafts.contains(where: { $0.duplicateReason != nil }) {
            reportFailure("可能重复", "近期记录里有相同的安排，请核对后确认。")
            return
        }
        if selectedDrafts.contains(where: { $0.intent.touchesExistingEvent }) {
            // The target may have moved since it was listed; re-match and stop if anything changed.
            let shown = selectedDrafts.map { $0.target }
            resolveTargets()
            guard shown == selectedDrafts.map({ $0.target }) else {
                reportFailure("目标日程已变化", "日历中的对应日程发生了变化，请重新核对后再确认。"); return
            }
        }
        for i in drafts.indices where drafts[i].selected {
            drafts[i].reviewed = true; drafts[i].conflictAcknowledged = true
        }
        writeSelected(dismissWhenClean: true)
    }
    func deleteSelectedDrafts() {
        guard !writing, !isGenerating, editingID == nil, !selectedDrafts.isEmpty else { return }
        do {
            try finishDraftOperation(removing: Set(selectedDrafts.map(\.id)), hideAfter: true)
            activityLabel = "已删除待添加日程"
        } catch {
            reportFailure("草稿删除未完成", error.localizedDescription)
        }
    }
    private static func remaining(_ items: [Draft], removing ids: Set<UUID>) -> [Draft] {
        let partial = items.contains { ids.contains($0.id) }
        return items.compactMap { draft in
            guard !ids.contains(draft.id) else { return nil }
            var result = draft
            if partial { result.hasProcessedSiblings = true }
            return result
        }
    }

    private func finishDraftOperation(removing ids: Set<UUID>, hideAfter: Bool) throws {
        guard let store else { throw AppError("本机存储不可用，无法清理这次输入。") }
        let pending = Self.remaining(drafts, removing: ids)
        // Persist the end of the operation before dismissing, including for background writes.
        try saveSession(store, text: pending.isEmpty ? "" : text, drafts: pending,
                        questions: pending.isEmpty ? [] : questions, containsAttachments: !pending.isEmpty && (!attachments.isEmpty || needsOriginalAttachment))
        if pending.isEmpty { submitted = nil; needsOriginalAttachment = false }
        drafts = pending; editingID = nil; errorMessage = nil; statusMessage = ""
        if hideAfter {
            batchReceipts = []
            if pending.isEmpty {
                text = ""; attachments = []; questions = []; isDemo = false
                setStage(.input)
            } else {
                setStage(.review)
            }
            if panelIsVisible() { hidePanel?() }
        } else {
            if pending.isEmpty {
                text = ""; attachments = []; questions = []; isDemo = false
            }
            setStage(.receipt)
        }
    }
    var panelHeight: CGFloat {
        switch stage {
        case .input: inputHeight
        case .analyzing: 310
        case .review: reviewHeight
        case .receipt: receiptHeight
        case .history: expandingEditor ? 630 : 440
        case .notes: 440
        case .adjustment: adjustments.count > 1 ? 540 : 375
        }
    }

    var inputHeight: CGFloat {
        var height: CGFloat = pendingTexts.isEmpty ? 318 : 368
        if submitted != nil || !nextText.isEmpty { height += 52 }
        if needsOriginalAttachment { height += 54 }
        if errorMessage != nil { height += 84 }
        for attachment in attachments {
            height += attachment.kind == "pdf" ? 98 : 60
        }
        return min(600, height)
    }
    var reviewHeight: CGFloat {
        var height: CGFloat = 230
        for draft in drafts {
            let notes = DraftValidator.reviewNotes(draft)
            let lines = notes.joined().count / 46 + (notes.isEmpty ? 0 : 1)
            height += 270 + CGFloat(lines) * 20
            if draft.event.startLocal == nil && !draft.intent.touchesExistingEvent { height += 40 }
            if draft.intent.touchesExistingEvent { height += 60 + CGFloat(max(1, (draft.matches ?? []).count)) * 42 }
            if !draft.conflicts.isEmpty { height += 52 }
            if !DraftValidator.errorsAfterReview(draft).isEmpty { height += 45 }
        }
        if editingID != nil { return 610 }
        if !questions.isEmpty { height += 50 }
        return min(660, max(320, height))
    }
    var receiptHeight: CGFloat {
        let items = batchReceipts
        if items.isEmpty { return 340 }
        var height: CGFloat = expandingEditor ? 382 : 135
        for item in items {
            height += 188
            if !item.draft.conflicts.isEmpty { height += 34 }
            if item.draft.event.timingNote != nil || !item.draft.event.assumptions.isEmpty { height += 38 }
        }
        if errorMessage != nil { height += 64 }
        return min(650, max(340, height))
    }
    func inputChanged() {
        guard !sourceLocked else { return }
        submitted = nil; errorMessage = nil; activeID = UUID()
        generation?.cancel(); revision = UUID(); isGenerating = false; drafts = []; questions = []; isDemo = false
        if stage == .analyzing { stage = .input; resizePanel?() }
        persistDraft()
    }
    func persistPreferences() {
        do { guard let store else { throw AppError("存储不可用，设置未保存。") }; try store.savePreferences(preferences) }
        catch { errorMessage = error.localizedDescription }
        applyAppearance()
    }
    func changeTimePreferences(_ change: (inout TimePreferences) -> Void) {
        var updated = preferences
        change(&updated.timePreferences)
        guard updated.timePreferences != preferences.timePreferences else { return }
        do {
            guard let store else { throw AppError("本机存储不可用，常用时间未保存。") }
            try store.savePreferences(updated)
            preferences = updated
        } catch { errorMessage = "常用时间未保存，\(error.localizedDescription)" }
    }

    private func recordCorrection(_ receipt: OperationReceipt) {
        let event = receipt.draft.event
        guard preferences.timePreferences.learningEnabled, receipt.status == "saved", event.intent == .add,
              let slot = event.inferredSlot, let inferred = event.inferredStartLocal else { return }
        changeTimePreferences { rules in
            rules.removeObservation(id: receipt.id)
            guard !event.allDay, event.isDeadline != true, event.recurrence == nil,
                  let actual = event.startLocal, inferred.prefix(10) == actual.prefix(10),
                  inferred.prefix(16) != actual.prefix(16),
                  let time = try? Temporal.interval(event).start, let zone = TimeZone(identifier: event.timeZone) else { return }
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = zone
            let minute = calendar.component(.hour, from: time) * 60 + calendar.component(.minute, from: time)
            rules.observe(slot: slot, minute: minute, id: receipt.id)
        }
    }

    private func saveSession(_ store: LocalStore, text: String, drafts: [Draft], questions: [String],
                             containsAttachments: Bool? = nil) throws {
        let hasAttachments = containsAttachments ?? (!attachments.isEmpty || needsOriginalAttachment)
        if preferences.keepDraft && (!text.isEmpty || !drafts.isEmpty || !questions.isEmpty || !pendingTexts.isEmpty || !nextText.isEmpty || hasAttachments) {
            try store.saveDraft(.init(text: text, drafts: drafts, questions: questions,
                                      activeID: text.isEmpty ? nil : activeID, pendingTexts: pendingTexts, submitted: text.isEmpty && !hasAttachments ? nil : submitted,
                                      nextText: nextText.isEmpty ? nil : nextText, needsOriginalAttachment: hasAttachments))
        } else { try store.clearDraft() }
    }

    func persistDraft() {
        guard let store, !isDemo else { return }
        do { try saveSession(store, text: text, drafts: drafts, questions: questions) }
        catch { errorMessage = "草稿保存失败：\(error.localizedDescription)" }
    }

    var canSaveNote: Bool {
        stage == .input && drafts.isEmpty && !isGenerating && !writing && !needsOriginalAttachment &&
            attachments.isEmpty && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func showNotes() {
        guard let store, !isGenerating, !writing, stage == .input else { return }
        do {
            localNotes = try store.notes()
            recentNoteID = nil
            setStage(.notes)
        } catch { errorMessage = error.localizedDescription }
    }

    func saveLocalNote() {
        guard canSaveNote else { return }
        guard let store else { errorMessage = "本机存储不可用，小记未保存。"; return }
        let body = LocalNote.explicitContent(text) ?? text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard body.count <= 20_000 else { errorMessage = "一条小记最多 2 万字，原文仍在输入框中。"; return }
        let note = LocalNote(id: activeID, created: Date(), body: body)
        do {
            try store.saveNote(note)
        } catch { reportFailure("小记未保存", error.localizedDescription); return }
        // The note is already durable. A cleanup failure must not imply that another save is needed.
        recentNoteID = note.id
        activeID = UUID(); text = ""; submitted = nil; questions = []; errorMessage = nil
        activityLabel = "小记已存到本机"
        do {
            localNotes = try store.notes()
            try saveSession(store, text: "", drafts: [], questions: [])
        } catch {
            if !localNotes.contains(where: { $0.id == note.id }) { localNotes.insert(note, at: 0) }
            errorMessage = "小记已保存，本机列表或输入状态未能刷新。无需重复保存。"
        }
        setStage(.notes)
    }

    func deleteNote(_ note: LocalNote) {
        guard let store, stage == .notes, localNotes.contains(note) else { return }
        do {
            try store.deleteNote(note.id)
            localNotes.removeAll { $0.id == note.id }
            if recentNoteID == note.id { recentNoteID = nil }
            activityLabel = "已删除小记"
        } catch { errorMessage = error.localizedDescription }
    }

    func useNote(_ note: LocalNote) {
        guard stage == .notes, text.isEmpty, attachments.isEmpty, !needsOriginalAttachment, drafts.isEmpty, !isGenerating else { return }
        text = note.body
        inputChanged()
        setStage(.input)
    }

    /// Put an unparsed text aside without submitting or overwriting another pending input.
    func deferText() {
        guard let store, stage == .input, !isGenerating, !writing, drafts.isEmpty, attachments.isEmpty, !needsOriginalAttachment,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let item = pendingText(text, submitted: submitted ?? Date(), background: false)
        pendingTexts.append(item)
        do {
            try saveSession(store, text: "", drafts: [], questions: [])
            text = ""; submitted = nil; questions = []; errorMessage = nil
            activityLabel = preferences.keepDraft ? "文字已留在本机待处理" : "文字仅保留到退出应用"
            resizePanel?()
        } catch {
            pendingTexts.removeLast()
            errorMessage = "暂存失败，原文仍在输入框中。"
        }
    }

    /// Preserve the actual pending draft IDs instead of re-extracting their original batch.
    func setReviewAside() {
        guard let store, !drafts.isEmpty, !isGenerating, !writing, !isDemo, editingID == nil else { return }
        var item = pendingText(text, submitted: submitted ?? Date(), background: false)
        item.drafts = drafts
        item.questions = questions
        item.needsOriginalAttachment = !attachments.isEmpty || needsOriginalAttachment
        pendingTexts.append(item)
        do {
            try saveSession(store, text: "", drafts: [], questions: [], containsAttachments: false)
            if !attachments.isEmpty { pendingAttachments[item.id] = attachments }
            submitted = nil; text = ""; attachments = []; drafts = []; questions = []
            needsOriginalAttachment = false; batchReceipts = []; errorMessage = nil
            setStage(.input)
        } catch {
            pendingTexts.removeLast()
            errorMessage = "未能暂存，待处理内容仍在窗口中。"
        }
    }

    func returnToInput() {
        guard !isGenerating, !writing else { return }
        if stage != .review && !drafts.isEmpty { setStage(.review); return }
        if sourceLocked { setReviewAside(); return }
        if stage == .adjustment { errorMessage = nil }
        if stage == .receipt { batchReceipts = []; errorMessage = nil }
        setStage(.input)
    }

    func clearMissingAttachment() {
        guard needsOriginalAttachment && stage == .input else { return }
        needsOriginalAttachment = false
        persistDraft(); resizePanel?()
    }

    private func pendingText(_ value: String, submitted: Date, background: Bool) -> PendingText {
        PendingText(id: UUID(), text: value, submitted: submitted, timeZone: preferences.timeZone,
                    calendarID: preferences.calendarID, providerID: activeConfig.id,
                    credentialVersion: activeConfig.credentialVersion, reminderListID: preferences.reminderListID,
                    useReminders: preferences.sendTasksToReminders, background: background)
    }

    func enqueueText() {
        let value = nextText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let store, !value.isEmpty, value.count <= 20_000, stage == .analyzing, !isDemo else { return }
        let item = pendingText(value, submitted: Date(), background: preferences.runInBackground)
        pendingTexts.append(item)
        nextText = ""
        do {
            try saveSession(store, text: text, drafts: drafts, questions: questions)
            queuedPolicies[item.id] = capturePolicy
            statusMessage = preferences.keepDraft ? "下一条已保存在本机，等待处理。" : "下一条已排队，退出应用后不保留。"
            if preferences.runInBackground { hidePanel?() }
        } catch {
            pendingTexts.removeLast()
            nextText = value
            errorMessage = "排队失败，文字仍在输入框中。"
        }
    }

    func takePending(_ id: UUID, automatic: Bool = false) {
        guard let store, stage == .input, text.isEmpty, attachments.isEmpty, drafts.isEmpty, !needsOriginalAttachment, !writing, !isGenerating,
              let index = pendingTexts.firstIndex(where: { $0.id == id }) else { return }
        let item = pendingTexts[index]
        if automatic {
            guard queuedPolicies[id] == capturePolicy, item.background, item.drafts == nil, preferences.runInBackground,
                  item.matches(preferences, config: activeConfig), !panelIsVisible(), inspectingBatchID == nil else { return }
        }
        let original = submitted, originalID = activeID
        activeID = item.id
        pendingTexts.remove(at: index)
        submitted = item.submitted
        do {
            let pending = item.drafts ?? []
            try saveSession(store, text: item.text, drafts: pending, questions: item.questions ?? [], containsAttachments: item.needsOriginalAttachment == true)
            drafts = pending
            questions = item.questions ?? []
            attachments = pendingAttachments.removeValue(forKey: item.id) ?? []
            needsOriginalAttachment = item.needsOriginalAttachment == true && attachments.isEmpty
            queuedPolicies.removeValue(forKey: id)
            text = item.text
            errorMessage = nil
            if !pending.isEmpty {
                resolveTargets(); refreshConflicts(notify: false)
                setStage(.review)
            } else {
                resizePanel?()
                if automatic { analyze() }
            }
        } catch {
            pendingTexts.insert(item, at: index)
            submitted = original; activeID = originalID
            reportFailure("暂时无法打开", "未能保存处理进度，原文仍在待处理列表。")
        }
    }

    private func continueQueue() {
        guard let next = pendingTexts.first(where: { queuedPolicies[$0.id] != nil && $0.background }) else { return }
        Task { @MainActor [weak self] in self?.takePending(next.id, automatic: true) }
    }
    var updateWorkInProgress: Bool { isGenerating || writing || testing }
    func prepareForUpdateRestart() throws {
        guard !updateWorkInProgress else { throw AppError("日程任务仍在进行，请完成后再安装更新。") }
        guard editingID == nil else { throw AppError("请先完成日程编辑，再安装更新。") }
        let consumed = Set(receipts.filter { !["failed", "undone"].contains($0.status) }.map { $0.draft.id })
        let pending = drafts.filter { !consumed.contains($0.id) }
        let completed = stage == .receipt && !batchReceipts.isEmpty && pending.isEmpty &&
            batchReceipts.allSatisfy { ["saved", "undone"].contains($0.status) && $0.warning == nil } && errorMessage == nil
        guard completed || attachments.isEmpty else { throw AppError("当前输入有尚未处理的附件，请先完成或清除这次输入，再安装更新。") }
        guard pendingAttachments.isEmpty else { throw AppError("暂存的草稿仍带有附件，请先处理后再安装更新。") }
        guard preferences.keepDraft || (nextText.isEmpty && pendingTexts.isEmpty && (completed || (text.isEmpty && pending.isEmpty))) else {
            throw AppError("当前有未完成的输入。请先处理，或开启“保留未完成的输入”，再安装更新。")
        }
        guard let store else { throw AppError("本机存储不可用，无法安全保存更新前的状态。") }
        try store.savePreferences(preferences)
        try saveSession(store, text: completed ? "" : text, drafts: completed ? [] : pending, questions: completed ? [] : questions)
        if completed { text = ""; attachments = []; drafts = []; questions = [] }
    }
    func applyAppearance() {
        NSApp.appearance = preferences.appearance == "light" ? NSAppearance(named: .aqua) : preferences.appearance == "dark" ? NSAppearance(named: .darkAqua) : nil
    }
    func setStage(_ newStage: CaptureStage) {
        if newStage == .history && (isGenerating || writing || editingID != nil || expandingEditor) { return }
        if newStage == .input { editingID = nil }
        if newStage == .review { refreshExpiredDayPartReminders() }
        if newStage != .adjustment { adjustments = []; adjustmentID = nil }
        stage = newStage
        resizePanel?()
    }
    /// Relative dates use submission time. Whether an automatic alarm can still
    /// fire must instead be checked against the actual review or write time.
    private func refreshExpiredDayPartReminders() {
        let now = Date()
        for i in drafts.indices where drafts[i].event.dayPartReminder != nil {
            var event = drafts[i].event
            event.refreshDayPartReminder(now: now, preferences: preferences.timePreferences, onlyIfExpired: true)
            if event != drafts[i].event { drafts[i].event = event }
        }
    }
    private func reportFailure(_ title: String, _ message: String) {
        errorMessage = stage == .review && ["发现日程冲突", "冲突已变化"].contains(title) ? nil : (message.isEmpty ? title : "\(title)：\(message)")
        activityLabel = title
        presentFailure?(title, message)
    }
    private func recordDiagnostic(_ entry: DiagnosticEntry) {
        try? store?.saveDiagnostic(entry)
        diagnostics = store?.loadDiagnostics() ?? [entry]
    }
    func clearDiagnostics() {
        try? store?.clearDiagnostics()
        diagnostics = []
    }
    private static func shouldFallbackToOCR(error: Error, config: ProviderConfig) -> Bool {
        if let clientErr = error as? LLMClientError {
            if clientErr.offline { return false }
            if let status = clientErr.diagnostic.httpStatus, status >= 400 { return [400, 415, 422].contains(status) }
        }
        let msg = error.localizedDescription.lowercased()
        return msg.contains("image") || msg.contains("vision") || msg.contains("multimodal") || msg.contains("图片") || msg.contains("不支持")
    }
    private func runExtractionWithOCRFallback(input: PreparedInput, config: ProviderConfig, key: String,
                                              now: Date, zone: String, reminder: Int) async throws -> ExtractionResult {
        var workingInput = input
        var usedOCR = false
        // DeepSeek preset without verified vision uses local OCR directly instead of failing first.
        if !workingInput.images.isEmpty && config.id == "deepseek" && config.imageVerified == nil {
            let imagesToOCR = workingInput.images
            let ocrText = await Task.detached(priority: .userInitiated) { AttachmentProcessor.recognizeText(in: imagesToOCR) }.value
            if !ocrText.isEmpty {
                workingInput.text = (workingInput.text.isEmpty ? "" : workingInput.text + "\n\n") + ocrText
                workingInput.images = []
                usedOCR = true
            }
        }
        do {
            var res = try await extractWithDiag(workingInput, config, key, now, zone, reminder, usedOCR, preferences.timePreferences)
            if usedOCR {
                res = appendOCRNote(to: res)
            }
            return res
        } catch {
            guard !workingInput.images.isEmpty, Self.shouldFallbackToOCR(error: error, config: config) else {
                throw error
            }
            let imagesToOCR = workingInput.images
            let ocrText = await Task.detached(priority: .userInitiated) { AttachmentProcessor.recognizeText(in: imagesToOCR) }.value
            guard !ocrText.isEmpty else { throw error }
            var ocrInput = workingInput
            ocrInput.text = (ocrInput.text.isEmpty ? "" : ocrInput.text + "\n\n") + ocrText
            ocrInput.images = []
            var res = try await extractWithDiag(ocrInput, config, key, now, zone, reminder, true, preferences.timePreferences)
            res = appendOCRNote(to: res)
            return res
        }
    }
    private func appendOCRNote(to result: ExtractionResult) -> ExtractionResult {
        var extraction = result.extraction
        for i in extraction.events.indices {
            let note = "已通过本机文字识别提取图片内容。"
            if let existing = extraction.events[i].timingNote, !existing.isEmpty {
                if !existing.contains("本机文字识别") { extraction.events[i].timingNote = existing + "\n" + note }
            } else {
                extraction.events[i].timingNote = note
            }
        }
        return ExtractionResult(extraction: extraction, diagnostic: result.diagnostic)
    }

    func analyze() {
        guard canAnalyze else { return }
        guard let store else { reportFailure("无法开始生成", "请先解决本机存储错误。"); return }
        if attachments.isEmpty, LocalNote.explicitContent(text) != nil { saveLocalNote(); return }
        if submitted == nil { submitted = Date() }
        do { try saveSession(store, text: text, drafts: drafts, questions: questions) }
        catch { reportFailure("尚未提交", "本机保存失败，输入仍在窗口中。"); return }
        if attachments.isEmpty, let command = FollowUp(text),
           command.subject == nil || !command.candidates(in: receipts, now: Date()).isEmpty {
            previewAdjustment(command)
            return
        }
        let policy = capturePolicy
        let config = policy.config
        let inputText = text, files = attachments, now = submitted ?? Date(), zone = policy.timeZone, reminder = policy.reminder
        let recovery = files.isEmpty ? LocalCapture.recover(inputText, now: now, timeZone: zone, defaultReminder: reminder,
                                                            preferences: policy.timePreferences) : nil
        let key: String
        do { key = try readKey(config.id); guard !key.isEmpty else { throw AppError("先在设置中保存 API Key，再生成日程。") } }
        catch {
            if let recovery {
                acceptExtraction(Extraction(events: [recovery]), policy: policy, now: now, store: store)
            } else {
                reportFailure("无法开始生成", error.localizedDescription)
            }
            return
        }
        generation?.cancel(); let token = UUID(); revision = token
        isGenerating = true; activityLabel = "正在生成日程…"
        errorMessage = nil; statusMessage = "正在准备输入…"; isDemo = false; setStage(.analyzing)
        generation = Task {
            let activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "完成用户提交的日程生成")
            defer {
                ProcessInfo.processInfo.endActivity(activity)
                if revision == token { isGenerating = false }
            }
            do {
                let worker = Task.detached(priority: .userInitiated) { try AttachmentProcessor.prepare(text: inputText, attachments: files) }
                let input = try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
                try Task.checkCancellation()
                guard revision == token else { return }
                statusMessage = "\(config.name) 正在理解安排…"
                let outcome: ExtractionResult
                do {
                    outcome = try await runExtractionWithOCRFallback(input: input, config: config, key: key, now: now, zone: zone, reminder: reminder)
                } catch {
                    try Task.checkCancellation()
                    guard revision == token else { return }
                    if recovery != nil { throw error }
                    let providerError = error as? LLMClientError
                    if let limited = providerError, limited.diagnostic.httpStatus == 429 {
                        let delay = max(1, limited.retryAfter ?? 8)
                        guard delay <= 60 else { throw limited }
                        recordDiagnostic(limited.diagnostic)
                        statusMessage = "服务繁忙，\(Int(ceil(delay))) 秒后再试一次。"
                        try await waitForRetry(delay)
                    } else if providerError?.offline == true || (error as? URLError)?.code == .notConnectedToInternet {
                        if let providerError { recordDiagnostic(providerError.diagnostic) }
                        statusMessage = "网络已断开，90 秒内恢复后再试一次。"
                        guard await waitForConnection() else { throw error }
                    } else { throw error }
                    try Task.checkCancellation()
                    guard revision == token else { return }
                    guard policy == capturePolicy else {
                        throw AppError("模型或目标日历已变化，请重新提交。")
                    }
                    statusMessage = "正在重新理解安排…"
                    outcome = try await runExtractionWithOCRFallback(input: input, config: config, key: key, now: now, zone: zone, reminder: reminder)
                }
                try Task.checkCancellation(); guard revision == token else { return }
                recordDiagnostic(outcome.diagnostic)
                let result = outcome.extraction
                if result.events.isEmpty, let recovery {
                    acceptExtraction(Extraction(events: [recovery]), policy: policy, now: now, store: store)
                } else {
                    acceptExtraction(result, policy: policy, now: now, store: store)
                }
            } catch {
                guard revision == token else { return }
                if let clientError = error as? LLMClientError {
                    recordDiagnostic(clientError.diagnostic)
                } else if !(error is CancellationError) && (error as? URLError)?.code != .cancelled {
                    recordDiagnostic(DiagnosticEntry(providerID: config.id, providerName: config.name, model: config.model,
                                                     httpStatus: nil, usedFallbackParams: false, usedLocalOCR: false,
                                                     parsedEventCount: 0, rawResponseSnippet: "", errorMessage: error.localizedDescription))
                }
                if let recovery, !(error is CancellationError), (error as? URLError)?.code != .cancelled {
                    acceptExtraction(Extraction(events: [recovery]), policy: policy, now: now, store: store)
                    return
                }
                setStage(.input)
                if !(error is CancellationError) && (error as? URLError)?.code != .cancelled {
                    reportFailure("日程生成失败", error.localizedDescription + "（输入已保留，也可按原文直接记为待办）")
                } else { activityLabel = "已取消生成" }
            }
        }
        if preferences.runInBackground { hidePanel?() }
    }
    /// Both local recovery and cloud extraction pass through the same durability and safety checks.
    private func acceptExtraction(_ result: Extraction, policy: CapturePolicy, now: Date, store: LocalStore) {
        let unchanged = policy == capturePolicy
        let background = policy.background
        let namedChange = attachments.isEmpty ? FollowUp(text)?.subject : nil
        let automatic = namedChange == nil && (background || !policy.confirm) && (0..<3600).contains(Date().timeIntervalSince(now))
        let targetCalendar = policy.calendarID
        errorMessage = nil; isDemo = false
        drafts = result.events.map { event in
            var item = event
            if let namedChange, result.events.count == 1, item.intent == .add {
                item.action = EventAction.update.rawValue
                item.targetTitle = item.title == "日程提醒" ? namedChange : item.title
            }
            return makeDraft(item, calendarID: targetCalendar)
        }
        detectRepeatedAdditions()
        resolveTargets()
        questions = result.questions
        isGenerating = false
        refreshConflicts(notify: false)
        do { try saveSession(store, text: text, drafts: drafts, questions: questions) }
        catch {
            setStage(drafts.isEmpty ? .input : .review)
            reportFailure("尚未写入", "本机未能保存草稿，安排仍在窗口中。")
            return
        }
        guard !drafts.isEmpty else {
            setStage(.input)
            reportFailure("未生成可添加的日程", questions.isEmpty ? "没有识别到日程，可换个说法或直接按原文记为待办。" : questions.joined(separator: "\n"))
            return
        }
        if drafts.contains(where: { $0.intent.touchesExistingEvent }) {
            setStage(.review)
            reportFailure("需要你确认的改动", "这条消息要修改或取消日历中已有的日程，不会自动执行。请核对目标后确认。")
            return
        }
        if automatic && unchanged {
            // Changes and cancellations were already routed to review as a unit.
            // Independent additions may proceed even if a sibling needs attention.
            let ready = Set(drafts.filter {
                ($0.usesReminders ? calendar.hasReminderAccess : calendar.hasAccess)
                    && DraftValidator.canAddAutomatically([$0], questions: [], allowOverwrite: !preferences.confirmBeforeOverwriting)
            }.map(\.id))
            guard !ready.isEmpty else {
                setStage(.review)
                let missingAccess = drafts.contains { $0.usesReminders ? !calendar.hasReminderAccess : !calendar.hasAccess }
                let reason = drafts.compactMap(\.duplicateReason).first ?? drafts.compactMap(\.overwrites).first.map(DraftValidator.overwriteNote)
                    ?? drafts.compactMap(\.event.timeConcern).first ?? drafts.flatMap { DraftValidator.errors($0) }.first ?? "时间可能已经过去，请看一下原文和日期。"
                reportFailure("尚未写入", missingAccess ? "请允许访问所选日历或提醒事项清单。" : reason)
                return
            }
            for i in drafts.indices { drafts[i].selected = ready.contains(drafts[i].id) }
            writeSelected(dismissWhenClean: background, automatic: true)
        } else {
            setStage(.review)
            activityLabel = "\(drafts.count) 项日程待确认"
            if !unchanged { errorMessage = "生成期间设置有变化，请核对时间和目标后确认。" }
            if !panelIsVisible() { reportFailure("日程待确认", "已生成 \(drafts.count) 项日程，尚未添加。请检查后确认添加。") }
        }
    }
    func cancelAnalysis() {
        generation?.cancel(); revision = UUID(); isGenerating = false; activityLabel = "已取消生成"
        if stage != .review { setStage(.input) }
    }
    func refineDraft(_ id: UUID?, instruction: String) {
        let answer = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !answer.isEmpty, answer.count <= 4000, !isGenerating, !writing, editingID == nil, !isDemo else { return }
        let original = id.flatMap { id in drafts.first { $0.id == id } }
        // A change points at an existing event; re-extracting it would drop that link.
        guard original?.intent.touchesExistingEvent != true, !drafts.contains(where: { $0.intent.touchesExistingEvent }) else {
            errorMessage = "改期和取消不能用一句话补全，请直接选择目标日程或丢弃后重写。"; return
        }
        guard id == nil ? drafts.isEmpty : original != nil else { return }
        let config = activeConfig
        let key: String
        do {
            guard store != nil else { throw AppError("本机存储不可用，无法补全草稿。") }
            key = try readKey(config.id)
            guard !key.isEmpty else { throw AppError("请先在设置中保存 API Key。") }
        } catch { errorMessage = error.localizedDescription; return }
        let token = UUID(); revision = token
        let files = original == nil ? attachments : []
        let zone = original?.event.timeZone ?? preferences.timeZone
        let now = Date(), reminder = preferences.reminderMinutes, target = preferences.calendarID
        let sourceText = text
        isGenerating = true; errorMessage = nil; activityLabel = "正在补全日程…"
        generation = Task {
            defer { if revision == token { isGenerating = false } }
            do {
                let context: String
                if let original {
                    var shared = original.event
                    if shared.dayPartReminder != nil {
                        shared.dayPartReminder = nil
                        shared.reminderMinutes = nil
                    }
                    shared.inferredSlot = nil
                    shared.inferredStartLocal = nil
                    shared.timingNote = nil
                    shared.timeConcern = nil
                    let json = String(decoding: try JSONEncoder().encode(shared), as: UTF8.self)
                    context = "只修改以下一条待添加草稿，保留未提及的已有字段。根据补充调整对应时间或属性。输出修改后的唯一一条日程。\n当前草稿：\n" + json
                } else { context = "根据原始输入及补充生成日程。\n原始输入：\n" + sourceText }
                let inputText = context + "\n用户补充（优先于原始安排）：\n" + answer
                let worker = Task.detached(priority: .userInitiated) { try AttachmentProcessor.prepare(text: inputText, attachments: files) }
                let input = try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
                try Task.checkCancellation(); guard revision == token else { return }
                let outcome = try await runExtractionWithOCRFallback(input: input, config: config, key: key, now: now, zone: zone, reminder: reminder)
                try Task.checkCancellation(); guard revision == token else { return }
                recordDiagnostic(outcome.diagnostic)
                let result = outcome.extraction
                if let original {
                    guard result.events.count == 1 else { throw AppError("模型未返回唯一的补全日程，原草稿已保留。请换一种说法。") }
                    guard let index = drafts.firstIndex(where: { $0.id == original.id }), drafts[index].event == original.event else { throw AppError("草稿已变化，请重新补全。") }
                    var updated = original; updated.event = result.events[0]
                    updated.reviewed = false; updated.conflictAcknowledged = false; updated.conflicts = []
                    drafts[index] = updated
                } else {
                    guard !result.events.isEmpty else { throw AppError(result.questions.first ?? "还无法确定安排，请再补充日期和时间。") }
                    drafts = result.events.map { makeDraft($0, calendarID: target) }; questions = []
                }
                refreshConflicts(notify: false); persistDraft(); resizePanel?()
                activityLabel = "补全完成，请确认后添加"
            } catch {
                guard revision == token else { return }
                if let clientError = error as? LLMClientError { recordDiagnostic(clientError.diagnostic) }
                if !(error is CancellationError) && (error as? URLError)?.code != .cancelled {
                    errorMessage = "补全失败：" + error.localizedDescription + " 原草稿已保留。"
                    activityLabel = "补全未完成"
                }
            }
        }
    }
    func addAttachments(_ urls: [URL]) {
        guard stage == .input, !sourceLocked else { return }
        inputChanged()
        for url in urls {
            guard attachments.count < 5 else { errorMessage = "一次最多添加 5 个附件。"; break }
            do { attachments.append(try AttachmentProcessor.load(url: url)) }
            catch { errorMessage = error.localizedDescription }
        }
        if !attachments.isEmpty { needsOriginalAttachment = false }
        persistDraft(); resizePanel?()
    }
    /// Applies a relative timeframe locally: no model call, same resolver the extraction path uses.
    func applyQuickTime(_ window: DueWindow, to id: UUID) {
        guard !isDemo, !writing, !isGenerating, editingID == nil,
              let index = drafts.firstIndex(where: { $0.id == id }) else { return }
        var event = drafts[index].event
        event.allDay = false; event.startLocal = nil; event.endLocal = nil; event.timingNote = nil
        event.timeZone = TimeZone(identifier: event.timeZone) == nil ? preferences.timeZone : event.timeZone
        event.dueDay = window.day?.rawValue; event.dayPart = window.part?.rawValue
        let resolved = TimingResolver.apply(to: event, now: Date(), fallbackTimeZone: preferences.timeZone,
                                            preferences: preferences.timePreferences, useSource: false)
        guard resolved.startLocal != nil else { errorMessage = "无法换算“\(window.label)”，请手动填写时间。"; return }
        drafts[index].event = resolved
        drafts[index].reviewed = false; drafts[index].conflictAcknowledged = false
        errorMessage = nil
        refreshConflicts(notify: false); persistDraft(); resizePanel?()
        activityLabel = "已按“\(window.label)”设定提醒，请确认"
    }
    var inputAction: String {
        guard canSaveNote else { return "生成日程" }
        if LocalNote.explicitContent(text) != nil { return "存为小记" }
        if FollowUp(text) != nil { return "调整安排" }
        return "生成日程"
    }

    private func previewAdjustment(_ command: FollowUp) {
        let now = Date()
        let candidates = command.candidates(in: receipts, now: now)
        guard !candidates.isEmpty else {
            reportFailure("没有找到刚才的安排", "可从近期记录核对原安排。本次没有新增或修改日程。")
            return
        }
        adjustments = candidates.map { receipt in
            do {
                let target = try command.applying(to: receipt.draft.event, now: submitted ?? now, preferences: preferences.timePreferences)
                return AdjustmentPreview(receipt: receipt, proposed: target, problem: nil)
            } catch {
                return AdjustmentPreview(receipt: receipt, proposed: nil, problem: error.localizedDescription)
            }
        }
        adjustmentID = adjustments.count == 1 ? adjustments.first?.id : nil
        errorMessage = nil
        activityLabel = "有一项调整待确认"
        setStage(.adjustment)
        if !panelIsVisible() { presentFailure?("待确认调整", "请确认要修改的原安排。") }
    }

    func confirmAdjustment() {
        guard stage == .adjustment, !isGenerating, !writing, let id = adjustmentID,
              let preview = adjustments.first(where: { $0.id == id }),
              let target = preview.proposed, let start = target.startLocal else { return }
        let requestID = activeID
        rescheduleReceipt(preview.receipt, startLocal: start, endLocal: target.endLocal, allDay: target.allDay,
                          timingNote: "已按你的补充调整原安排。", edited: target, requestID: requestID)
        guard let result = receipts.first(where: { $0.adjustmentRequestID == requestID }) else { return }
        batchReceipts = [result]
        text = ""; submitted = nil; activeID = UUID(); questions = []
        persistDraft()
        setStage(.receipt)
    }

    /// Adjusts an already-written receipt in place using a local quick window.
    func adjustSavedReceipt(_ receipt: OperationReceipt, by window: DueWindow) {
        guard !writing, !isGenerating else { return }
        let zone = TimeZone(identifier: receipt.draft.event.timeZone) == nil ? preferences.timeZone : receipt.draft.event.timeZone
        let minute = window.part.map { preferences.timePreferences.minutes(for: TimeSlot.slot(for: $0)) }
        guard let resolved = try? window.resolve(now: Date(), timeZone: zone, minuteOfDay: minute) else {
            errorMessage = "无法换算“\(window.label)”。"; return
        }
        var end: String?
        let event = receipt.draft.event
        if !event.allDay, !event.isPointReminder, let original = try? Temporal.interval(event),
           let start = try? Temporal.parse(resolved.startLocal, timeZone: zone, allDay: false) {
            end = Temporal.format(start.addingTimeInterval(original.duration), timeZone: zone)
        }
        rescheduleReceipt(receipt, startLocal: resolved.startLocal, endLocal: end, allDay: false,
                          timingNote: "已调到 \(ExtractedEvent.shortTime(resolved.startLocal))。", part: window.part)
    }
    /// Shifts an already-written receipt forward by `minutes` while keeping its duration when timed.
    func shiftSavedReceipt(_ receipt: OperationReceipt, minutes: Int) {
        guard !writing, !isGenerating else { return }
        let event = receipt.draft.event
        let zone = TimeZone(identifier: event.timeZone) == nil ? preferences.timeZone : event.timeZone
        let baseStart: Date
        let newEndLocal: String?
        if event.allDay, let startStr = event.startLocal,
           let dayStart = try? Temporal.parse(startStr, timeZone: zone, allDay: true) {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(identifier: zone) ?? .current
            let morning = calendar.date(bySettingHour: 9, minute: 0, second: 0, of: dayStart) ?? dayStart
            baseStart = morning.addingTimeInterval(Double(minutes * 60))
            newEndLocal = nil
        } else if let interval = try? Temporal.interval(event) {
            baseStart = interval.start.addingTimeInterval(Double(minutes * 60))
            if event.isPointReminder {
                newEndLocal = nil
            } else {
                newEndLocal = Temporal.format(interval.end.addingTimeInterval(Double(minutes * 60)), timeZone: zone, allDay: false)
            }
        } else {
            return
        }
        let newStartLocal = Temporal.format(baseStart, timeZone: zone, allDay: false)
        let label = minutes >= 60 && minutes % 60 == 0 ? "\(minutes / 60) 小时" : "\(minutes) 分钟"
        rescheduleReceipt(receipt, startLocal: newStartLocal, endLocal: newEndLocal, allDay: false, timingNote: "已顺延 \(label)。")
    }
    /// Updates an already-written receipt in place with an explicit user-picked start/end time.
    func updateSavedReceiptTime(_ receipt: OperationReceipt, start: Date, end: Date?, allDay: Bool, edited: ExtractedEvent? = nil) {
        guard !writing, !isGenerating else { return }
        let event = receipt.draft.event
        let zone = TimeZone(identifier: event.timeZone) == nil ? preferences.timeZone : event.timeZone
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: zone) ?? .current
        let startLocal = Temporal.format(start, timeZone: zone, allDay: allDay)
        let endLocal: String?
        if allDay {
            let startDay = calendar.startOfDay(for: start)
            let candidateEnd = end.map { calendar.startOfDay(for: $0) }
            let safeEnd = (candidateEnd != nil && candidateEnd! > startDay) ? candidateEnd! : (calendar.date(byAdding: .day, value: 1, to: startDay) ?? startDay)
            endLocal = Temporal.format(safeEnd, timeZone: zone, allDay: true)
        } else if let end, end > start {
            endLocal = Temporal.format(end, timeZone: zone, allDay: false)
        } else {
            endLocal = nil
        }
        rescheduleReceipt(receipt, startLocal: startLocal, endLocal: endLocal, allDay: allDay, timingNote: "已手动调整时间。", edited: edited, manual: true)
    }
    private func rescheduleReceipt(_ receipt: OperationReceipt, startLocal: String, endLocal: String?, allDay: Bool, timingNote: String?, edited: ExtractedEvent? = nil, manual: Bool = false, requestID: UUID? = nil, part: DayPart? = nil) {
        guard !writing, !isGenerating, let store, eligibleForChange(receipt) else { return }
        writing = true
        defer { writing = false }
        do {
            var target = receipt.draft
            target.event.startLocal = startLocal; target.event.endLocal = endLocal; target.event.allDay = allDay
            if let edited {
                target.event.plannedLocal = edited.plannedLocal
                target.event.remindAtLocal = edited.remindAtLocal
                target.event.reminderMinutes = edited.reminderMinutes
                target.event.extraReminderMinutes = edited.extraReminderMinutes
                target.event.explicitReminder = edited.explicitReminder
                target.event.dayPartReminder = edited.dayPartReminder
            }
            target.event.refreshDayPartReminder(now: Date(), preferences: preferences.timePreferences, part: part)
            if (!manual && receipt.draft.event.startLocal != startLocal) || receipt.draft.event.allDay != allDay || receipt.draft.event.startLocal?.prefix(10) != startLocal.prefix(10) {
                target.event.inferredSlot = nil
                target.event.inferredStartLocal = nil
            }
            if let problem = DraftValidator.errors(target).first { throw AppError(problem) }
            var pending = receipt
            pending.status = "rescheduling"
            pending.pendingEvent = target.event
            if let requestID { pending.adjustmentRequestID = requestID }
            pending.message = "上一次调整可能中断，请核对系统中的时间和提醒。"
            try store.record(pending)
            var updated: OperationReceipt
            do {
                updated = try calendar.reschedule(receipt, event: target.event, allDayReminder: preferences.allDayReminder)
            } catch let rejection as CalendarRejection {
                // Local validation rejected the edit before the calendar was touched.
                try store.record(receipt)
                throw AppError(rejection.message)
            } catch {
                pending.message = "调整结果未确认，请先在系统中核对。\(error.localizedDescription)"
                updateReceipt(pending)
                try store.record(pending)
                throw AppError(pending.message)
            }
            if let requestID { updated.adjustmentRequestID = requestID }
            updated.draft.event.timingNote = timingNote
            updated.draft.conflicts = preferences.checkConflicts ? ((try? calendar.conflicts(for: updated.draft)) ?? []) : []
            do { try store.record(updated) }
            catch {
                updateReceipt(pending)
                throw AppError("已调整时间，但本机记录未更新。请在系统中核对，勿重复操作。")
            }
            updateReceipt(updated)
            scheduleReadBack(updated)
            errorMessage = nil
            if manual, receipt.draft.event.startLocal != startLocal { recordCorrection(updated) }
            activityLabel = "已调整：\(updated.draft.event.title) · \(Self.briefWhen(updated.draft.event))"
            resizePanel?()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
    /// Fallback when the model fails or returns empty: saves the raw input locally as an ASAP task.
    func saveRawTextFallback() {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !writing, !isGenerating, stage == .input, drafts.isEmpty, !needsOriginalAttachment, attachments.isEmpty else { return }
        let firstLine = trimmed.split(whereSeparator: \.isNewline).first.map(String.init)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let title = firstLine.isEmpty ? "待办提醒" : String(firstLine.prefix(24))
        var event = ExtractedEvent(
            title: title,
            startLocal: nil,
            endLocal: nil,
            timeZone: preferences.timeZone,
            allDay: false,
            location: "",
            notes: trimmed,
            reminderMinutes: 0,
            assumptions: ["未经过模型解析，已按原文暂存为近期提醒，可随时改时间或撤销。"],
            source: String(trimmed.prefix(4000)),
            kind: "task",
            dueDay: "asap"
        )
        event = TimingResolver.apply(to: event, now: submitted ?? Date(), fallbackTimeZone: preferences.timeZone, preferences: preferences.timePreferences)
        let draft = makeDraft(event, calendarID: preferences.calendarID)
        drafts = [draft]
        questions = []
        errorMessage = nil
        refreshConflicts(notify: false)
        detectRepeatedAdditions()
        if draft.intent.touchesExistingEvent || drafts.first?.duplicateReason != nil || event.timeConcern != nil ||
            !DraftValidator.canAddAutomatically([draft], questions: [], allowOverwrite: !preferences.confirmBeforeOverwriting) {
            resolveTargets()
            setStage(.review)
            persistDraft()
            return
        }
        let needsCalendar = !draft.usesReminders && !calendar.hasAccess
        let needsReminder = draft.usesReminders && !calendar.hasReminderAccess
        if needsCalendar { authorizeCalendar(); setStage(.review); return }
        if needsReminder { authorizeReminders(); setStage(.review); return }
        if draft.calendarID.isEmpty {
            setStage(.review)
            errorMessage = "请先选择目标日历。"
            return
        }
        writeSelected(dismissWhenClean: false)
    }

    /// Tasks go to Reminders only once the user has authorized a list; otherwise they stay in the calendar.
    var remindersDestinationReady: Bool {
        preferences.sendTasksToReminders && remindersAuthorized && !(preferences.reminderListID ?? "").isEmpty
    }
    private func makeDraft(_ event: ExtractedEvent, calendarID: String) -> Draft {
        guard event.intent == .add, event.isTask, remindersDestinationReady, let list = preferences.reminderListID else {
            return Draft(event: event, calendarID: calendarID)
        }
        return Draft(event: event, calendarID: list, toReminders: true)
    }
    /// Durable IDs prevent replay of a draft. This second check catches re-pasted text
    /// and repeated rows returned as different drafts by the provider.
    func detectRepeatedAdditions() {
        func sameItem(_ a: Draft, _ b: Draft) -> Bool {
            guard a.intent == .add, b.intent == .add, a.usesReminders == b.usesReminders,
                  a.calendarID == b.calendarID, let start = a.event.startLocal,
                  start == b.event.startLocal, a.event.timeZone == b.event.timeZone else { return false }
            return a.event.title.trimmingCharacters(in: .whitespacesAndNewlines)
                .caseInsensitiveCompare(b.event.title.trimmingCharacters(in: .whitespacesAndNewlines)) == .orderedSame
        }
        for index in drafts.indices {
            let draft = drafts[index]
            if let receipt = receipts.first(where: { record in
                guard !["failed", "undone"].contains(record.status) else { return false }
                if sameItem(draft, record.draft) { return true }
                guard let pending = record.pendingEvent else { return false }
                var proposed = record.draft; proposed.event = pending
                return sameItem(draft, proposed)
            }) {
                drafts[index].duplicateReason = receipt.status == "saved"
                    ? "近期记录里已经有同名、同一时间的安排。"
                    : "上次同名、同一时间的写入结果还没有核实，请先检查近期记录。"
            } else if drafts[..<index].contains(where: { $0.selected && sameItem(draft, $0) }) {
                drafts[index].duplicateReason = "本次输入里有两条相同时间、相同标题的安排。"
            } else {
                drafts[index].duplicateReason = nil
            }
        }
    }
    func setDestination(_ toReminders: Bool, for id: UUID) {
        guard !isDemo, !writing, !isGenerating, let index = drafts.firstIndex(where: { $0.id == id }) else { return }
        if toReminders {
            guard remindersDestinationReady, let list = preferences.reminderListID else {
                errorMessage = "请先在“日历与提醒”授权提醒事项并选择清单。"; return
            }
            drafts[index].toReminders = true; drafts[index].calendarID = list
        } else {
            drafts[index].toReminders = false; drafts[index].calendarID = preferences.calendarID
        }
        drafts[index].conflicts = []; drafts[index].conflictAcknowledged = false
        refreshConflicts(notify: false); persistDraft(); resizePanel?()
    }
    func authorizeReminders() {
        Task {
            do {
                try await calendar.requestReminderAccess()
                refreshCalendars()
                if (preferences.reminderListID ?? "").isEmpty, let first = reminderLists.first {
                    preferences.reminderListID = first.id; persistPreferences()
                }
            } catch { reportFailure("无法访问提醒事项", error.localizedDescription) }
        }
    }
    func addPastedImage(_ data: Data) {
        guard stage == .input, !sourceLocked else { return }
        guard attachments.count < 5, data.count <= 20 * 1024 * 1024 else { errorMessage = "图片超过 20 MB 或附件超过 5 个。"; return }
        attachments.append(.init(name: "粘贴的图片", data: data, kind: "image"))
        needsOriginalAttachment = false; inputChanged(); resizePanel?()
    }
    func chooseFiles() {
        let panel = NSOpenPanel(); panel.allowsMultipleSelection = true; panel.canChooseDirectories = false
        panel.allowedContentTypes = [.png, .jpeg, .heic, .webP, .pdf, .plainText, .text] + [UTType(filenameExtension: "md")].compactMap { $0 }
        if panel.runModal() == .OK { addAttachments(panel.urls) }
    }
    func refreshCalendars() {
        calendarAuthorized = calendar.hasAccess
        calendars = calendar.calendars()
        remindersAuthorized = calendar.hasReminderAccess
        reminderLists = calendar.reminderLists()
        if !smokeMode, (preferences.calendarID.isEmpty || !calendars.contains(where: { $0.id == preferences.calendarID })) {
            if let preferred = calendars.first(where: { $0.source.localizedCaseInsensitiveContains("iCloud") }) ?? calendars.first {
                preferences.calendarID = preferred.id
                try? store?.savePreferences(preferences)
            }
        }
    }
    /// The container a draft will be written to, named the way the user picked it.
    func destinationName(_ draft: Draft) -> String {
        let source = draft.usesReminders ? reminderLists : calendars
        return source.first { $0.id == draft.calendarID }?.displayName
            ?? (draft.usesReminders ? "尚未选择提醒事项清单" : "尚未选择日历")
    }
    func authorizeCalendar() {
        Task {
            do { try await calendar.requestAccess(); refreshCalendars(); refreshConflicts() }
            catch { reportFailure("无法访问日历", error.localizedDescription) }
        }
    }
    /// Finds the existing events a change message might mean, and selects one only when it is unambiguous.
    func resolveTargets(now: Date = Date()) {
        for i in drafts.indices where drafts[i].intent.touchesExistingEvent {
            let found = (try? calendar.matches(for: drafts[i], now: now)) ?? []
            drafts[i].matches = found
            if let current = drafts[i].targetID, found.contains(where: { $0.id == current }) { continue }
            // One clear candidate is preselected; anything else waits for the user to choose.
            drafts[i].targetID = found.count == 1 ? found[0].id : nil
        }
    }
    func selectTarget(_ matchID: String?, for id: UUID) {
        guard !writing, !isGenerating, let index = drafts.firstIndex(where: { $0.id == id }) else { return }
        drafts[index].targetID = matchID
        drafts[index].reviewed = false
        persistDraft(); resizePanel?()
    }
    /// Turns an unmatched change back into an ordinary new event, which is what the user can still use.
    func convertToAddition(_ id: UUID) {
        guard !writing, !isGenerating, let index = drafts.firstIndex(where: { $0.id == id }) else { return }
        drafts[index].event.action = EventAction.add.rawValue
        drafts[index].matches = nil; drafts[index].targetID = nil
        drafts[index].calendarID = drafts[index].calendarID.isEmpty ? preferences.calendarID : drafts[index].calendarID
        drafts[index].reviewed = false; drafts[index].conflictAcknowledged = false
        refreshConflicts(notify: false); persistDraft(); resizePanel?()
        activityLabel = "已改为新增日程，请确认"
    }
    func refreshConflicts(notify: Bool = true) {
        guard !writing else { return }
        var newConflict = false
        for i in drafts.indices {
            // Overwrite detection is deduplication, not conflict checking, so it always runs.
            drafts[i].overwriteTarget = (try? calendar.duplicate(for: drafts[i])) ?? nil
            let old = drafts[i].conflicts
            let next = preferences.checkConflicts && drafts[i].intent != .cancel ? (try? calendar.conflicts(for: drafts[i])) ?? [] : []
            drafts[i].conflicts = next
            if old != next {
                drafts[i].conflictAcknowledged = false
                if drafts[i].selected && !next.isEmpty { newConflict = true }
            }
        }
        if notify && newConflict && stage == .review {
            reportFailure("发现日程冲突", "日历中的安排发生变化，请重新检查冲突后修改时间，或明确选择仍然添加。")
        }
    }
    func addManual() {
        isDemo = false; questions = []
        drafts.append(Draft(event: .init(timeZone: preferences.timeZone, reminderMinutes: preferences.reminderMinutes < 0 ? nil : preferences.reminderMinutes), calendarID: preferences.calendarID, toReminders: false))
        editingID = drafts.last?.id; setStage(.review)
    }
    func showExample() {
        cancelAnalysis(); isDemo = true
        let zone = preferences.timeZone
        let start = Date().addingTimeInterval(2 * 86400)
        drafts = [.init(event: .init(title: "产品评审", startLocal: Temporal.format(start, timeZone: zone), endLocal: Temporal.format(start.addingTimeInterval(3600), timeZone: zone), timeZone: zone, location: "会议室 A301", source: "界面示例"), calendarID: "")]
        questions = []; setStage(.review)
    }
    func resetInput() {
        submitted = nil; needsOriginalAttachment = false; activeID = UUID()
        generation?.cancel(); revision = UUID(); isGenerating = false; activityLabel = "准备就绪"; text = ""; attachments = []; drafts = []; questions = []; editingID = nil
        batchReceipts = []; isDemo = false; errorMessage = nil; setStage(.input); persistDraft()
    }
    func dismissCompletedReceipt() {
        if stage == .receipt && drafts.isEmpty {
            batchReceipts = []
            errorMessage = nil
            setStage(.input)
        }
        hidePanel?()
    }
    private static func briefWhen(_ event: ExtractedEvent) -> String {
        guard let start = event.startLocal else { return "未定时间" }
        let day = String(start.prefix(10))
        if event.allDay { return "\(day) 全天" }
        return "\(day) \(start.dropFirst(11).prefix(5))"
    }
    private static func summaryLabel(for receipts: [OperationReceipt]) -> String {
        let saved = receipts.filter { $0.status == "saved" }
        if saved.count == 1, let first = saved.first {
            return (first.previous == nil ? "已添加：" : "已覆盖：") + "\(first.draft.event.title) · \(briefWhen(first.draft.event))"
        }
        return "已添加 \(saved.count) 项日程"
    }

    func openReceipt(_ batchID: UUID) -> Bool {
        let items = receipts.filter { $0.batchID == batchID }
        guard !items.isEmpty else { return false }
        guard stage == .input, !writing, !isGenerating, drafts.isEmpty, text.isEmpty, attachments.isEmpty,
              nextText.isEmpty, !needsOriginalAttachment else {
            // The next queued request may already be running when a user clicks an earlier notice.
            inspectingBatchID = batchID
            return true
        }
        batchReceipts = items.reversed()
        setStage(.receipt)
        return true
    }

    func writeSelected(dismissWhenClean: Bool = true, automatic: Bool = false) {
        guard canWrite else { reportFailure("日程尚未处理", "请补全日程并核对时间后再确认。"); return }
        guard let store else { reportFailure("日程处理失败", "本机存储不可用，草稿仍保留在窗口中。"); return }
        refreshExpiredDayPartReminders()
        let selected = selectedDrafts
        let needsCalendar = selected.contains { !$0.usesReminders }
        let needsReminders = selected.contains { $0.usesReminders }
        if needsCalendar && !calendar.hasAccess {
            reportFailure("日程尚未处理", "请在设置中允许日历访问，并选择目标日历。草稿已保留。"); return
        }
        if needsReminders && !calendar.hasReminderAccess {
            reportFailure("待办尚未处理", "请在设置中允许提醒事项访问。草稿已保留。"); return
        }
        refreshConflicts(notify: false)
        guard canWrite else { reportFailure("发现日程冲突", "日历发生变化，请重新核对冲突。"); return }
        // Persist IDs even for manual entries and raw-text fallbacks before starting the journal.
        do { try saveSession(store, text: text, drafts: drafts, questions: questions) }
        catch {
            setStage(.review)
            reportFailure("尚未写入", "无法在本机保存草稿，安排仍在窗口中。")
            return
        }
        let batchID = UUID()
        let intents = Set(selected.map(\.intent))
        let verb = intents == [.cancel] ? "取消" : intents == [.update] ? "改期" : "添加"
        writing = true; batchReceipts = []; errorMessage = nil; activityLabel = "正在\(verb)日程…"
        defer {
            writing = false
            let saved = batchReceipts.filter { $0.status == "saved" }.count
            let warning = batchReceipts.compactMap(\.warning).first
            let incomplete = errorMessage != nil || saved != selected.count
            let pending = drafts.count - selected.count
            let hasBackgroundConflicts = dismissWhenClean && selected.contains(where: { !$0.conflicts.isEmpty }) && intents == [.add] && stage != .review
            if incomplete {
                // Journaled operations are never actionable drafts, even if their outcome is unknown.
                let consumed = Set(batchReceipts.filter { $0.status != "failed" }.map { $0.draft.id })
                drafts = Self.remaining(drafts, removing: consumed)
                for i in drafts.indices where automatic { drafts[i].selected = true }
                if drafts.isEmpty && !batchReceipts.isEmpty {
                    text = ""; attachments = []; questions = []; submitted = nil; needsOriginalAttachment = false
                }
                persistDraft(); setStage(.receipt)
                let detail = errorMessage ?? batchReceipts.first(where: { $0.status != "saved" })?.message ?? "部分日程尚未完成。"
                let uncertain = batchReceipts.filter { ["prepared", "uncertain"].contains($0.status) }.count
                let failed = batchReceipts.filter { $0.status == "failed" }.count
                let title = uncertain > 0 ? "有 \(uncertain) 项写入结果待核对" : failed > 0 ? "有 \(failed) 项尚未写入" : "操作记录需要检查"
                let guidance = failed > 0 && uncertain == 0 ? "可以继续处理未写入的草稿。" : "请勿重复提交。"
                reportFailure(title, "已完成 \(saved)/\(selected.count) 项。\n\(detail)\n\(guidance)")
            } else {
                activityLabel = intents == [.add] ? Self.summaryLabel(for: batchReceipts) : "已\(verb) \(saved) 项日程"
                let shouldHide = dismissWhenClean && !hasBackgroundConflicts && warning == nil && !(automatic && pending > 0) && nextText.isEmpty
                let notice = WriteNotice(batchReceipts)
                do {
                    try finishDraftOperation(removing: Set(selected.map(\.id)), hideAfter: shouldHide)
                    if automatic && pending > 0 {
                        for i in drafts.indices { drafts[i].selected = true }
                        persistDraft()
                        reportFailure("已添加 \(saved) 项，另有 \(pending) 项待处理", "已写入的安排无需重新提交。")
                    } else if let warning {
                        reportFailure("已写入，提醒有变化", warning)
                    } else if hasBackgroundConflicts {
                        reportFailure("已添加（存在时间冲突）", "新日程已写入，但与已有安排时间重叠。可在此直接改时间或撤销。")
                    } else if automatic && shouldHide && preferences.showBackgroundReceipt, let notice {
                        presentSuccess?(notice)
                    }
                    if automatic && shouldHide && nextText.isEmpty { continueQueue() }
                } catch {
                    setStage(.receipt)
                    reportFailure("日程已\(verb)，输入清理失败", error.localizedDescription + "\n改动已写入，请勿重复操作。")
                }
            }
        }
        for draft in selected {
            if receipts.contains(where: { $0.draft.id == draft.id && !["failed", "undone"].contains($0.status) }) {
                errorMessage = "这条草稿已有写入记录，请在近期记录中核对。"; continue
            }
            var receipt = OperationReceipt(batchID: batchID, draft: draft)
            do { try store.record(receipt) }
            catch { errorMessage = error.localizedDescription; break }
            // A durable prepared record exists before calling EventKit. Unknown outcomes are never retried.
            do { receipt = try calendar.save(receipt, allDayReminder: preferences.allDayReminder) }
            catch let rejected as CalendarRejection { receipt.status = "failed"; receipt.message = "尚未写入：\(rejected.message)" }
            catch { receipt.status = "uncertain"; receipt.message = "保存结果需核对：\(error.localizedDescription)" }
            do { try store.record(receipt) }
            catch { errorMessage = error.localizedDescription }
            receipts.insert(receipt, at: 0); batchReceipts.append(receipt)
            if errorMessage == nil {
                scheduleReadBack(receipt)
                if !automatic { recordCorrection(receipt) }
            }
            if let index = drafts.firstIndex(where: { $0.id == draft.id }) { drafts[index].selected = receipt.status == "failed" }
            if errorMessage != nil { break }
        }
    }
    private func scheduleReadBack(_ receipt: OperationReceipt) {
        guard receipt.draft.intent == .add, ["prepared", "uncertain"].contains(receipt.status) || (receipt.status == "saved" && receipt.readBack == false) else { return }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard let self, let latest = self.receipts.first(where: { $0.id == receipt.id }),
                  latest.status == receipt.status, latest.readBack != true else { return }
            await self.reconcile(latest, automatic: true)
        }
    }

    func reconcile(_ receipt: OperationReceipt, automatic: Bool = false) async {
        guard let store, receipt.draft.intent == .add,
              let current = receipts.first(where: { $0.id == receipt.id }),
              ["prepared", "uncertain"].contains(current.status) || (current.status == "saved" && current.readBack == false) else { return }
        guard verifyingIDs.insert(current.id).inserted else { return }
        defer { verifyingIDs.remove(current.id) }
        do {
            let updated = try await calendar.reconcile(current)
            // An asynchronous read can finish after the user adjusted or undid the item.
            guard let latest = receipts.first(where: { $0.id == current.id }),
                  latest.status == current.status, latest.fingerprint == current.fingerprint,
                  latest.draft == current.draft else { return }
            try store.record(updated)
            updateReceipt(updated)
            if !automatic && updated.readBack != true && current.status == "saved" {
                errorMessage = "系统已保存，暂时无法唯一读回。请在系统中核对，无需重新提交。"
                resizePanel?()
            }
            if current.status != "saved" && updated.status == "saved" && stage == .receipt && batchReceipts.contains(where: { $0.id == current.id }) {
                let pending = batchReceipts.filter { ["uncertain", "prepared"].contains($0.status) }.count
                activityLabel = pending == 0 ? "已核对写入" : "另有 \(pending) 项待核对"
                errorMessage = pending > 0 ? activityLabel : drafts.isEmpty ? nil : "另有 \(drafts.count) 项尚未写入。"
                resizePanel?()
            }
        } catch { if !automatic { errorMessage = error.localizedDescription } }
    }
    private func eligibleForChange(_ receipt: OperationReceipt) -> Bool {
        guard let current = receipts.first(where: { $0.id == receipt.id }), current.status == "saved",
              receipt.status == "saved", current.draft == receipt.draft, current.fingerprint == receipt.fingerprint else {
            errorMessage = "这项记录已变化，未重复操作。请查看最新结果。"
            return false
        }
        return true
    }

    func undo(_ receipt: OperationReceipt) {
        guard !writing, !isGenerating, let store, eligibleForChange(receipt) else { return }
        do {
            var prepared = receipt; prepared.status = "undoing"; try store.record(prepared)
            do {
                let updated = try calendar.undo(receipt)
                try store.record(updated)
                updateReceipt(updated)
                changeTimePreferences { $0.removeObservation(id: receipt.id) }
                activityLabel = "已撤销：\(receipt.draft.event.title)"
            } catch {
                prepared.message = "撤销未完成，请在系统日历核对：\(error.localizedDescription)"
                try store.record(prepared)
                updateReceipt(prepared)
                throw error
            }
        } catch { errorMessage = error.localizedDescription }
    }
    private func updateReceipt(_ value: OperationReceipt) {
        if let i = receipts.firstIndex(where: { $0.id == value.id }) { receipts[i] = value }
        if let i = batchReceipts.firstIndex(where: { $0.id == value.id }) { batchReceipts[i] = value }
    }
    func selectProvider(_ id: String) {
        configTask?.cancel(); configRevision = UUID(); testing = false; selectedPreset = id
        configDraft = preferences.providers.first { $0.id == id } ?? .init(preset: ProviderPreset.all[1])
        keyDraft = ""; configMessage = ""; availableModels = []
        guard !smokeMode else { return }
        do { keyDraft = try KeychainStore.read(provider: id) } catch { configMessage = error.localizedDescription }
    }
    func configChanged() {
        configTask?.cancel(); configRevision = UUID(); testing = false
        configDraft.invalidate(); configMessage = "配置已修改，需要重新验证。"
    }
    func saveProvider() {
        do {
            guard let store else { throw AppError("本机配置存储不可用。") }
            _ = try Endpoint.url(base: configDraft.baseURL)
            guard !configDraft.model.isEmpty, !keyDraft.isEmpty else { throw AppError("请填写模型和 API Key。") }
            // Invalidate the persisted capability before replacing a credential, so a crash cannot preserve stale verification.
            var safe = preferences
            guard let i = safe.providers.firstIndex(where: { $0.id == configDraft.id }) else { throw AppError("未知服务商。") }
            safe.providers[i].invalidate(); try store.savePreferences(safe); preferences = safe
            try KeychainStore.save(keyDraft, provider: configDraft.id)
            safe.providers[i] = configDraft; safe.activeProvider = configDraft.id
            try store.savePreferences(safe); preferences = safe
            configuredProviderIDs.insert(configDraft.id)
            configMessage = "已保存并使用 \(configDraft.name)。"; errorMessage = nil
        } catch { configMessage = error.localizedDescription }
    }
    func probe(_ kind: String) {
        guard !testing else { return }
        configTask?.cancel(); let token = UUID(); configRevision = token
        let config = configDraft, key = keyDraft
        testing = true; configMessage = kind == "models" ? "正在读取模型列表…" : "正在验证真实内容…"
        configTask = Task {
            do {
                if kind == "text" { try await client.testText(config: config, key: key) }
                else if kind == "image" {
                    let code = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(6))
                    let image = try AttachmentProcessor.probeImage(code: code)
                    try await client.testImage(config: config, key: key, jpeg: image, expected: code)
                } else { availableModels = try await client.models(config: config, key: key) }
                guard configRevision == token else { return }
                if kind == "text" { configDraft.textVerified = Date() }
                if kind == "image" { configDraft.imageVerified = Date() }
                configMessage = kind == "models" ? "已读取模型列表，选择或手动输入均可。" : "验证通过。保存配置后生效。"
            } catch {
                guard configRevision == token else { return }
                configMessage = error.localizedDescription
                if kind == "text" { configDraft.textVerified = nil }; if kind == "image" { configDraft.imageVerified = nil }
            }
            if configRevision == token { testing = false }
        }
    }
    func setLogin(_ enabled: Bool) {
        do { if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }; loginEnabled = SMAppService.mainApp.status == .enabled }
        catch { errorMessage = "登录启动未更新：\(error.localizedDescription)"; loginEnabled = SMAppService.mainApp.status == .enabled }
    }
}
