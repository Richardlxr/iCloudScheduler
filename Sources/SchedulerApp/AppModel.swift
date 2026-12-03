import AppKit
import Combine
import UniformTypeIdentifiers
import EventKit
import ServiceManagement
import SchedulerCore

enum CaptureStage { case input, analyzing, review, receipt, history }
enum SettingsPage: String, CaseIterable, Identifiable {
    case general = "通用", models = "模型配置", calendar = "日历与提醒", privacy = "隐私与数据", updates = "软件更新"
    var id: String { rawValue }
    var icon: String { switch self { case .general: "slider.horizontal.3"; case .models: "cpu"; case .calendar: "calendar"; case .privacy: "checkmark.shield"; case .updates: "arrow.triangle.2.circlepath" } }
}

@MainActor
final class AppModel: ObservableObject {
    typealias Extractor = (PreparedInput, ProviderConfig, String, Date, String, Int) async throws -> Extraction
    @Published var preferences = AppPreferences()
    @Published var text = ""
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
    @Published var diagnostics: [DiagnosticEntry] = []
    @Published var editingID: UUID?
    @Published var isDemo = false
    @Published var loginEnabled = false
    @Published var shortcutRecording = false
    @Published var shortcutError = ""
    var showSettings: (() -> Void)?
    var hidePanel: (() -> Void)?
    var resizePanel: (() -> Void)?
    var presentFailure: ((String, String) -> Void)?
    var panelIsVisible: () -> Bool = { true }
    var registerShortcut: ((UInt32, UInt32) -> Bool)?
    private var store: LocalStore?
    let calendar: any CalendarAccess
    private let readKey: (String) throws -> String
    private let extractWithDiag: (PreparedInput, ProviderConfig, String, Date, String, Int, Bool) async throws -> ExtractionResult
    private let client = LLMClient()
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
            self.extractWithDiag = { input, config, key, now, zone, reminder, usedLocalOCR in
                let result = try await custom(input, config, key, now, zone, reminder)
                let diag = DiagnosticEntry(providerID: config.id, providerName: config.name, model: config.model,
                                           httpStatus: 200, usedFallbackParams: false, usedLocalOCR: usedLocalOCR,
                                           parsedEventCount: result.events.count, rawResponseSnippet: "")
                return ExtractionResult(extraction: result, diagnostic: diag)
            }
        } else {
            self.extractWithDiag = { input, config, key, now, zone, reminder, usedLocalOCR in
                try await LLMClient().extractWithDiagnostics(input: input, config: config, key: key, now: now, timeZone: zone, reminder: reminder, usedLocalOCR: usedLocalOCR)
            }
        }
        smokeMode = !integrateSystem || CommandLine.arguments.contains("--ui-smoke")
        do {
            let local = try LocalStore(directory: directory); store = local
            preferences = try local.loadPreferences()
            try local.prune(); receipts = try local.receipts()
            diagnostics = local.loadDiagnostics()
            if preferences.keepDraft, let saved = try local.loadDraft() {
                // Never restore a consumed draft: the journal is authoritative after a crash.
                let consumed = Set(receipts.map { $0.draft.id })
                let completed = Set(receipts.filter { $0.status == "saved" && $0.warning == nil }.map { $0.draft.id })
                if !saved.drafts.isEmpty && saved.drafts.allSatisfy({ completed.contains($0.id) }) {
                    try local.clearDraft()
                } else {
                    text = saved.text
                    drafts = saved.drafts.filter { !consumed.contains($0.id) }
                    questions = saved.questions
                    if !drafts.isEmpty { stage = .review }
                }
            }
        } catch { errorMessage = error.localizedDescription; store = nil }
        selectedPreset = preferences.activeProvider
        configDraft = preferences.providers.first { $0.id == selectedPreset } ?? ProviderConfig(preset: ProviderPreset.all[1])
        if !smokeMode {
            configuredProviderIDs = Set(preferences.providers.filter { KeychainStore.contains(provider: $0.id) }.map(\.id))
        }
        if !smokeMode { refreshCalendars() }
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
    var canAnalyze: Bool { !writing && !isGenerating && (!text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty) }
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
        if selectedDrafts.contains(where: { !$0.conflicts.isEmpty }) { return selectedDrafts.count == 1 ? "仍然添加" : "仍然添加 \(selectedDrafts.count) 项" }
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
        refreshConflicts(notify: false)
        guard previous == selectedDrafts.map({ $0.conflicts }) else {
            reportFailure("冲突已变化", "请检查更新后的冲突，再选择仍然添加。"); return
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
        guard !writing, !isGenerating, !selectedDrafts.isEmpty else { return }
        do {
            try finishDraftOperation(removing: Set(selectedDrafts.map(\.id)), hideAfter: true)
            activityLabel = "已删除待添加日程"
        } catch {
            reportFailure("草稿删除未完成", error.localizedDescription)
        }
    }
    private func finishDraftOperation(removing ids: Set<UUID>, hideAfter: Bool) throws {
        guard let store else { throw AppError("本机存储不可用，无法清理这次输入。") }
        let pending = drafts.filter { !ids.contains($0.id) }
        // Persist the end of the operation before dismissing, including for background writes.
        if preferences.keepDraft && !pending.isEmpty {
            try store.saveDraft(.init(text: text, drafts: pending, questions: questions))
        } else {
            try store.clearDraft()
        }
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
    var inputHeight: CGFloat {
        var height: CGFloat = 318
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
        if editingID != nil { height += 330 }
        if !questions.isEmpty { height += 50 }
        return min(660, max(320, height))
    }
    var receiptHeight: CGFloat {
        let items = batchReceipts
        if items.isEmpty { return 340 }
        var height: CGFloat = 155
        for item in items {
            height += 188
            if !item.draft.conflicts.isEmpty { height += 34 }
            if item.draft.event.timingNote != nil || !item.draft.event.assumptions.isEmpty { height += 38 }
        }
        if errorMessage != nil { height += 64 }
        return min(650, max(340, height))
    }
    func inputChanged() {
        generation?.cancel(); revision = UUID(); isGenerating = false; drafts = []; questions = []; isDemo = false
        if stage == .analyzing { stage = .input; resizePanel?() }
        persistDraft()
    }
    func persistPreferences() {
        do { guard let store else { throw AppError("存储不可用，设置未保存。") }; try store.savePreferences(preferences) }
        catch { errorMessage = error.localizedDescription }
        applyAppearance()
    }
    func persistDraft() {
        guard let store, !isDemo else { return }
        do {
            if preferences.keepDraft && (!text.isEmpty || !drafts.isEmpty || !questions.isEmpty) { try store.saveDraft(.init(text: text, drafts: drafts, questions: questions)) }
            else { try store.clearDraft() }
        } catch { errorMessage = "草稿保存失败：\(error.localizedDescription)" }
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
        guard completed || preferences.keepDraft || (text.isEmpty && pending.isEmpty) else {
            throw AppError("当前有未完成的输入。请先处理，或开启“保留未完成的输入”，再安装更新。")
        }
        guard let store else { throw AppError("本机存储不可用，无法安全保存更新前的状态。") }
        try store.savePreferences(preferences)
        if preferences.keepDraft && !completed { try store.saveDraft(.init(text: text, drafts: pending, questions: questions)) }
        else { try store.clearDraft() }
        if completed { text = ""; attachments = []; drafts = []; questions = [] }
    }
    func applyAppearance() {
        NSApp.appearance = preferences.appearance == "light" ? NSAppearance(named: .aqua) : preferences.appearance == "dark" ? NSAppearance(named: .darkAqua) : nil
    }
    func setStage(_ newStage: CaptureStage) { if newStage == .input { editingID = nil }; stage = newStage; resizePanel?() }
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
        if let clientErr = error as? LLMClientError, let status = clientErr.diagnostic.httpStatus, [400, 415, 422].contains(status) {
            return true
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
            var res = try await extractWithDiag(workingInput, config, key, now, zone, reminder, usedOCR)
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
            var res = try await extractWithDiag(ocrInput, config, key, now, zone, reminder, true)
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
        guard store != nil else { reportFailure("无法开始生成", "请先解决本机存储错误。"); return }
        let config = activeConfig
        let key: String
        do { key = try readKey(config.id); guard !key.isEmpty else { throw AppError("先在设置中保存 API Key，再生成日程。") } }
        catch { reportFailure("无法开始生成", error.localizedDescription); return }
        generation?.cancel(); let token = UUID(); revision = token
        let inputText = text, files = attachments, now = Date(), zone = preferences.timeZone, reminder = preferences.reminderMinutes
        let targetCalendar = preferences.calendarID, background = preferences.runInBackground
        let automatic = background || !preferences.confirmBeforeAdding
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
                let outcome = try await runExtractionWithOCRFallback(input: input, config: config, key: key, now: now, zone: zone, reminder: reminder)
                try Task.checkCancellation(); guard revision == token else { return }
                recordDiagnostic(outcome.diagnostic)
                let result = outcome.extraction
                drafts = result.events.map { makeDraft($0, calendarID: targetCalendar) }
                resolveTargets()
                questions = result.questions
                isGenerating = false
                refreshConflicts(notify: false); persistDraft()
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
                if automatic && (background || !preferences.confirmBeforeAdding) {
                    let missingCalendarAccess = drafts.contains(where: { !$0.usesReminders }) && !calendar.hasAccess
                    let missingReminderAccess = drafts.contains(where: \.usesReminders) && !calendar.hasReminderAccess
                    guard !missingCalendarAccess && !missingReminderAccess else {
                        setStage(.review)
                        reportFailure("需要授权才能自动添加", "请允许日历或提醒事项访问权限，草稿已保留。")
                        return
                    }
                    guard DraftValidator.canAddAutomatically(drafts, questions: questions) else {
                        setStage(.review)
                        reportFailure("日程需要你处理", "部分日程缺少目标日历或格式有误，尚未自动添加。草稿已保留。")
                        return
                    }
                    writeSelected(dismissWhenClean: background)
                } else {
                    setStage(.review)
                    activityLabel = "\(drafts.count) 项日程待确认"
                    if !panelIsVisible() { reportFailure("日程待确认", "已生成 \(drafts.count) 项日程，尚未添加。请检查后确认添加。") }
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
                setStage(.input)
                if !(error is CancellationError) && (error as? URLError)?.code != .cancelled {
                    reportFailure("日程生成失败", error.localizedDescription + "（输入已保留，也可按原文直接记为待办）")
                } else { activityLabel = "已取消生成" }
            }
        }
        if preferences.runInBackground { hidePanel?() }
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
                    let json = String(decoding: try JSONEncoder().encode(original.event), as: UTF8.self)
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
        inputChanged()
        for url in urls {
            guard attachments.count < 5 else { errorMessage = "一次最多添加 5 个附件。"; break }
            do { attachments.append(try AttachmentProcessor.load(url: url)) }
            catch { errorMessage = error.localizedDescription }
        }
        resizePanel?()
    }
    /// Applies a relative timeframe locally: no model call, same resolver the extraction path uses.
    func applyQuickTime(_ window: DueWindow, to id: UUID) {
        guard !isDemo, !writing, !isGenerating, editingID == nil,
              let index = drafts.firstIndex(where: { $0.id == id }) else { return }
        var event = drafts[index].event
        event.allDay = false; event.startLocal = nil; event.endLocal = nil; event.timingNote = nil
        event.timeZone = TimeZone(identifier: event.timeZone) == nil ? preferences.timeZone : event.timeZone
        event.dueDay = window.day?.rawValue; event.dayPart = window.part?.rawValue
        let resolved = TimingResolver.apply(to: event, now: Date(), fallbackTimeZone: preferences.timeZone)
        guard resolved.startLocal != nil else { errorMessage = "无法换算“\(window.label)”，请手动填写时间。"; return }
        drafts[index].event = resolved
        drafts[index].reviewed = false; drafts[index].conflictAcknowledged = false
        errorMessage = nil
        refreshConflicts(notify: false); persistDraft(); resizePanel?()
        activityLabel = "已按“\(window.label)”设定提醒，请确认"
    }
    /// Adjusts an already-written receipt in place using a local quick window.
    func adjustSavedReceipt(_ receipt: OperationReceipt, by window: DueWindow) {
        guard !writing, !isGenerating else { return }
        let zone = TimeZone(identifier: receipt.draft.event.timeZone) == nil ? preferences.timeZone : receipt.draft.event.timeZone
        guard let resolved = try? window.resolve(now: Date(), timeZone: zone) else {
            errorMessage = "无法换算“\(window.label)”。"; return
        }
        rescheduleReceipt(receipt, startLocal: resolved.startLocal, endLocal: nil, allDay: false, timingNote: resolved.note)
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
    func updateSavedReceiptTime(_ receipt: OperationReceipt, start: Date, end: Date?, allDay: Bool) {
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
        rescheduleReceipt(receipt, startLocal: startLocal, endLocal: endLocal, allDay: allDay, timingNote: "已手动调整时间。")
    }
    private func rescheduleReceipt(_ receipt: OperationReceipt, startLocal: String, endLocal: String?, allDay: Bool, timingNote: String?) {
        guard !writing, !isGenerating, let store else { return }
        writing = true
        defer { writing = false }
        do {
            var updated = try calendar.reschedule(receipt, startLocal: startLocal, endLocal: endLocal, allDay: allDay, allDayReminder: preferences.allDayReminder)
            updated.draft.event.timingNote = timingNote
            updated.draft.conflicts = preferences.checkConflicts ? ((try? calendar.conflicts(for: updated.draft)) ?? []) : []
            try store.record(updated)
            updateReceipt(updated)
            errorMessage = nil
            activityLabel = "已调整：\(updated.draft.event.title) · \(Self.briefWhen(updated.draft.event))"
            resizePanel?()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
    /// Fallback when the model fails or returns empty: saves the raw input locally as an ASAP task.
    func saveRawTextFallback() {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !writing, !isGenerating else { return }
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
        event = TimingResolver.apply(to: event, now: Date(), fallbackTimeZone: preferences.timeZone)
        let draft = makeDraft(event, calendarID: preferences.calendarID)
        drafts = [draft]
        questions = []
        errorMessage = nil
        refreshConflicts(notify: false)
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
        guard event.isTask, remindersDestinationReady, let list = preferences.reminderListID else {
            return Draft(event: event, calendarID: calendarID)
        }
        return Draft(event: event, calendarID: list, toReminders: true)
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
        guard attachments.count < 5, data.count <= 20 * 1024 * 1024 else { errorMessage = "图片超过 20 MB 或附件超过 5 个。"; return }
        inputChanged(); attachments.append(.init(name: "粘贴的图片", data: data, kind: "image")); resizePanel?()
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
            return "已添加：\(first.draft.event.title) · \(briefWhen(first.draft.event))"
        }
        return "已添加 \(saved.count) 项日程"
    }

    func writeSelected(dismissWhenClean: Bool = true) {
        guard canWrite else { reportFailure("日程尚未处理", "请补全日程并核对时间后再确认。"); return }
        guard let store else { reportFailure("日程处理失败", "本机存储不可用，草稿仍保留在窗口中。"); return }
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
        let batchID = UUID()
        let intents = Set(selected.map(\.intent))
        let verb = intents == [.cancel] ? "取消" : intents == [.update] ? "改期" : "添加"
        writing = true; batchReceipts = []; errorMessage = nil; activityLabel = "正在\(verb)日程…"
        defer {
            writing = false
            let saved = batchReceipts.filter { $0.status == "saved" }.count
            let hasFailureOrWarning = errorMessage != nil || batchReceipts.contains(where: { $0.status != "saved" || $0.warning != nil }) || saved != selected.count
            let hasBackgroundConflicts = dismissWhenClean && selected.contains(where: { !$0.conflicts.isEmpty }) && intents == [.add] && stage != .review
            if hasFailureOrWarning {
                persistDraft(); setStage(.receipt)
                let detail = errorMessage ?? batchReceipts.compactMap(\.warning).first ?? batchReceipts.first(where: { $0.status != "saved" })?.message ?? "部分日程尚未完成。"
                reportFailure("日程\(verb)未全部完成", "已完成 \(saved)/\(selected.count) 项。\n\(detail)\n请在结果或近期记录中核对，不会自动重试。")
            } else {
                activityLabel = intents == [.add] ? Self.summaryLabel(for: batchReceipts) : "已\(verb) \(saved) 项日程"
                let shouldHide = dismissWhenClean && !hasBackgroundConflicts
                do {
                    try finishDraftOperation(removing: Set(selected.map(\.id)), hideAfter: shouldHide)
                    if hasBackgroundConflicts {
                        reportFailure("已添加（存在时间冲突）", "新日程已写入，但与已有安排时间重叠。可在此直接改时间或撤销。")
                    }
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
            catch { receipt.status = "uncertain"; receipt.message = "保存结果需核对：\(error.localizedDescription)" }
            do { try store.record(receipt) }
            catch { errorMessage = error.localizedDescription }
            receipts.insert(receipt, at: 0); batchReceipts.append(receipt)
            if let index = drafts.firstIndex(where: { $0.id == draft.id }) { drafts[index].selected = false }
            if errorMessage != nil { break }
        }
    }
    func reconcile(_ receipt: OperationReceipt) {
        guard let store else { return }
        do { let updated = try calendar.reconcile(receipt); try store.record(updated); updateReceipt(updated) }
        catch { errorMessage = error.localizedDescription }
    }
    func undo(_ receipt: OperationReceipt) {
        guard let store else { return }
        do {
            var prepared = receipt; prepared.status = "undoing"; try store.record(prepared)
            do {
                let updated = try calendar.undo(receipt)
                try store.record(updated)
                updateReceipt(updated)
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
