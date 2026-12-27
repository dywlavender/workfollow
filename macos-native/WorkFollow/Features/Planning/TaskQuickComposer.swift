import SwiftUI

/// 日历与四象限共用的小新建卡，逐项对齐 Flutter `widgets/task_add_surface.dart`
/// （`TaskAddSurface`）：宽 320、高 212 的三行卡——「日期 … 旗标」「正文」「清单 …
/// 更多」，两行之间各一条 1pt 分隔线，**没有确定/取消按钮**，回车即创建。
///
/// 它与任务列表的 `TaskComposer`（整张"新建任务"表单）不是一件事：原版里列表用
/// 快速输入行、这两页用这张小卡，本工程此前把两者合成了一个表单，这里按原版拆开。
///
/// 卡里只持有草稿；页面对"新任务落在哪一天、什么优先级"的决定通过
/// `fallbackSchedule` / `presetSchedule` / `presetPriority` 传进来——日历给的是被点
/// 那一天，四象限给的是象限默认值（对齐 `createTaskFromComposer` /
/// `createTaskInMatrixQuadrant`）。
struct TaskQuickComposer: View {
    struct Draft {
        let title: String
        let listName: String
        let schedule: TaskSchedule
        let priority: TaskPriority
        let tags: [String]
        let reminder: Date?
        let reminderOffsets: [Int]
        let frequency: TaskRepeat
        let recurrenceRule: RecurrenceRule?
    }

    @ObservedObject var workspace: TaskWorkspaceModel

    /// 用户没动日期时，页面替它决定的日程。
    let fallbackSchedule: TaskSchedule
    /// 打开时就带上的日程；nil 表示卡上显示「设置日期」。
    let presetSchedule: TaskSchedule?
    /// 打开时的优先级（四象限的象限默认值；日历为无）。
    let presetPriority: TaskPriority
    let selectsCreatedTask: Bool
    let onSubmitDraft: ((Draft) -> Void)?
    let requestClose: () -> Void

    @State private var title = ""
    @State private var listName = TaskList.inbox.name
    @State private var listQuery = ""
    @State private var tags: [String]
    @State private var schedule: TaskSchedule
    /// 用户是否对日期做过决定。原版用它区分"页面给的日期"和"用户清空了日期"：
    /// 两者都不能再被 fallback 覆盖。
    @State private var overridden: Bool
    @State private var priority: TaskPriority
    @State private var reminder: Date?
    /// 面板里的多级提醒（0 = 准时，负数 = 提前多少分钟）。
    @State private var reminderOffsets: [Int] = []
    @State private var frequency: TaskRepeat = .never
    @State private var recurrenceRule: RecurrenceRule?
    @State private var datePage: TaskDatePopoverV2.Page?
    @State private var submitted = false
    @FocusState private var titleFocused: Bool
    @Environment(\.workfollowBackgroundTheme) private var backgroundTheme
    @Environment(\.colorScheme) private var colorScheme

    init(workspace: TaskWorkspaceModel,
         fallbackSchedule: TaskSchedule,
         presetSchedule: TaskSchedule?,
         presetPriority: TaskPriority,
         presetList: TaskList? = nil,
         presetTags: [String] = [],
         initialTitle: String = "",
         selectsCreatedTask: Bool = true,
         onSubmitDraft: ((Draft) -> Void)? = nil,
         requestClose: @escaping () -> Void) {
        self.workspace = workspace
        self.fallbackSchedule = fallbackSchedule
        self.presetSchedule = presetSchedule
        self.presetPriority = presetPriority
        self.selectsCreatedTask = selectsCreatedTask
        self.onSubmitDraft = onSubmitDraft
        self.requestClose = requestClose
        _title = State(initialValue: initialTitle)
        _schedule = State(initialValue: presetSchedule ?? TaskSchedule())
        _overridden = State(initialValue: presetSchedule?.dueAt != nil)
        _priority = State(initialValue: presetPriority)
        _listName = State(initialValue: presetList?.name ?? TaskList.inbox.name)
        _tags = State(initialValue: presetTags)
    }

    var body: some View {
        VStack(spacing: 0) {
            scheduleRow
            divider
            titleField
            divider
            listRow
        }
        .background {
            WFGlassSurface(shape: Rectangle(),
                           fallback: backgroundTheme.popupFillOrFallback(WFColors.overlay, for: colorScheme))
        }
        .background {
            QuickComposerKeyBridge(title: title, titleFocused: titleFocused,
                                   onSubmit: submit, restoreFocus: { titleFocused = true })
        }
        .schedulePopover(isPresented: datePopoverBinding) {
            if let page = datePage {
                TaskDatePopoverV2(task: draftTask, workspace: workspace, initialPage: page,
                                  draftCommit: applyPlan) {
                    datePage = nil
                }
                .environment(\.calendar, workspace.calendar)
                .environment(\.timeZone, workspace.calendar.timeZone)
            }
        }
        .onChange(of: datePage) { oldValue, newValue in
            if oldValue != nil && newValue == nil {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { titleFocused = true }
            }
        }
        .onAppear {
            DispatchQueue.main.async { titleFocused = true }
        }
    }

    // MARK: 三行

    /// 第一行：日期胶囊（左）与优先级旗标（右），高 42、左右内边距 12。
    private var scheduleRow: some View {
        HStack(spacing: 0) {
            Button {
                datePage = .main
            } label: {
                HStack(spacing: WFSpace.sm) {
                    // 图标与文字同色走三态：无日期灰、有日期蓝、过期红（滴答实测）。
                    Image(systemName: "calendar")
                        .font(.system(size: 14))
                        .foregroundStyle(QuickAddBarStyle.cardDateColor(
                            hasDate: schedule.dueAt != nil, overdue: scheduleOverdue))
                    Text(scheduleLabel)
                        .font(WFType.body)
                        .lineLimit(1)
                        .foregroundStyle(QuickAddBarStyle.cardDateColor(
                            hasDate: schedule.dueAt != nil, overdue: scheduleOverdue))
                }
                .padding(.horizontal, WFSpace.xs)
                .padding(.vertical, WFSpace.inline)
                .contentShape(Rectangle())
                .popupMenuRowBackground()
            }
            .buttonStyle(.plain)
            .help("设置日期")
            .scheduleTrigger()
            .accessibilityLabel("设置日期：\(scheduleLabel)")

            Spacer(minLength: 0)

            BusinessMenu(width: PopupMetrics.taskPriorityMenuWidth, title: "优先级") {
                priorityItems
            } label: {
                // 与任务右键菜单同一条规则：有优先级就用实心旗，无优先级才留描边。
                Image(systemName: priority == .none ? "flag" : "flag.fill")
                    .font(.system(size: 14))
                    .foregroundStyle(priorityColor)
                    .frame(width: WFCalendarMetrics.chipHeight, height: WFCalendarMetrics.chipHeight)
                    .contentShape(Rectangle())
                    .popupMenuRowBackground()
            }
            .fixedSize()
            .hoverTip("设置优先级")
            .accessibilityLabel("优先级：\(Self.priorityTitle(priority))")
        }
        .padding(.horizontal, WFSpace.md)
        .frame(height: WFPlanningOverlayMetrics.composerRowHeight)
    }

    /// 第二行：标题输入，高 126。支持多行自动换行与滚动（笔记划选多行转待办时完整展示），
    /// 回车仍由 `QuickComposerKeyBridge` 立即提交。占位符与图标走待办框唯一真源
    /// `QuickAddBarStyle`（日历 / 四象限 / 桌面小组件 / 笔记划词共用这张卡）。
    private var titleField: some View {
        ScrollView {
            TextField("", text: $title, prompt: Text("准备做什么？")
                .foregroundStyle(QuickAddBarStyle.cardPlaceholderColor), axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(size: QuickAddBarStyle.cardInputSize))
                .foregroundStyle(WFColors.overlayText)
                .focused($titleFocused)
                .onSubmit(submit)
                .accessibilityLabel("任务标题")
                .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .compactScrollbars()
        .padding(.horizontal, WFSpace.lg)
        .padding(.vertical, WFSpace.relaxed)
        .frame(height: WFPlanningOverlayMetrics.composerBodyHeight, alignment: .topLeading)
    }

    /// 第三行：清单胶囊（左）与更多（右），高 42、左右内边距 10。
    private var listRow: some View {
        HStack(spacing: 0) {
            BusinessMenu(widthRange: (workspace.availableListNames.count > 10 ? 188 : 160)...280, title: "清单",
                         search: workspace.availableListNames.count > 10 ? $listQuery : nil) {
                ForEach(workspace.availableListNames.filter { listQuery.isEmpty || $0.localizedStandardContains(listQuery) }, id: \.self) { name in
                    BusinessMenuOption(name, selected: name == listName, symbol: "tray") { listName = name; titleFocused = true }
                        .help(name)
                }
            } label: {
                HStack(spacing: WFSpace.sm) {
                    Image(systemName: "tray")
                        .font(.system(size: 13))
                        .foregroundStyle(QuickAddBarStyle.iconColor)
                    Text(listName)
                        .lineLimit(1).truncationMode(.middle)
                        .frame(maxWidth: 160, alignment: .leading)
                        .font(.system(size: QuickAddBarStyle.cardValueSize,
                                      weight: QuickAddBarStyle.cardValueWeight))
                        .foregroundStyle(WFColors.overlayText)
                }
                .padding(.horizontal, WFSpace.xs)
                .padding(.vertical, WFSpace.inline)
                .contentShape(Rectangle())
                .popupMenuRowBackground()
            }
            .fixedSize()
            .hoverTip("移动到清单", placement: .above)
            .accessibilityLabel("清单：\(listName)")

            Spacer(minLength: 0)

            // 原版的「更多属性」只有提醒与重复两项，都是接着打开同一个日程面板的
            // 对应页（`_openMore` → `_pickReminder` / `_pickRepeat`）。
            // 只有提醒与重复两项，实测内容 76pt：给 224 会空出一大半。
            BusinessMenu(width: PopupMetrics.menuWidthTight, title: "更多属性") {
                Button("提醒") { datePage = .reminder }
                Button("重复") { datePage = .recurrence }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 14))
                    .foregroundStyle(QuickAddBarStyle.iconColor)
                    .frame(width: WFCalendarMetrics.chipHeight, height: WFCalendarMetrics.chipHeight)
                    .contentShape(Rectangle())
                    .popupMenuRowBackground()
            }
            .fixedSize()
            .hoverTip("更多属性")
            .accessibilityLabel("更多属性")
        }
        .padding(.horizontal, WFSpace.cardInset)
        .frame(height: WFPlanningOverlayMetrics.composerRowHeight)
    }

    private var divider: some View {
        Rectangle()
            .fill(WFColors.border)
            .frame(height: WFMetrics.divider)
    }

    @ViewBuilder
    private var priorityItems: some View {
        ForEach(TaskPriority.menuOrder, id: \.self) { value in
            // 与任务详情里的优先级菜单完全一致：非「无优先级」都用实心旗，不染色、不带勾选。
            BusinessMenuOption(Self.priorityTitle(value), selected: value == priority,
                               symbol: value == .none ? "flag" : "flag.fill",
                               color: value.menuColor,
                               tintsWhenSelected: false,
                               showsCheckmark: false) {
                priority = value; titleFocused = true
            }
        }
    }

    // MARK: 草稿与提交

    /// 面板要在一个真实 `Task` 上工作（它按任务算重复与提醒），新建卡还没有任务，
    /// 所以照原版 `_scheduleTask()` 的做法现拼一个只用于展示的草稿任务。
    private var draftTask: Task {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let now = workspace.clock()
        return Task(id: Self.draftTaskID,
                    title: trimmed.isEmpty ? "准备做什么?" : trimmed,
                    tags: tags,
                    recurrenceRule: recurrenceRule,
                    reminderAt: reminder,
                    reminderOffsets: reminderOffsets.isEmpty ? nil : reminderOffsets,
                    list: TaskList(name: listName),
                    priority: priority,
                    schedule: overridden ? schedule : fallbackSchedule,
                    parentID: nil,
                    childOrder: 0,
                    createdAt: now,
                    updatedAt: now)
    }

    private static let draftTaskID = UUID(uuidString: "00000000-0000-0000-0000-00000000ADD1")!

    /// 过期判定与列表日期徽标同口径：时间段以结束为准，进行中不算逾期。
    private var scheduleOverdue: Bool {
        ScheduleOverdue.isOverdue(schedule: schedule, now: workspace.clock(), calendar: workspace.calendar)
    }

    private var scheduleLabel: String {
        guard overridden, let due = schedule.dueAt else { return "设置日期" }
        let start = TaskDateLabel.text(due, hasTime: schedule.hasTime, now: workspace.clock(), calendar: workspace.calendar)
        guard let end = schedule.dueEndAt else { return start }
        let endText = workspace.calendar.isDate(due, inSameDayAs: end) && schedule.hasTime
            ? calendarClock(end, hasTime: true, calendar: workspace.calendar) ?? ""
            : TaskDateLabel.text(end, hasTime: schedule.hasTime, now: workspace.clock(), calendar: workspace.calendar)
        return start + "–" + endText
    }

    /// 面板确定后把计划带回草稿：日程、提醒（单点 + 多级偏移）、重复一并保留，
    /// 提交时原样写进任务。
    private func applyPlan(_ plan: TaskDateDraftModel.CommitPlan) {
        schedule = plan.schedule
        overridden = true
        reminder = plan.reminder
        reminderOffsets = plan.reminderOffsets
        frequency = plan.frequency
        recurrenceRule = plan.recurrenceRule
    }

    private var datePopoverBinding: Binding<Bool> {
        Binding(get: { datePage != nil }, set: { if !$0 { datePage = nil } })
    }

    /// 回车提交：标题为空不创建（同原版 `_submit`）。
    private func submit() {
        guard !submitted else { return }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        submitted = true
        let resolvedSchedule = overridden ? schedule : fallbackSchedule
        if let onSubmitDraft {
            onSubmitDraft(Draft(title: trimmed, listName: listName, schedule: resolvedSchedule,
                                priority: priority, tags: tags, reminder: reminder,
                                reminderOffsets: reminderOffsets, frequency: frequency,
                                recurrenceRule: recurrenceRule))
            requestClose()
            return
        }
        let result = workspace.createDraft(title: trimmed,
                              list: listName,
                              schedule: resolvedSchedule,
                              priority: priority,
                              tags: tags,
                              reminder: reminder,
                              reminderOffsets: reminderOffsets.isEmpty ? nil : reminderOffsets,
                              repeatFrequency: frequency,
                              recurrenceRule: recurrenceRule,
                              selectCreatedTask: selectsCreatedTask)
        if result.taskID != nil { requestClose() }
    }

    /// 与任务列表 / 详情 / 右键菜单共用同一份配色。
    private var priorityColor: Color { priority.menuColor }

    static func priorityTitle(_ value: TaskPriority) -> String {
        switch value {
        case .none: "无优先级"
        case .low: "低优先级"
        case .medium: "中优先级"
        case .high: "高优先级"
        }
    }
}

/// AppKit 级焦点与回车桥接：子面板（日期/优先级/清单菜单）关闭把 key 还给
/// 新建卡窗口时自动把焦点拉回标题输入框；即使光标不在输入框，只要当前没有
/// 展开子面板且非输入法组合态，按回车也能直接提交创建。
private struct QuickComposerKeyBridge: NSViewRepresentable {
    let title: String
    let titleFocused: Bool
    let onSubmit: () -> Void
    let restoreFocus: () -> Void

    @MainActor
    final class Coordinator {
        var onSubmit: () -> Void
        var restoreFocus: () -> Void
        weak var anchorView: NSView?
        private var eventMonitor: Any?
        private var keyWindowObserver: NSObjectProtocol?
        private var editingObserver: NSObjectProtocol?
        private var protectedTitle: String?
        var titleFocused = false {
            didSet {
                if titleFocused && !oldValue { scheduleInitialCaret() }
            }
        }

        init(initialTitle: String, onSubmit: @escaping () -> Void, restoreFocus: @escaping () -> Void) {
            protectedTitle = initialTitle.isEmpty ? nil : initialTitle
            self.onSubmit = onSubmit
            self.restoreFocus = restoreFocus
        }

        func attach(to view: NSView) {
            anchorView = view
            eventMonitor = NSEvent.addLocalMonitorForEvents(
                matching: [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]
            ) { [weak self] event in
                MainActor.assumeIsolated {
                    guard let self else { return event }
                    return self.handleEvent(event)
                }
            }
            keyWindowObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main
            ) { [weak self] notification in
                MainActor.assumeIsolated {
                    guard let self, let window = self.anchorView?.window,
                          notification.object as? NSWindow === window else { return }
                    self.focusTextFieldIfNeeded(in: window)
                }
            }
            guard protectedTitle != nil else { return }
            editingObserver = NotificationCenter.default.addObserver(
                forName: NSText.didBeginEditingNotification, object: nil, queue: .main
            ) { [weak self] notification in
                MainActor.assumeIsolated {
                    guard let self, let window = self.anchorView?.window,
                          let editor = notification.object as? NSTextView, editor.window === window,
                          window.firstResponder === editor else { return }
                    self.scheduleInitialCaret()
                }
            }
        }

        func detach() {
            endInitialCaretProtection()
            if let eventMonitor { NSEvent.removeMonitor(eventMonitor) }
            eventMonitor = nil
            if let keyWindowObserver { NotificationCenter.default.removeObserver(keyWindowObserver) }
            keyWindowObserver = nil
            anchorView = nil
        }

        private func endInitialCaretProtection() {
            protectedTitle = nil
            if let editingObserver { NotificationCenter.default.removeObserver(editingObserver) }
            editingObserver = nil
        }

        private func focusTextFieldIfNeeded(in window: NSWindow) {
            guard !hasVisibleChildPopup(window) else { return }
            if !window.isKeyWindow { window.makeKey() }
            if let responder = window.firstResponder as? NSTextView,
               responder.delegate is NSTextField || responder.isEditable {
                scheduleInitialCaret()
                return
            }
            if let root = window.contentView, let field = Self.firstEditableField(in: root) {
                window.makeFirstResponder(field)
            }
            restoreFocus()
            scheduleInitialCaret()
        }

        // SwiftUI 同步焦点时可能在 AppKit 之后再次全选。首次交互前允许重定位，
        // 队列里的回调也要重新检查，不能覆盖用户刚刚做出的选择。
        private func scheduleInitialCaret() {
            guard protectedTitle != nil else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, let title = self.protectedTitle, self.titleFocused,
                      let window = self.anchorView?.window, window.isKeyWindow, window.isVisible,
                      !self.hasVisibleChildPopup(window),
                      let editor = window.firstResponder as? NSTextView, editor.isEditable,
                      !editor.hasMarkedText(), editor.string == title else { return }
                let caret = NSRange(location: title.utf16.count, length: 0)
                guard editor.selectedRange() != caret else { return }
                editor.setSelectedRange(caret)
                editor.scrollRangeToVisible(caret)
            }
        }

        func handleEvent(_ event: NSEvent) -> NSEvent? {
            guard let window = anchorView?.window else { return event }
            let matchesComposer = event.window === window || (window.isKeyWindow && event.window == nil)
            if matchesComposer, protectedTitle != nil { endInitialCaretProtection() }
            guard event.type == .keyDown else { return event }
            guard event.keyCode == 36 || event.keyCode == 76 else { return event }
            let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
            guard modifiers.isEmpty else { return event }
            guard window.isVisible,
                  window.alphaValue > 0.01,
                  !hasVisibleChildPopup(window) else { return event }
            let matchesParent = window.parent != nil && event.window === window.parent
            guard matchesComposer || matchesParent else { return event }
            if matchesComposer,
               let client = window.firstResponder as? NSTextInputClient,
               client.hasMarkedText() {
                return event
            }
            onSubmit()
            return nil
        }

        private func hasVisibleChildPopup(_ window: NSWindow) -> Bool {
            (window.childWindows ?? []).contains { child in
                child.isVisible && child.alphaValue > 0.01 && !(child is HoverTipPanel)
            }
        }

        private static func firstEditableField(in view: NSView) -> NSTextField? {
            if let field = view as? NSTextField, field.isEditable, field.isEnabled { return field }
            for child in view.subviews {
                if let match = firstEditableField(in: child) { return match }
            }
            return nil
        }
    }

    final class KeyBridgeView: NSView {
        var onKeyEvent: ((NSEvent) -> Bool)?
        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            if onKeyEvent?(event) == true { return true }
            return super.performKeyEquivalent(with: event)
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(initialTitle: title, onSubmit: onSubmit, restoreFocus: restoreFocus)
    }

    func makeNSView(context: Context) -> KeyBridgeView {
        let view = KeyBridgeView(frame: .zero)
        view.onKeyEvent = { [weak coordinator = context.coordinator] event in
            MainActor.assumeIsolated {
                coordinator?.handleEvent(event) == nil
            }
        }
        context.coordinator.attach(to: view)
        return view
    }

    func updateNSView(_ nsView: KeyBridgeView, context: Context) {
        context.coordinator.onSubmit = onSubmit
        context.coordinator.restoreFocus = restoreFocus
        context.coordinator.titleFocused = titleFocused
    }

    static func dismantleNSView(_ nsView: KeyBridgeView, coordinator: Coordinator) {
        nsView.onKeyEvent = nil
        coordinator.detach()
    }
}
