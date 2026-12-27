import AppKit
import SwiftUI
import Combine

enum NativeAppearance: String, CaseIterable, Identifiable {
    case system, light, dark
    var id: String { rawValue }
    var title: String {
        switch self {
        case .system: return "跟随系统"
        case .light: return "浅色"
        case .dark: return "深色"
        }
    }
    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

@MainActor
final class AppEnvironment: ObservableObject {
    let navigation = AppNavigation()
    let taskWorkspace: TaskWorkspaceModel
    let notesWorkspace: NotesWorkspaceModel
    private lazy var tipTapNoteLinks = TipTapNoteLinks(tasks: taskWorkspace, notes: notesWorkspace,
                                                      directory: workspaceDirectory)
    lazy var noteHistoryStore = NoteHistoryStore(directory: workspaceDirectory, calendar: taskWorkspace.calendar)
    @Published var noteHistoryRequest: NoteHistoryRequest?
    @Published var notesImmersive = false
    private var cachedTipTapNoteEditor: TipTapNoteWebView?
    var floatingTipTapEditors: [UUID: TipTapNoteWebView] = [:]
    lazy var tipTapNoteCommandRouter = TipTapNoteCommandRouter(navigation: navigation) { [weak self] in
        self?.activeTipTapNoteEditor
    }

    var tipTapNoteEditor: TipTapNoteWebView {
        if let cachedTipTapNoteEditor { return cachedTipTapNoteEditor }
        let editor = makeTipTapNoteEditor(commandState: TipTapNoteCommandState())
        cachedTipTapNoteEditor = editor
        return editor
    }

    func makeTipTapNoteEditor(commandState: TipTapNoteCommandState, surface: TipTapNoteSurface = .main) -> TipTapNoteWebView {
        let editor = TipTapNoteWebView(notes: notesWorkspace, directory: workspaceDirectory,
                                      commandState: commandState, links: tipTapNoteLinks, surface: surface)
        editor.openLink = { [weak self, weak editor] url in
            guard let self else { return false }
            if NativeResourceLink(url: url) != nil, let id = editor?.presentedNoteID,
               let note = notesWorkspace.note(id), note.deletedAt == nil {
                notesWorkspace.visitHistory.select(id)
            }
            return openResourceLink(url)
        }
        editor.openLinkFloating = { [weak self] url in
            self?.openResourceLinkFloating(url) == true
        }
        editor.onCommandContextChanged = { [weak self] in self?.tipTapNoteCommandRouter.refresh() }
        editor.onLeaveNote = { [weak self] id in self?.scheduleNoteSnapshot(id) }
        editor.makeTagPicker = { [weak self] id, close in self?.makeNoteTagPicker(for: id, close: close) }
        editor.makeSelectionTaskPopover = { [weak self] text, confirm, cancel in
            self?.makeNoteSelectionTaskPopover(initialText: text, onConfirm: confirm, onCancel: cancel) ?? AnyView(EmptyView())
        }
        editor.checklistReminderNotice = { [weak self] in self?.reminders.checklistReminderNotice }
        editor.onFilterTag = { [weak self] tag, id in self?.filterNotes(by: tag, from: id, floating: surface == .floating) }
        editor.onCreateTasks = { [weak self, weak editor] text, noteID, blockID, draft in
            guard let self, let note = notesWorkspace.note(noteID), note.deletedAt == nil else { return nil }
            let ids = taskWorkspace.createTasksFromSelection(text, noteID: noteID, blockID: blockID,
                listName: draft?.listName,
                schedule: draft?.schedule,
                priority: draft?.priority ?? .none,
                tags: draft?.tags ?? [],
                reminder: draft?.reminder,
                reminderOffsets: draft.flatMap { $0.reminderOffsets.isEmpty ? nil : $0.reminderOffsets },
                repeatFrequency: draft?.frequency ?? .never,
                recurrenceRule: draft?.recurrenceRule,
                feedback: surface == .floating ? editor?.noteFeedback : feedback,
                viewTask: { [weak self] id in
                    self?.openTask(id)
                    if surface == .floating { NativeMainWindowPresenter.activate() }
                },
                afterUndo: { [weak editor] in editor?.dismissTaskLinkOffer(for: noteID) })
            guard ids.count == 1, let id = ids.first, let task = taskWorkspace.task(for: id) else { return nil }
            return ["href": NativeResourceLink.task(id).url.absoluteString, "title": task.title, "kind": "task"]
        }
        return editor
    }
    let workspaceDirectory: URL
    var visibleTipTapNoteEditor: TipTapNoteWebView? {
        guard navigation.destination.isNotes, let editor = cachedTipTapNoteEditor,
              editor.presentedNoteID != nil, editor.window?.isVisible == true,
              !editor.isHiddenOrHasHiddenAncestor else { return nil }
        return editor
    }
    var activeTipTapNoteEditor: TipTapNoteWebView? {
        guard let window = NSApp.keyWindow else { return nil }
        if let panel = window as? FloatingEditorPanel, case .note(let id) = panel.editorID,
           let editor = floatingTipTapEditors[id], editor.window === panel, editor.presentedNoteID == id {
            return editor
        }
        guard let editor = visibleTipTapNoteEditor, editor.window === window else { return nil }
        return editor
    }

    func prepareMainNoteHandoff(_ id: UUID) async throws {
        guard let editor = cachedTipTapNoteEditor else { return }
        try await editor.relinquishEditing(of: id)
        try await flushWorkspaceChanges()
    }

    func resumeMainNoteEditing(_ id: UUID) { cachedTipTapNoteEditor?.resumeEditing(of: id) }

    private var tipTapNoteEditors: [TipTapNoteWebView] {
        Array(floatingTipTapEditors.values) + [cachedTipTapNoteEditor].compactMap { $0 }
    }
    let reminders: NativeReminderService
    /// 应用内自更新（本地目录通道）：设置页配置通道，启动时静默检查一次。
    let selfUpdate: SelfUpdateModel
    let systemCalendar: CalendarSyncCoordinator
    let systemReminders: RemindersSyncCoordinator
    let focusStore: FocusStore
    let companion: CompanionSceneDirector
    let taskActivityStore: TaskActivityStore
    let taskCommentStore: TaskCommentStore
    let summaryStore: SummaryStore
    let weeklyPlanning: WeeklyPlanningContext
    let countdownStore: CountdownStore
    let meetingStore: MeetingStore
    let aiModels: AIModelStore
    let aiChat: AIChatStore
    let assistantMemories: AssistantMemoryStore
    let assistantBriefing: AssistantBriefingStore
    let meetingFollowUps: MeetingFollowUpStore
    let aiScheduledJobs: AIScheduledJobStore
    var assistantStarted = false
    var aiSchedulerStarted = false
    lazy var aiScheduler = AIScheduledJobRunner(store: aiScheduledJobs, chats: aiChat,
        canRun: { [weak self] in self?.canSeedWelcomeGuide == true }) { [weak self] job, run, model in
            guard let self else { return { _, _, _, _, _ in throw AIBackendError.unavailable } }
            var client = self.conversationClient()
            client.scheduledTask = ["id": job.id.uuidString, "title": job.title,
                "scheduledFor": ISO8601DateFormatter().string(from: run.scheduledFor), "timeZone": job.schedule.timeZoneID]
            return client.generator(for: model)
        }
    let filterStore: FilterStore
    /// 任务列表的排序/分组记忆（modules/view-preferences.json，独立于任务快照）。
    let viewPreferences: TaskViewPreferenceStore
    /// 全应用唯一的瞬态结果通道：任务动作经 workspace.feedbackSink 上报到这里。
    let feedback: FeedbackCenter
    let searchSession = WorkspaceSearchSession()
    private let moduleStores: [ModuleStoreFlushable]
    @Published private(set) var storageError: String?
    /// 侧栏显隐与列表宽度等纯界面状态；测试/预览传 nil 时不落盘。
    private let layoutPreferences: UserDefaults?
    private static let sidebarVisibleDefaultsKey = "workspace.sidebarVisible"
    private static let notesFolderPaneHiddenDefaultsKey = "notes.folderPaneHidden"
    @Published var sidebarVisible: Bool {
        didSet { layoutPreferences?.set(sidebarVisible, forKey: Self.sidebarVisibleDefaultsKey) }
    }
    /// 笔记页文件夹列的“手动收起”偏好；只影响 notes destination 的二级导航列。
    @Published var notesFolderPaneHidden: Bool {
        didSet { layoutPreferences?.set(notesFolderPaneHidden, forKey: Self.notesFolderPaneHiddenDefaultsKey) }
    }
    private let repository: NativePreviewRepository
    var knowledgeIndex: LocalKnowledgeIndex { repository.knowledgeIndex }
    private let persistence: PersistenceCoordinator
    private var taskWidget: TaskWidgetBridge?
    private var automation: NativeAutomationBridge?
    lazy var widgetQuickAdd = WidgetQuickAddController(workspace: taskWorkspace,
        appearance: { [weak self] in self?.appearance ?? .system })
    @Published private(set) var storageNeedsReload = false
    private var storageReplacementPending = false
    private var subscriptions = Set<AnyCancellable>()
    private var loadFailed = false
    private var calendarNeedsSync = false
    /// 本次启动前是否已有落盘工作区：区分真正的新装首启与老用户升级。
    private(set) var hadStoredWorkspace = false
    /// 新手引导只在存储可用时种入，避免读档失败时覆盖或产生只存在于内存的数据。
    var canSeedWelcomeGuide: Bool { !loadFailed && !storageNeedsReload && !storageReplacementPending }
    var documentReadCount: Int { repository.documentReadCount }
    var originalContentReadCount: Int { repository.originalContentReadCount }
    @Published var commandPalettePresented = false
    @Published var welcomeGuideWelcomePresented = false
    @Published var settingsSection: SettingsSection = .general
    @Published private(set) var quickAddRequest = 0
    @Published var appearance: NativeAppearance {
        didSet {
            preferences.set(appearance.rawValue, forKey: "appearance")
            // 必须同时落到 AppKit：SwiftUI 的 preferredColorScheme 传 nil
            // 表示「不覆盖」而非「跟随系统」，切回跟随系统时不会自己刷新。
            AppearanceRuntime.apply(appearance)
        }
    }
    @Published var backgroundTheme: NativeBackgroundTheme {
        didSet {
            preferences.set(backgroundTheme.rawValue, forKey: "backgroundTheme")
            NativeThemeBridge.theme = backgroundTheme
        }
    }
    @Published var backgroundIntensity: NativeBackgroundIntensity {
        didSet {
            preferences.set(backgroundIntensity.rawValue, forKey: "backgroundIntensity")
            NativeThemeBridge.intensity = backgroundIntensity
        }
    }
    @Published var backgroundAnimated: Bool {
        didSet { preferences.set(backgroundAnimated, forKey: "backgroundAnimated") }
    }
    @Published var appearanceMaterial: WFAppearanceMaterial {
        didSet {
            preferences.set(appearanceMaterial.rawValue, forKey: "appearanceMaterial")
            NativeThemeBridge.material = appearanceMaterial
        }
    }
    @Published var companionEnabled: Bool {
        didSet {
            preferences.set(companionEnabled, forKey: "companionEnabled")
            companion.setEnabled(companionEnabled)
        }
    }
    @Published var companionCharacter: CompanionCharacter {
        didSet { preferences.set(companionCharacter.rawValue, forKey: "companionCharacter") }
    }
    // Preferences and window restoration use the Native bundle's own domain.
    // Only the separate WorkFollowNativePreview directory is opened.
    private let preferences: UserDefaults

    init(clock: @escaping () -> Date = NativeAcceptanceConfiguration.makeClock(), calendar: Calendar = .current,
         directory: URL = NativePreviewRepository.directory,
         layoutPreferences: UserDefaults? = nil) {
        workspaceDirectory = directory
        repository = NativePreviewRepository(directory: directory)
        persistence = PersistenceCoordinator(repository: repository)
        reminders = NativeReminderService(clock: clock, calendar: calendar, directory: directory.appendingPathComponent("modules"))
        selfUpdate = SelfUpdateModel()
        selfUpdate.consumeHelperStatus()
        // 启动稍作等待再静默检查：目录可能在同步中，启动即读容易扑空。
        // （领域模型 Task 遮蔽了并发 Task，本模块一律写 _Concurrency.Task。）
        _Concurrency.Task { [selfUpdate] in
            try? await _Concurrency.Task.sleep(nanoseconds: 2_500_000_000)
            selfUpdate.checkSilently()
        }
        systemCalendar = CalendarSyncCoordinator(directory: directory.appendingPathComponent("modules"))
        systemReminders = RemindersSyncCoordinator(directory: directory.appendingPathComponent("modules"), clock: clock, calendar: calendar)
        let preferences = UserDefaults.standard
        self.preferences = preferences
        self.layoutPreferences = layoutPreferences
        sidebarVisible = layoutPreferences?.object(forKey: Self.sidebarVisibleDefaultsKey) as? Bool ?? true
        notesFolderPaneHidden = layoutPreferences?.object(forKey: Self.notesFolderPaneHiddenDefaultsKey) as? Bool ?? false
        appearance = NativeAcceptanceConfiguration.appearance ?? NativeAppearance(rawValue:
            preferences.string(forKey: "appearance") ?? "system") ?? .system
        backgroundTheme = NativeBackgroundTheme(rawValue:
            preferences.string(forKey: "backgroundTheme") ?? "none") ?? .none
        backgroundIntensity = NativeBackgroundIntensity(rawValue:
            preferences.string(forKey: "backgroundIntensity") ?? "medium") ?? .medium
        backgroundAnimated = preferences.object(forKey: "backgroundAnimated") as? Bool ?? true
        appearanceMaterial = WFAppearanceMaterial(rawValue:
            preferences.string(forKey: "appearanceMaterial") ?? "classic") ?? .classic
        companion = CompanionSceneDirector(now: clock, calendar: calendar)
        companionEnabled = preferences.object(forKey: "companionEnabled") as? Bool ?? false
        companionCharacter = CompanionCharacter(rawValue:
            preferences.string(forKey: "companionCharacter") ?? "cat") ?? .cat
        var snapshot: NativeWorkspaceSnapshot?
        var failure: Error?
        do { snapshot = try repository.loadDeferred() } catch { failure = error }
        var comparisonImportIssue: Error?
        if failure == nil {
            do {
                if try repository.importMarkdownComparisonNotes() { snapshot = try repository.loadDeferred() }
            } catch { comparisonImportIssue = error }
        }
        hadStoredWorkspace = snapshot != nil
        let feedback = FeedbackCenter(
            completionSoundEnabled: preferences.object(forKey: "completionSoundEnabled") as? Bool ?? true,
            playSound: { Self.playFeedbackSound($0) })
        self.feedback = feedback
        if let comparisonImportIssue {
            feedback.show(FeedbackEvent(kind: .error, message: "旧 Markdown 笔记导入失败：\(comparisonImportIssue.localizedDescription)"))
        }
        // Notes are tasks now. Import legacy note rows once; afterwards the
        // metadata flag tells us to ignore the retained notes table.
        let legacyNotes: [Note] = snapshot?.notesMergedIntoTasks == true
            ? [] : (snapshot?.notes ?? [])
        let existingTaskIDs = Set(snapshot?.tasks.map(\.id) ?? [])
        let legacyNoteTasks = legacyNotes
            .filter { !existingTaskIDs.contains($0.id) }
            .map { $0.migratedTask() }
        taskWorkspace = TaskWorkspaceModel(clock: clock, calendar: calendar,
            initialTasks: (snapshot?.tasks ?? []) + legacyNoteTasks,
            initialLists: snapshot?.taskLists ?? [],
            initialListMeta: snapshot?.taskListMeta,
            initialListFolders: snapshot?.taskListFolders,
            initialListSections: snapshot?.taskListSections,
            initialTags: snapshot?.taskTags,
            layoutDefaults: layoutPreferences)
        StickyNoteWindowController.shared.attach(workspace: taskWorkspace)
        notesWorkspace = NotesWorkspaceModel(taskWorkspace: taskWorkspace,
                                             folders: snapshot?.noteFolders ?? [],
                                             folderMetadata: snapshot?.noteFolderMetadata ?? [],
                                             clock: clock,
                                             layoutDefaults: layoutPreferences)
        if !legacyNoteTasks.isEmpty {
            do { try repository.mergeNotesAsTasks(legacyNoteTasks) }
            catch { failure = error }
        }
        focusStore = FocusStore(clock: clock, calendar: calendar, directory: directory.appendingPathComponent("modules"))
        taskActivityStore = TaskActivityStore(clock: clock, directory: directory.appendingPathComponent("modules"))
        taskCommentStore = TaskCommentStore(clock: clock, directory: directory.appendingPathComponent("modules"))
        taskWorkspace.attachActivityStore(taskActivityStore)
        focusStore.onTaskFocusStarted = { [weak taskActivityStore, weak taskWorkspace] taskID, stopwatch in
            guard taskWorkspace?.task(for: taskID) != nil else { return }
            taskActivityStore?.recordFocusStart(taskID: taskID, stopwatch: stopwatch)
        }
        focusStore.notifier = FocusNotifier()
        summaryStore = SummaryStore(clock: clock, directory: directory.appendingPathComponent("modules"))
        weeklyPlanning = WeeklyPlanningContext(clock: clock, calendar: calendar)
        countdownStore = CountdownStore(clock: clock)
        let aiModels = AIModelStore(directory: directory.appendingPathComponent("modules"))
        self.aiModels = aiModels
        aiChat = AIChatStore(directory: directory.appendingPathComponent("modules"))
        assistantMemories = AssistantMemoryStore(directory: directory.appendingPathComponent("modules"))
        assistantBriefing = AssistantBriefingStore(directory: directory.appendingPathComponent("modules"), clock: clock, calendar: calendar)
        meetingFollowUps = MeetingFollowUpStore(directory: directory.appendingPathComponent("modules"), clock: clock)
        aiScheduledJobs = AIScheduledJobStore(directory: directory.appendingPathComponent("modules"), clock: clock)
        meetingStore = MeetingStore(directory: directory.appendingPathComponent("modules"),
            ai: MeetingPiClient(textModel: { try aiModels.request() }))
        filterStore = FilterStore(clock: clock)
        viewPreferences = TaskViewPreferenceStore(directory: directory.appendingPathComponent("modules"))
        taskWorkspace.attachFilterStore(filterStore)
        taskWorkspace.feedbackSink = feedback

        // 倒计时的提醒也走同一个排程服务。偏移量语义与任务相反（非负整天，
        // 锚在当天 09:00），由服务按来源分别映射；这里只把记录来源接上。
        reminders.countdownStore = countdownStore
        moduleStores = [focusStore, taskActivityStore, taskCommentStore, summaryStore, countdownStore, meetingStore, filterStore, TemplateStore.shared, viewPreferences, reminders, systemCalendar, systemReminders, aiChat]
        NativeThemeBridge.theme = backgroundTheme
        NativeThemeBridge.intensity = backgroundIntensity
        NativeThemeBridge.material = appearanceMaterial
        // 冷启动时 didSet 不会跑，外观要在这里落一次 AppKit。
        AppearanceRuntime.apply(appearance)
        AISelectionWindowController.shared.makeClient = { [weak self] in self?.conversationClient() }
        AISelectionWindowController.shared.undoAction = { [weak self] in self?.undoAIAction($0) }
        AISelectionWindowController.shared.canUndoAction = { [weak self] in self?.taskWorkspace.automationUndoID == $0.undoID }
        taskWorkspace.placementFeedback = { [weak self] before, after, count in
            guard let self else { return false }
            return TaskPlacementFeedback.present(before: before, after: after, count: count,
                destination: self.navigation.destination, workspace: self.taskWorkspace,
                center: self.feedback, open: { [weak self] in self?.openTask($0) })
        }
        reminders.onOpen = { [weak self] delivery in
            switch delivery.kind {
            case .task:
                self?.openCalendarTask(.init(taskID: delivery.sourceID, occurrence: delivery.occurrence))
            case .checklistItem:
                _ = self?.openCalendarTask(.init(taskID: delivery.sourceID, occurrence: delivery.occurrence))
                if let blockID = delivery.checklistItemID {
                    self?.taskWorkspace.requestChecklistReveal(taskID: delivery.sourceID, blockID: blockID)
                }
            case .countdown: self?.navigation.destination = .countdown
            case .test: break
            }
        }
        reminders.install()
        systemReminders.onNeedsSync = { [weak self] in self?.flushThenSyncReminders() }
        systemReminders.onSyncFinished = { [weak self] in self?.updateReminderProvider() }
        systemReminders.applyExternal = { [weak self] reference, fields, expected in
            guard let self, !self.loadFailed, !self.storageNeedsReload, !self.storageReplacementPending,
                  let occurrence = CalendarTaskReference.resolve(reference, tasks: self.taskWorkspace.tasksInActiveLists, calendar: calendar) else { return false }
            var current = ReminderTaskMapping.fields(occurrence.task, calendar: calendar)
            if self.taskWorkspace.mutedListNames.contains(occurrence.task.list.name) { current.alarms = [] }
            guard current == expected else { return false }
            guard self.taskWorkspace.applyRemindersEdit(occurrence, fields: fields).taskID != nil else { return false }
            return await withCheckedContinuation { continuation in
                self.persistence.flush { continuation.resume(returning: $0 == nil) }
            }
        }
        for publisher in [reminders.objectWillChange.eraseToAnyPublisher(), systemCalendar.objectWillChange.eraseToAnyPublisher(), systemReminders.objectWillChange.eraseToAnyPublisher()] {
            publisher.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &subscriptions)
        }
        // Views read these nested preferences through their environment object.
        // Forward invalidation so menu changes redraw without a task mutation.
        viewPreferences.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }.store(in: &subscriptions)
        repository.onDocumentFailure = { [weak self] error in
            DispatchQueue.main.async {
                guard let self else { return }
                self.loadFailed = true
                self.storageError = "正文读取失败，自动保存已停用：\(error.localizedDescription)"
            }
        }
        persistence.onResult = { [weak self] error in
            DispatchQueue.main.async {
                guard let self else { return }
                if self.storageNeedsReload || self.loadFailed { return }
                if let error { self.storageError = "数据保存失败：\(error.localizedDescription)" }
                else if let error = self.focusStore.storageError ?? self.taskActivityStore.storageError {
                    self.storageError = "历史记录读取失败，该模块保存已停用：\(error.localizedDescription)"
                } else { self.storageError = nil }
                if error == nil, self.calendarNeedsSync {
                    self.calendarNeedsSync = false
                    self.syncRemindersNow()
                }
            }
        }
        if let failure { loadFailed = true; storageError = "预览数据读取失败，自动保存已停用：\(failure.localizedDescription)" }
        else if let failure = focusStore.storageError ?? taskActivityStore.storageError {
            storageError = "历史记录读取失败，该模块保存已停用：\(failure.localizedDescription)"
        }
        Timer.publish(every: 60, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in
                self?.taskWorkspace.refreshDates()
                self?.countdownStore.refresh()
            }
            .store(in: &subscriptions)
        NotificationCenter.default.publisher(for: .NSCalendarDayChanged)
            .sink { [weak self] _ in
                self?.taskWorkspace.refreshDates()
                self?.countdownStore.refresh()
            }
            .store(in: &subscriptions)
        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in
                self?.taskWorkspace.refreshDates()
                self?.countdownStore.refresh()
                self?.refreshSystemIntegrations()
                self?.refreshAssistantBriefingAutomatically()
                self?.checkAIScheduledJobs()
                _Concurrency.Task { @MainActor [weak self] in await self?.taskWidget?.processPending() }
            }
            .store(in: &subscriptions)
        // B2 笔记↔任务联动：笔记详情展示/勾选/打开 sourceNoteID 关联的任务。
        notesWorkspace.openTask = { [weak self] id in self?.openTask(id) }
        applyAcceptanceDestination()
        taskWorkspace.organizationMetadataChanges
            .merge(with: notesWorkspace.folderMetadataChanges)
            .sink { [weak self] in self?.flushMetadata() }
            .store(in: &subscriptions)
        // Reminders consume domain changes, not every UI revision. Body edits,
        // selection and filter changes must not scan/rebuild notification state.
        // Coalesce title typing before computing signatures; read the latest
        // committed snapshot at delivery rather than retaining an old one.
        taskWorkspace.taskChanges
            .reminderInvalidations()
            .sink { [weak self] _ in
                guard let self, !self.loadFailed else { return }
                self.updateReminderProvider()
                self.reminders.reconcile(self.taskWorkspace.tasksForLocalReminders)
            }.store(in: &subscriptions)
        taskWorkspace.listArchiveChanges.sink { [weak self] _ in
            guard let self, !self.loadFailed else { return }
            self.reminders.reconcile(self.taskWorkspace.tasksForLocalReminders)
            self.calendarNeedsSync = true
            if self.assistantStarted { self.refreshAssistantToday() }
            DispatchQueue.main.async { [weak self] in self?.flushThenSyncReminders() }
        }.store(in: &subscriptions)
        taskWorkspace.listSettingsChanges.sink { [weak self] _ in
            guard let self, !self.loadFailed else { return }
            self.reminders.reconcile(self.taskWorkspace.tasksForLocalReminders)
            self.calendarNeedsSync = true
            self.flushThenSyncReminders()
        }.store(in: &subscriptions)
        taskWorkspace.taskChanges.sink { [weak self] changes in
            guard let self, !self.loadFailed, !self.storageReplacementPending, !self.storageNeedsReload else { return }
            if changes.affectsReminders || changes.entries.contains(where: { !$0.changedFields.isDisjoint(with: [.priority, .parentID]) }) { self.calendarNeedsSync = true }
            self.observeNoteHistory(changes)
            self.persistence.schedule(changes: changes)
            let briefingFields: Set<TaskChangeSet.Field> = [
                .title, .kind, .list, .schedule, .priority, .status, .recurrence, .recurrenceRule,
                .occurrence, .deletedAt, .skippedAt, .convertedNoteID, .isAbandoned
            ]
            if self.assistantStarted && changes.entries.contains(where: {
                $0.operation != .update || !$0.changedFields.isDisjoint(with: briefingFields)
            }) { self.refreshAssistantToday() }
        }.store(in: &subscriptions)
        taskWorkspace.$selectedTaskID.compactMap { $0 }.sink { [weak self] id in
            self?.searchSession.recordTask(id)
        }.store(in: &subscriptions)
        notesWorkspace.$selectedID.compactMap { $0 }.sink { [weak self] id in
            self?.searchSession.recordNote(id)
        }.store(in: &subscriptions)
        // 倒计时记录也要重排提醒。上面那条只跟着任务走——倒计时改了不触发任务
        // revision，光靠那条订阅，新建一条带提醒的纪念日要等到下次动任务才排上。
        //
        // `receive(on:)` 这一拍**不能省**：`events` 是 `@Published`，它的发布发生在
        // **willSet** 里，sink 直接跑的话读 `store.events` 拿到的还是旧数组，
        // `reconcile` 会算出与上次相同的签名然后提前返回——新记录静默排不上。
        // 实测就是这样：新建一条春节后那次 reconcile 读到的是 `countdowns=3`，
        // 日志里 `changed=false`，而磁盘上已经是 4 条了。推迟到下一轮主队列，
        // 属性才真的写完。
        //
        // 注意任务那条订阅不受影响：它读的是 `allTasks`，不是它订阅的 `revision`。
        countdownStore.$events
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, !self.loadFailed else { return }
                self.reminders.reconcile(self.taskWorkspace.tasksForLocalReminders)
            }
            .store(in: &subscriptions)
        if !loadFailed {
            reminders.reconcile(taskWorkspace.tasksForLocalReminders)
            syncRemindersNow()
            if let snapshot {
                // Hydration runs before change listeners are installed. Persist
                // its stable references with the directory on the first load.
                // Migrated note rows already exist in the tasks table, so they
                // belong to the "before" side and must not be inserted again.
                let hydration = TaskChangeSet(before: snapshot.tasks + legacyNoteTasks,
                                              after: taskWorkspace.allTasks)
                if !hydration.entries.isEmpty || hydration.order != nil {
                    persistence.schedule(changes: hydration)
                }
                if snapshot.taskTags != taskWorkspace.taskTags || !hydration.entries.isEmpty {
                    flushMetadata()
                }
            } else if let initial = makePreviewSnapshot() {
                persistence.schedule(initial)
            }
            searchSession.knowledgeIndex = repository.knowledgeIndex
            persistence.prepareKnowledgeIndex { [weak searchSession] in searchSession?.indexReady() }
        }
        for name in [NSWorkspace.didWakeNotification] {
            NSWorkspace.shared.notificationCenter.publisher(for: name).sink { [weak self] _ in
                self?.refreshSystemIntegrations()
                self?.refreshAssistantBriefingAutomatically()
                self?.checkAIScheduledJobs()
            }.store(in: &subscriptions)
        }
        for name in [NSNotification.Name.NSSystemTimeZoneDidChange, .NSCalendarDayChanged, NSNotification.Name("NSSystemClockDidChangeNotification")] {
            NotificationCenter.default.publisher(for: name).sink { [weak self] _ in
                self?.refreshSystemIntegrations()
                self?.refreshAssistantBriefingAutomatically()
                self?.checkAIScheduledJobs()
            }.store(in: &subscriptions)
        }
        automation = NativeAutomationBridge(channel: AutomationChannel(workspaceDirectory: directory),
            service: NativeAutomationService(tasks: taskWorkspace, notes: notesWorkspace, directory: directory,
                meetings: meetingStore, memories: assistantMemories, scheduledJobs: aiScheduledJobs,
                knowledgeIndex: repository.knowledgeIndex,
                runScheduledJob: { [weak self] id in
                    guard let self else { throw AIBackendError.unavailable }
                    try self.runAIScheduledJob(id)
                }),
            canProcess: { [weak self] in
                guard let self else { return false }
                return !self.loadFailed && !self.storageNeedsReload && !self.storageReplacementPending
            }, flush: { [weak self] completion in
                guard let self else { completion(AutomationFailure(code: "unavailable", message: "App 已关闭。")); return }
                self.persistence.flush(completion: completion)
            }, onSuccess: { [weak self] request, data in self?.recordAIAction(request, data: data) })
        meetingStore.onFinalizedForFollowUp = { [weak self] meeting in self?.generateMeetingFollowUp(meeting) }
        if !loadFailed {
            // Acceptance and unit-test workspaces never publish real data to
            // the system widget's shared container.
            let isolated = directory.standardizedFileURL != NativePreviewRepository.directory.standardizedFileURL
                || !(Bundle.main.object(forInfoDictionaryKey: "WorkFollowAcceptanceStorageRoot") as? String ?? "").isEmpty
            let channel = isolated ? TaskWidgetChannel(directory: directory.appendingPathComponent("widgets"))
                : try? TaskWidgetChannel.shared()
            if let channel {
                taskWidget = TaskWidgetBridge(channel: channel, workspace: taskWorkspace, countdowns: countdownStore,
                    canProcess: { [weak self] in
                        guard let self else { return false }
                        return !self.loadFailed && !self.storageNeedsReload && !self.storageReplacementPending
                    }, flush: { [weak self] completion in
                        guard let self else { completion(TaskWidgetError.unavailable); return }
                        self.persistence.flush(completion: completion)
                    })
            }
        }
        configureCompanion(clock: clock, calendar: calendar)
    }

    /// 真正的事件入口：任务快照 diff、专注阶段、会议录制、AI 流式状态、
    /// Apple 同步、日切和夜间都只推给同一个场景导演。
    private func configureCompanion(clock: @escaping () -> Date, calendar: Calendar) {
        companion.overdueProvider = { [weak self] in
            guard let self else { return nil }
            let moment = clock()
            let candidates = self.taskWorkspace.allTasks.compactMap { task -> (Task, Date)? in
                guard !task.isNoteTask, !task.isClosed, !task.isConverted,
                      task.deletedAt == nil, task.skippedAt == nil else { return nil }
                guard ScheduleOverdue.isOverdue(schedule: task.schedule, now: moment, calendar: calendar),
                      let reference = ScheduleOverdue.reference(task.schedule) else { return nil }
                return (task, reference)
            }
            guard let (task, _) = candidates.min(by: { $0.1 < $1.1 }) else { return nil }
            return CompanionOverdueTask(
                id: task.id,
                title: task.title,
                delayText: ScheduleOverdue.durationText(schedule: task.schedule, now: moment, calendar: calendar)
            )
        }
        companion.onPostponeOverdue = { [weak self] id in
            guard let self, let task = self.taskWorkspace.task(for: id) else { return false }
            let target = CompanionOverduePlanner.tomorrow(for: task.schedule, now: clock(), calendar: calendar)
            return self.taskWorkspace.moveDueDate(id, to: target).taskID != nil
        }

        companion.updateTaskSnapshot(companionTaskStates())
        taskWorkspace.$revision
            .dropFirst()
            .sink { [weak self] _ in
                guard let self else { return }
                self.companion.updateTaskSnapshot(self.companionTaskStates())
            }
            .store(in: &subscriptions)

        companion.setFocusPhase(focusStore.phase)
        focusStore.$phase
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] phase in
                guard let self else { return }
                self.companion.setFocusPhase(phase)
                if phase == .idle, self.focusStore.completionContext != nil {
                    self.companion.handleFocusCompleted()
                }
            }
            .store(in: &subscriptions)

        meetingStore.$recordingID
            .removeDuplicates()
            .sink { [weak self] id in self?.companion.setMeetingActive(id != nil) }
            .store(in: &subscriptions)

        // AI 对话页和笔记右侧 AI 栏是两套会话，任意一边在生成都算“一起想”。
        Publishers.CombineLatest(aiChat.$isAnyRunning, NoteAIConversationStore.shared.$isAnyRunning)
            .map { $0 || $1 }
            .removeDuplicates()
            .sink { [weak self] running in self?.companion.setAIThinking(running) }
            .store(in: &subscriptions)

        Publishers.CombineLatest3(systemReminders.$syncing, systemReminders.$connecting,
                                  systemCalendar.$connecting)
            .map { $0.0 || $0.1 || $0.2 }
            .removeDuplicates()
            .sink { [weak self] active in self?.companion.setSyncActive(active) }
            .store(in: &subscriptions)

        Timer.publish(every: 1, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in self?.companion.tick() }
            .store(in: &subscriptions)

        NotificationCenter.default.publisher(for: .NSCalendarDayChanged)
            .sink { [weak self] _ in self?.companion.checkOverdue(force: true) }
            .store(in: &subscriptions)

        companion.setEnabled(companionEnabled)
    }

    private func companionTaskStates() -> [CompanionTaskState] {
        taskWorkspace.allTasks.map { task in
            CompanionTaskState(
                id: task.id,
                title: task.title,
                status: task.status,
                priority: task.priority,
                isNote: task.isNoteTask,
                isDeleted: task.deletedAt != nil,
                isConverted: task.isConverted,
                hasContent: !task.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    || !task.document.isEmpty
            )
        }
    }

    private func syncRemindersNow() {
        guard !loadFailed, !storageNeedsReload, !storageReplacementPending else { return }
        systemReminders.requestSync(tasks: taskWorkspace.tasksInActiveLists,
                                    activeLists: taskWorkspace.availableListNames,
                                    mutedLists: taskWorkspace.mutedListNames)
    }
    func retryRemindersSync() {
        flushThenSyncReminders()
    }
    private func updateReminderProvider() {
        reminders.setExternallyRemindedTasks(Set(taskWorkspace.tasksInActiveLists.filter {
            systemReminders.handlesAlerts(for: $0)
        }.map(\.id)))
    }
    private func flushThenSyncReminders() {
        guard !loadFailed, !storageNeedsReload, !storageReplacementPending else { return }
        persistence.flush { [weak self] error in if error == nil { self?.syncRemindersNow() } }
    }
    private func refreshSystemIntegrations() {
        guard !loadFailed, !storageNeedsReload, !storageReplacementPending else { return }
        reminders.reconcile(taskWorkspace.tasksForLocalReminders, force: true)
        systemCalendar.refreshAccess(); flushThenSyncReminders()
    }
    @discardableResult
    func openCalendarTask(_ reference: CalendarTaskReference) -> Bool {
        guard let occurrence = CalendarTaskReference.resolve(reference, tasks: taskWorkspace.allTasks, calendar: taskWorkspace.calendar) else { return false }
        openTask(occurrence.sourceTaskID)
        taskWorkspace.selectOccurrence(occurrence)
        NSApp.activate(ignoringOtherApps: true)
        NSApp.windows.first(where: { $0.identifier?.rawValue == "WorkFollowNativeMain" })?.makeKeyAndOrderFront(nil)
        return true
    }

    /// 从任务侧发起专注：跳到专注页并直接开始该任务的番茄；已有进行中会话
    /// 时只做跳转，不打断当前计时。
    func startFocus(for taskID: UUID) {
        guard let resolvedID = taskWorkspace.resolveTaskForAction(taskID) else { return }
        navigation.taskSelectionToPreserveOnNextNavigation = navigation.destination == .focus ? nil : resolvedID
        taskWorkspace.select(resolvedID)
        navigation.destination = .focus
        _ = focusStore.start(taskID: resolvedID)
    }

    /// Record, note and cross-module links open the same task editor context.
    func openTask(_ taskID: UUID) {
        guard let task = taskWorkspace.task(for: taskID) else { return }
        taskWorkspace.activeList = taskWorkspace.isListArchived(task.list.name) ? task.list.name : nil
        taskWorkspace.activeTag = nil
        taskWorkspace.activeFilterID = nil
        navigation.taskSelectionToPreserveOnNextNavigation = navigation.destination == .allTasks ? nil : taskID
        taskWorkspace.select(taskID)
        navigation.destination = .allTasks
    }

    /// Acceptance harness: `--wf-destination <rawValue>` opens that view directly
    /// so screenshots can be taken without UI automation.
    private func applyAcceptanceDestination() {
        let arguments = ProcessInfo.processInfo.arguments
        let argumentDestination = arguments.firstIndex(of: "--wf-destination").flatMap { index in
            arguments.indices.contains(index + 1) ? NativeDestination(rawValue: arguments[index + 1]) : nil
        }
        guard let destination = argumentDestination ?? NativeAcceptanceConfiguration.destination else { return }
        navigation.destination = destination
        // `--wf-select-first`：程序化选中一个任务，验收检查器时不需要点击。
        guard arguments.contains("--wf-select-first") || NativeAcceptanceConfiguration.selectsFirstTask else { return }
        let pool = taskWorkspace.allTasks.filter {
            !$0.isNoteTask && $0.deletedAt == nil && $0.skippedAt == nil
        }
        let pick = pool.first { $0.title.contains("编辑栏主控验收") }
            ?? pool.first { !$0.isClosed && !$0.title.isEmpty }
            ?? pool.first
        if let pick { taskWorkspace.select(pick.id) }
    }

    private func flushMetadata() {
        guard !loadFailed, !storageReplacementPending, !storageNeedsReload else { return }
        let metadata = NativeWorkspaceSnapshot(tasks: [], notes: [],
            taskLists: taskWorkspace.listNames, taskListMeta: taskWorkspace.listMetas,
            taskListFolders: taskWorkspace.listFolders, taskListSections: taskWorkspace.listSections,
            taskTags: taskWorkspace.taskTags,
            noteFolders: notesWorkspace.folders,
            noteFolderMetadata: notesWorkspace.folderMetadataForPersistence,
            notesMergedIntoTasks: true)
        persistence.schedule(metadata: metadata)
    }

    private func makePreviewSnapshot() -> NativeWorkspaceSnapshot? {
        guard !loadFailed else { return nil }
        return NativeWorkspaceSnapshot(tasks: taskWorkspace.allTasks,
                                       notes: [],
                                       taskLists: taskWorkspace.listNames,
                                       taskListMeta: taskWorkspace.listMetas,
                                       taskListFolders: taskWorkspace.listFolders,
                                       taskListSections: taskWorkspace.listSections,
                                       taskTags: taskWorkspace.taskTags,
                                       noteFolders: notesWorkspace.folders,
                                       noteFolderMetadata: notesWorkspace.folderMetadataForPersistence,
                                       notesMergedIntoTasks: true)
    }

    /// ⌘\ 显示或隐藏侧栏。
    func toggleSidebar() {
        sidebarVisible.toggle()
    }

    /// 完成提示音（对齐 Flutter FeedbackSoundPlayer）：系统 Tink 短音、0.4 音量，
    /// 新音替换旧音而非叠加；缺音时静默降级，不视为错误。
    private static func playFeedbackSound(_ sound: FeedbackSound) {
        guard sound == .completion, let tone = NSSound(named: NSSound.Name("Tink")) else { return }
        tone.stop()
        tone.volume = 0.4
        tone.play()
    }

    /// 保存失败后的手动重试（底栏红色提示旁边的「重试」）。
    ///
    /// 失败时 `PersistenceCoordinator.writePending` 会把快照留在内存里等下一次
    /// 写入，所以这里只要再 flush 一次就能补上；成功才清掉提示，失败继续留着
    /// （并把新的错误文案换上去，用户能看到是不是同一个原因）。
    func retryStorage() {
        guard !loadFailed, !storageNeedsReload, !storageReplacementPending else { return }
        flush { [weak self] error in
            guard let self else { return }
            if let error {
                self.storageError = "数据保存失败：\(error.localizedDescription)"
            } else {
                self.storageError = nil
            }
        }
    }

    func flush(closingApplication: Bool = false, completion: @escaping (Error?) -> Void) {
        _Concurrency.Task { @MainActor in
            var captureError: Error?
            do { try await TipTapCompactEditorRegistry.shared.flushAll() }
            catch { captureError = error }
            var closingEditors: [(TipTapNoteWebView, UUID)] = []
            for editor in tipTapNoteEditors {
                do {
                    if closingApplication, editor.permitsEditing, let id = editor.presentedNoteID {
                        try await editor.relinquishEditing(of: id)
                        closingEditors.append((editor, id))
                        await saveAutomaticNoteSnapshot(id)
                    } else {
                        try await editor.captureLatest()
                    }
                } catch TipTapNoteWebView.Failure.notOpen where closingApplication {
                    // The web editor no longer holds a live session for this note,
                    // so there are no unsaved web edits to capture before quitting.
                    continue
                } catch {
                    if captureError == nil { captureError = error }
                }
            }
            if closingApplication, captureError == nil {
                FloatingNoteWindowController.shared.discardUntouchedNotes(in: self)
            }
            flushStores { storageError in
                let error = captureError ?? storageError
                if error != nil {
                    for (editor, id) in closingEditors { editor.resumeEditing(of: id) }
                }
                completion(error)
            }
        }
    }

    private func flushStores(completion: @escaping (Error?) -> Void) {
        meetingStore.stopRecording()
        flushMetadata()
        persistence.flush { first in
            // Module stores flush on their own queues; aggregate the errors.
            let group = DispatchGroup()
            let box = ErrorBox()
            for store in self.moduleStores {
                group.enter()
                store.flush { error in
                    if let error { box.add(error) }
                    group.leave()
                }
            }
            group.notify(queue: .main) {
                completion(first ?? box.error)
            }
        }
    }

    /// Drain the old in-memory state before import/restore. After replacement,
    /// disable workspace autosave until restart so termination cannot overwrite it.
    func prepareStorageReplacement(completion: @escaping (Error?) -> Void) {
        assistantBriefing.stop()
        meetingFollowUps.stop()
        stopAIScheduler()
        flushMetadata()
        storageReplacementPending = true
        flush { error in
            if error == nil { for editor in self.tipTapNoteEditors { editor.suspendWrites(true) } }
            completion(error)
        }
    }

    func flushAssistantTaskChanges(_ completion: @escaping (Error?) -> Void) {
        persistence.flush(completion: completion)
    }

    func flushWorkspaceChanges() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            persistence.flush { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume() }
            }
        }
    }

    func finishStorageReplacement(succeeded: Bool) {
        storageReplacementPending = false
        storageNeedsReload = succeeded
        if !succeeded { for editor in tipTapNoteEditors { editor.suspendWrites(false) } }
        if succeeded {
            storageError = nil
        } else if let snapshot = makePreviewSnapshot() {
            persistence.schedule(snapshot)
        }
    }

    private final class ErrorBox: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Error?
        var error: Error? { lock.withLock { stored } }
        func add(_ error: Error) { lock.withLock { stored = stored ?? error } }
    }

    func newTask() {
        if navigation.destination.isNotes {
            navigation.destination = .notes
            notesWorkspace.create()
            return
        }
        if ![.today, .inbox].contains(navigation.destination) {
            navigation.destination = .today
        }
        taskWorkspace.select(nil)
        quickAddRequest += 1
    }

    /// 新建一篇笔记并直接在置顶浮窗里编辑；主页面列表选中项不变。
    @discardableResult
    func newFloatingNote(folder: String? = nil) -> UUID? {
        FloatingNoteWindowController.shared.openNewFloatingNote(folder: folder)
    }

    func navigate(to destination: NativeDestination) {
        if navigation.destination == destination {
            if destination == .allTasks {
                taskWorkspace.openFilter(nil)
                taskWorkspace.activeList = nil
                taskWorkspace.activeTag = nil
                taskWorkspace.select(nil)
            }
            return
        }
        // 切换页面即离开筛选器语境：否则从保存过滤器点去「已完成 / 已放弃」，
        // 目标页仍带着旧过滤条件，整页会空成 0 条。
        if taskWorkspace.activeFilterID != nil {
            taskWorkspace.openFilter(nil)
        }
        navigation.destination = destination
    }

    @discardableResult
    func convertTaskToNote(_ id: UUID) -> UUID? {
        guard let task = taskWorkspace.task(for: id), task.deletedAt == nil,
              task.skippedAt == nil, !task.isConverted else { return nil }
        return taskWorkspace.setKind(id, .note).taskID
    }

    @discardableResult
    func convertTasksToNotes(_ ids: Set<UUID>) -> [UUID] {
        taskWorkspace.setKinds(ids, .note)
    }

    /// Explicit archival into the independent note library. Normal task
    /// conversion uses the in-place kind command above.
    @discardableResult
    func moveTaskToNoteLibrary(_ id: UUID) -> UUID? {
        guard let task = taskWorkspace.task(for: id), !task.isConverted else { return nil }
        let children = taskWorkspace.allTasks
            .filter { $0.parentID == id && $0.deletedAt == nil && $0.skippedAt == nil }
            .sorted { $0.childOrder < $1.childOrder }
        guard (try? task.document.materialized()) != nil else { return nil }
        let noteID = notesWorkspace.createFromTask(task, children: children, clock: taskWorkspace.clock)
        guard let createdNote = notesWorkspace.notes.first(where: { $0.id == noteID }) else { return nil }
        let result = taskWorkspace.convertToNote(id, noteID: noteID, undoNote: { [weak notes = notesWorkspace] in
            MainActor.assumeIsolated { notes?.discardCreatedNoteForUndo(noteID) }
        }, redoNote: { [weak notes = notesWorkspace] in
            MainActor.assumeIsolated { notes?.restoreCreatedNoteForRedo(createdNote) }
        })
        guard result.taskID != nil else {
            notesWorkspace.discardCreatedNoteForUndo(noteID)
            return nil
        }
        navigation.destination = .notes
        notesWorkspace.selectedID = noteID
        return noteID
    }

    /// Prepare notes in task order, then save the entire conversion with one
    /// paired undo/redo operation. A selected child travels with its parent.
    @discardableResult
    func moveTasksToNoteLibrary(_ ids: Set<UUID>) -> [UUID] {
        let selected = taskWorkspace.allTasks.filter {
            ids.contains($0.id) && $0.deletedAt == nil && $0.skippedAt == nil && !$0.isConverted
        }
        let selectedIDs = Set(selected.map(\.id))
        let roots = selected.filter { task in
            task.parentID.map { !selectedIDs.contains($0) } ?? true
        }
        var created: [(taskID: UUID, note: Note)] = []
        for task in roots {
            guard (try? task.document.materialized()) != nil else { continue }
            let children = taskWorkspace.allTasks
                .filter { $0.parentID == task.id && $0.deletedAt == nil && $0.skippedAt == nil }
                .sorted { $0.childOrder < $1.childOrder }
            let noteID = notesWorkspace.createFromTask(task, children: children, clock: taskWorkspace.clock)
            if let note = notesWorkspace.notes.first(where: { $0.id == noteID }) {
                created.append((task.id, note))
            }
        }
        guard !created.isEmpty else { return [] }
        let noteIDs = Dictionary(uniqueKeysWithValues: created.map { ($0.taskID, $0.note.id) })
        let notes = created.map(\.note)
        let converted = taskWorkspace.convertToNotes(noteIDs, undoNotes: { [weak workspace = notesWorkspace] in
            MainActor.assumeIsolated {
                for note in notes.reversed() { workspace?.discardCreatedNoteForUndo(note.id) }
            }
        }, redoNotes: { [weak workspace = notesWorkspace] in
            MainActor.assumeIsolated {
                for note in notes { workspace?.restoreCreatedNoteForRedo(note) }
            }
        })
        guard converted.count == created.count else {
            for note in notes { notesWorkspace.discardCreatedNoteForUndo(note.id) }
            return []
        }
        navigation.destination = .notes
        notesWorkspace.selectedID = notes.last?.id
        return notes.map(\.id)
    }
}
