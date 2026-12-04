import AppKit
import SwiftUI

enum NoteAIPaneMetrics {
    static let defaultWidth: CGFloat = 360
    static let minimumWidth: CGFloat = 280
    static let maximumWidth: CGFloat = 440
    static let editorMinimumWidth: CGFloat = 480
    static let compactEditorMinimumWidth: CGFloat = 320
    static let draftEditorSize = CGSize(width: 400, height: 356)
}

/// 笔记编辑栏右侧的 AI 对话栏。动作与消息都在这里完成，不再为「整理/润色/提取」
/// 各开一个 sheet；任务候选行复用任务行的勾选框、标题、日期与原文预览。
struct NoteAIPaneView: View {
    @ObservedObject var model: NoteAIConversationModel
    @ObservedObject var tasks: TaskWorkspaceModel
    let noteID: UUID
    let noteTitle: String
    let noteContentIsEmpty: Bool
    let canReplaceBody: Bool
    var sourceModeActive = false
    @Binding var destination: String
    @Binding var sectionID: String?
    let makeContext: () async -> NoteAIContext?
    let onReplaceBody: (NoteAIContext, String) async -> Bool
    let onEditDraft: (UUID, UUID, CGRect) -> Void
    let onRevealTasks: ([UUID]) -> Void
    let onOpenNote: (UUID) -> Void
    let onClose: () -> Void

    @EnvironmentObject private var environment: AppEnvironment
    @Environment(\.workfollowPageCanvasActive) private var pageCanvasActive
    @State private var selectionAdoptError: String?
    @State private var preparing = false
    @State private var adoptingSelection = false

    fileprivate static let sourceModeHint = "返回笔记编辑后可发送消息或写回结果。"

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if sourceModeActive {
                Text(Self.sourceModeHint)
                    .font(WFType.caption)
                    .foregroundStyle(WFColors.secondaryText)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16).padding(.vertical, 8)
                    .workflowActionAnchor("note.ai.sourceModeHint")
                Divider()
            }
            if let historyModel = model.viewingHistory {
                // 只读回看归档会话：不显示输入区，随时回到当前会话。
                VStack(spacing: 0) {
                    HStack(spacing: 10) {
                        Image(systemName: "clock.arrow.circlepath").font(.system(size: 11))
                        Text("正在查看历史会话").font(WFType.supporting)
                        Spacer()
                        Button("回到当前会话") { model.backToCurrent(); selectionAdoptError = nil }
                            .buttonStyle(.plain).foregroundStyle(WFColors.accent).font(WFType.supporting)
                    }.padding(.horizontal, 16).padding(.vertical, 8)
                    Divider()
                    AIConversationView(model: historyModel, generate: generate,
                        compact: true, identifierPrefix: "note.ai.history",
                        submissionDisabled: sourceModeActive, readOnly: true)
                        .id(historyModel.record.id)
                        .environment(\.openURL, OpenURLAction { url in
                            environment.openResourceLink(url) ? .handled : .systemAction
                        })
                }
            } else {
                VStack(spacing: 0) {
                    AIConversationView(model: model.conversation, generate: generate,
                        undoAction: { environment.undoAIAction($0) },
                        canUndoAction: { environment.taskWorkspace.automationUndoID == $0.undoID },
                        compact: true, identifierPrefix: "note.ai",
                        leadingContent: AnyView(VStack(alignment: .leading, spacing: 14) { greeting; actionCards }),
                        artifactContent: { message in AnyView(resultCards(message)) },
                        submit: sendMessage, submissionDisabled: sourceModeActive)
                        .id(model.conversation.record.id)
                        .environment(\.openURL, OpenURLAction { url in
                            environment.openResourceLink(url) ? .handled : .systemAction
                        })
                    if let selectionAdoptError, !sourceModeActive {
                        Text(selectionAdoptError)
                            .font(WFType.caption)
                            .foregroundStyle(WFColors.danger)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 16).padding(.bottom, 8)
                    }
                    if let lastWrite = model.lastWrite {
                        // 回执一等公民化：写入过什么、能不能撤，摆在明面上。
                        HStack(spacing: 12) {
                            Image(systemName: "checkmark.circle").font(.system(size: 10))
                            Text("已\(lastWrite.kind)到原文").font(WFType.caption).foregroundStyle(WFColors.secondaryText)
                            Button("撤销本次写入") { undoLastWrite() }
                                .buttonStyle(.plain).font(WFType.caption).foregroundStyle(WFColors.accent)
                                .disabled(sourceModeActive)
                            Spacer()
                            Button { model.dismissLastWrite() } label: {
                                Image(systemName: "xmark").font(.system(size: 9, weight: .semibold))
                            }.buttonStyle(.plain).foregroundStyle(WFColors.secondaryText)
                                .accessibilityLabel("忽略")
                        }.padding(.horizontal, 16).padding(.bottom, 8)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // 它是笔记页的一栏，不是浮层：整窗画布生效时让出灰底，
        // 编辑区和 AI 栏才会落在同一层连续底色上。
        .background(pageCanvasActive ? Color.clear : WFColors.panelFill)
        .hidesSystemFocusEffect()
        .accessibilityElement(children: .contain)
        .accessibilityLabel("AI 助手")
        .workflowActionAnchor("note.ai.pane")
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "sparkles")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(WFColors.accent)
            VStack(alignment: .leading, spacing: 1) {
                Text("AI 助手").font(WFType.controlLabelStrong)
                Text("基于当前笔记「\(noteTitle)」")
                    .font(WFType.taskMeta)
                    .foregroundStyle(WFColors.secondaryText)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            // 历史会话：点开归档列表，只读回看，随时回到当前会话。
            Menu {
                ForEach(model.history) { record in
                    Button { model.viewHistory(record.id); selectionAdoptError = nil } label: {
                        Text(Self.historyTitle(record))
                    }
                }
            } label: {
                Image(systemName: "clock.arrow.circlepath").frame(width: 24, height: 24)
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden)
            .fixedSize()
            .buttonStyle(.plain)
            .hoverTip("历史会话")
            .disabled(model.history.isEmpty || model.viewingHistory != nil)
            .opacity(model.history.isEmpty ? 0.35 : 1)
            .accessibilityLabel("历史会话")
            .workflowActionAnchor("note.ai.history")
            // 清空当前会话记录并新开一个 session：旧会话归档进历史，不销毁。
            Button { model.startNewSession(); selectionAdoptError = nil } label: {
                Image(systemName: "plus").frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .hoverTip("新会话（当前会话归档进历史）")
            .disabled(model.isRunning)
            .opacity(model.isRunning ? 0.35 : 1)
            Button {
                model.clearSelectionTargets()
                selectionAdoptError = nil
                onClose()
            } label: {
                Image(systemName: "xmark").frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .hoverTip("关闭 AI 助手")
        }
        .padding(.horizontal, 16)
        // 与编辑栏顶栏同高，两栏的分割线才能连成一条。
        .frame(height: 44)
    }

    /// 历史菜单条目：归档时间 + 首条提问的一行预览。
    private static func historyTitle(_ record: AIConversationRecord) -> String {
        let question = record.messages.first(where: { $0.role == .user })?.text ?? ""
        let preview = question.split(separator: "\n").first.map(String.init) ?? ""
        let trimmed = preview.isEmpty ? "（无文字）" : (preview.count > 18 ? String(preview.prefix(18)) + "…" : preview)
        return record.updatedAt.formatted(date: .abbreviated, time: .shortened) + " · " + trimmed
    }

    private var greeting: some View {
        HStack(alignment: .top, spacing: 8) {
            ZStack {
                Circle().fill(WFColors.selection)
                Image(systemName: "sparkles")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(WFColors.accent)
            }
            .frame(width: 24, height: 24)
            Text("可以直接与我交流，也可以一键整理、润色或提取待办。")
                .font(WFType.supporting)
                .foregroundStyle(WFColors.text)
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var actionCards: some View {
        VStack(spacing: 6) {
            ForEach(NoteAIAction.allCases) { action in
                Button { start(action) } label: {
                    HStack(spacing: 10) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 7).fill(WFColors.secondarySurface)
                            Image(systemName: action.symbol)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(WFColors.secondaryText)
                        }
                        .frame(width: 24, height: 24)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(action.title).font(WFType.listBody)
                                .foregroundStyle(WFColors.text)
                            Text(action.subtitle).font(WFType.taskMeta)
                                .foregroundStyle(WFColors.secondaryText)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 10)
                    .frame(height: 48)
                    .background(WFColors.content,
                                in: RoundedRectangle(cornerRadius: 10))
                    .overlay {
                        RoundedRectangle(cornerRadius: 10)
                            .stroke(WFColors.overlayBorder, lineWidth: 1)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!isAllowed(action) || model.isRunning || model.attachments.isImporting || preparing)
                .opacity(isAllowed(action) ? 1 : 0.45)
                .hoverTip(isAllowed(action) ? action.title : disabledTip(action))
                .workflowActionAnchor(action.workflowAnchor)
            }
        }
    }

    private func isAllowed(_ action: NoteAIAction) -> Bool {
        guard !sourceModeActive else { return false }
        if !model.attachments.items.isEmpty { return true }
        return switch action {
        case .extract: !noteContentIsEmpty || !noteTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .organize, .polish: !noteContentIsEmpty
        }
    }

    private func disabledTip(_ action: NoteAIAction) -> String {
        if sourceModeActive { return Self.sourceModeHint }
        return action == .extract ? "笔记还没有内容" : "笔记还没有正文"
    }

    @ViewBuilder
    private func resultCards(_ message: AIConversationMessage) -> some View {
        if model.viewingHistory != nil {
            // 历史会话只读回看：产物按通用结果视图展示，不再接回写动作。
            AIConversationArtifactsView(artifacts: message.artifacts ?? [])
        } else if model.results(for: message).isEmpty {
            // 选区会话的文稿不是「整篇笔记改写」：不投影成可替换正文的结果卡，
            // 只展示可采用的正文。替换/插入/复制紧跟在本条结果下方——多轮润色
            // 会有多组动作，各自回写各自的选区快照，互不覆盖。
            if model.isSelectionResult(message) {
                VStack(alignment: .leading, spacing: 8) {
                    AIConversationArtifactsView(artifacts: message.artifacts ?? [])
                    if let artifact = (message.artifacts ?? []).last(where: { $0.kind == .writing && !$0.content.isEmpty }),
                       model.selectionTarget(for: message) != nil {
                        HStack(spacing: 18) {
                            Button("替换") { adoptSelection(message, artifact.content, inserting: false) }
                                .disabled(sourceModeActive)
                                .accessibilityIdentifier("ai.selection.replace").workflowActionAnchor("ai.selection.replace")
                            Button("插入") { adoptSelection(message, artifact.content, inserting: true) }
                                .disabled(sourceModeActive)
                                .accessibilityIdentifier("ai.selection.insert").workflowActionAnchor("ai.selection.insert")
                            Button("复制") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(artifact.content, forType: .string)
                            }
                            Spacer()
                        }.buttonStyle(.plain).foregroundStyle(WFColors.accent)
                            .disabled(model.isRunning || adoptingSelection)
                    }
                }
            }
        } else {
            ForEach(model.results(for: message)) { exchange in
                if let session = exchange.taskSession {
                    NoteAITaskExchangeView(exchange: exchange, session: session,
                        destination: $destination, sectionID: $sectionID, tasks: tasks,
                        onEditDraft: { draftID, rect in onEditDraft(exchange.id, draftID, rect) },
                        onReveal: onRevealTasks, retryDisabled: sourceModeActive,
                        onRetry: { model.retry(messageID: message.id, using: generate) })
                } else if let session = exchange.rewriteSession {
                    NoteAIRewriteExchangeView(exchange: exchange, session: session,
                        canReplaceBody: canReplaceBody, sourceModeActive: sourceModeActive,
                        onReplaceBody: onReplaceBody, onOpenNote: onOpenNote,
                        onRetry: { model.retry(messageID: message.id, using: generate) })
                }
            }
        }
    }

    /// 回写某条选区结果：用该条结果自己的选区快照重建选区，成功后消费掉
    /// 快照、动作行随之收起，并给出「撤销本次写入」入口；原文已变或已切
    /// 笔记时明确报错，快照保留。
    private func adoptSelection(_ message: AIConversationMessage, _ text: String, inserting: Bool) {
        guard !sourceModeActive, !adoptingSelection else { return }
        adoptingSelection = true
        _Concurrency.Task { @MainActor in
            defer { adoptingSelection = false }
            guard let target = model.selectionTarget(for: message) else {
                selectionAdoptError = "这条结果的原文快照已失效，请重新选中文字后生成。"
                return
            }
            if await target.applyAsync(text, inserting: inserting) {
                model.consumeSelectionTarget(for: message)
                model.noteLastWrite(target: target, kind: inserting ? "插入" : "替换")
                selectionAdoptError = nil
            } else {
                selectionAdoptError = "原文已改变或已切换笔记，请重新选择文字后生成。"
            }
        }
    }

    /// 撤销最近一次写入：写入之后原文又有改动时引导用户手动 ⌘Z。
    private func undoLastWrite() {
        guard !sourceModeActive else { return }
        _Concurrency.Task { @MainActor in
            if await model.undoLastWriteAsync() {
                selectionAdoptError = nil
            } else {
                selectionAdoptError = "写入之后原文又有改动，请在编辑器里按 ⌘Z 撤销。"
            }
        }
    }

    private func start(_ action: NoteAIAction) {
        guard !model.isRunning, isAllowed(action) else { return }
        prepareContext { model.ask(action, context: $0, using: generate) }
    }

    private func sendMessage() {
        guard model.canSend else { return }
        prepareContext { model.send(context: $0, using: generate) }
    }

    private func prepareContext(_ submit: @escaping (NoteAIContext) -> Void) {
        guard !sourceModeActive, !preparing else { return }
        preparing = true
        _Concurrency.Task { @MainActor in
            defer { preparing = false }
            guard let context = await makeContext() else {
                selectionAdoptError = "笔记正在载入或编辑，请稍后再发送。"
                return
            }
            selectionAdoptError = nil
            submit(context)
        }
    }

    private var generate: AIConversationModel.Generate {
        environment.conversationClient().generator(for: model.conversation)
    }

}

// MARK: - 提取待办结果

private struct NoteAITaskExchangeView: View {
    @ObservedObject var exchange: NoteAIExchange
    @ObservedObject var session: AITaskDraftSession
    @Binding var destination: String
    @Binding var sectionID: String?
    @ObservedObject var tasks: TaskWorkspaceModel
    let onEditDraft: (UUID, CGRect) -> Void
    let onReveal: ([UUID]) -> Void
    let retryDisabled: Bool
    let onRetry: () -> Void

    @EnvironmentObject private var environment: AppEnvironment

    var body: some View {
        switch session.phase {
        case .loading:
            streaming
        case let .failed(message):
            AIWorkflowFailureView(message: message, retryAt: session.retryAt, retry: onRetry, retryDisabled: retryDisabled)
                .padding(12)
                .background(WFColors.content, in: RoundedRectangle(cornerRadius: 8))
                .overlay {
                    RoundedRectangle(cornerRadius: 8).stroke(WFColors.overlayBorder, lineWidth: 1)
                }
        case .ready:
            ready
        }
    }

    private var streaming: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 7) {
                ProgressView().controlSize(.small)
                Text(session.status).font(WFType.caption).foregroundStyle(WFColors.secondaryText)
            }
            if !session.preview.isEmpty {
                Text(session.preview)
                    .font(WFType.caption)
                    .foregroundStyle(WFColors.secondaryText)
                    .lineLimit(10)
                    .textSelection(.enabled)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(WFColors.content, in: RoundedRectangle(cornerRadius: 8))
        .overlay {
            RoundedRectangle(cornerRadius: 8).stroke(WFColors.overlayBorder, lineWidth: 1)
        }
    }

    @ViewBuilder
    private var ready: some View {
        if session.drafts.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text("没有发现新的\(exchange.taskRequest?.isBreakdown == true ? "子任务" : "待办")")
                    .font(WFType.metaMedium)
                Text("原有内容和任务保持不变").font(WFType.caption)
                    .foregroundStyle(WFColors.secondaryText)
                Button("重新生成", action: onRetry).font(WFType.caption)
                    .disabled(retryDisabled)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(WFColors.content, in: RoundedRectangle(cornerRadius: 8))
            .overlay {
                RoundedRectangle(cornerRadius: 8).stroke(WFColors.overlayBorder, lineWidth: 1)
            }
        } else {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("\(session.drafts.count) 项待办")
                        .font(WFType.captionStrong)
                    Spacer()
                    Button(session.drafts.allSatisfy { $0.selected } ? "全不选" : "全选") {
                        let next = !session.drafts.allSatisfy { $0.selected }
                        for index in session.drafts.indices { session.drafts[index].selected = next }
                    }
                    .buttonStyle(.plain)
                    .font(WFType.compact)
                    .foregroundStyle(WFColors.accent)
                    .disabled(exchange.isApplied)
                }
                VStack(spacing: 0) {
                    ForEach(session.drafts.indices, id: \.self) { index in
                        NoteAITaskDraftRow(index: index, draft: $session.drafts[index],
                                           now: tasks.clock(), calendar: tasks.calendar,
                                           isApplied: exchange.isApplied,
                                           onEdit: { rect in
                                               onEditDraft(session.drafts[index].id, rect)
                                           })
                        if index < session.drafts.count - 1 {
                            Divider().padding(.leading, 27)
                        }
                    }
                }
                if !exchange.isApplied {
                    createButton
                }
                destinationRow
                if exchange.isApplied {
                    appliedSummary
                }
                if let error = exchange.applyError {
                    Text(error).font(WFType.compact).foregroundStyle(WFColors.danger)
                }
            }
        }
    }

    private var createButton: some View {
        Button(action: apply) {
            Text("创建 \(session.selectedCount) 项待办")
                .font(WFType.captionStrong)
                .foregroundStyle(WFColors.onAccent)
                .frame(maxWidth: .infinity)
                .frame(height: 34)
                .background(WFColors.accent, in: RoundedRectangle(cornerRadius: 9))
        }
        .buttonStyle(.plain)
        .disabled(session.selectedCount == 0)
        .opacity(session.selectedCount == 0 ? 0.45 : 1)
        .workflowActionAnchor("note.ai.create")
    }

    private var destinationRow: some View {
        HStack(spacing: 6) {
            if exchange.isApplied {
                Text("已保存到「\(destination)」")
                    .font(WFType.compactCaption)
                    .foregroundStyle(WFColors.tertiaryText)
            } else {
                Text("保存到").font(WFType.compactCaption).foregroundStyle(WFColors.secondaryText)
                BusinessMenu {
                    ForEach(environment.taskWorkspace.availableListNames, id: \.self) { name in
                        BusinessMenuOption(name, selected: destination == name, symbol: "list.bullet") {
                            destination = name
                            sectionID = nil
                        }
                    }
                } label: {
                    Label(destination, systemImage: destination == TaskList.inbox.name ? "tray" : "list.bullet")
                        .font(WFType.compactCaption)
                }
                let sections = environment.taskWorkspace.listSections(forList: destination)
                if !sections.isEmpty {
                    BusinessMenu {
                        BusinessMenuOption("未分组", selected: sectionID == nil) { sectionID = nil }
                        ForEach(sections) { section in
                            BusinessMenuOption(section.title, selected: sectionID == section.id) {
                                sectionID = section.id
                            }
                        }
                    } label: {
                        Text(sections.first { $0.id == sectionID }?.title ?? "未分组")
                            .font(WFType.compactCaption)
                    }
                }
            }
            Spacer(minLength: 4)
            Text("保留来源与原文").font(WFType.compactFine).foregroundStyle(WFColors.tertiaryText)
        }
    }

    private var appliedSummary: some View {
        HStack(spacing: 7) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 12))
                .foregroundStyle(WFColors.accent)
            Text("已创建 \(exchange.appliedIDs.count) 项待办")
                .font(WFType.compactStrong)
            Spacer()
            Button("撤销") { undo() }
                .buttonStyle(.plain).font(WFType.compact)
                .foregroundStyle(WFColors.secondaryText)
                .workflowActionAnchor("note.ai.undoCreated")
            Button("查看") { onReveal(exchange.appliedIDs) }
                .buttonStyle(.plain).font(WFType.compact)
                .foregroundStyle(WFColors.accent)
        }
        .padding(.top, 2)
    }

    private func apply() {
        guard let request = exchange.taskRequest else { return }
        do {
            let ids = try environment.applyAITasks(session.drafts, request: request,
                                                   list: destination, sectionID: sectionID)
            guard !ids.isEmpty else {
                exchange.applyError = "这些任务已存在，无需重复添加"
                return
            }
            exchange.markApplied(ids)
        } catch {
            exchange.applyError = error.localizedDescription
        }
    }

    private func undo() {
        for id in exchange.appliedIDs {
            _ = environment.taskWorkspace.delete(id)
        }
        exchange.markUnapplied()
    }
}

// MARK: - 候选任务行

private struct NoteAITaskDraftRow: View {
    let index: Int
    @Binding var draft: AITaskDraft
    let now: Date
    let calendar: Calendar
    let isApplied: Bool
    let onEdit: (CGRect) -> Void

    @State private var anchor = PlanningAnchorRef()
    @State private var hovering = false

    private var dueText: String? {
        draft.plan.schedule.dueAt.map {
            TaskDateLabel.text($0, hasTime: draft.plan.schedule.hasTime,
                               now: now, calendar: calendar)
        }
    }

    private var deadlineText: String? {
        draft.plan.schedule.deadlineAt.map {
            "截止 " + TaskDateLabel.text($0, hasTime: false, now: now, calendar: calendar)
        }
    }

    private var dueColor: Color {
        guard let due = draft.plan.schedule.dueAt else { return WFColors.secondaryText }
        let day = calendar.startOfDay(for: due)
        let today = calendar.startOfDay(for: now)
        return day < today ? WFColors.danger : WFColors.accent
    }

    private var checkboxStroke: Color {
        draft.priority == .none ? WFColors.borderStrong : draft.priority.menuColor
    }

    var body: some View {
        HStack(alignment: .top, spacing: 7) {
            Button { draft.selected.toggle() } label: {
                ZStack {
                    RoundedRectangle(cornerRadius: 4.3)
                        .fill(draft.selected ? WFColors.accent : Color.clear)
                        .overlay {
                            RoundedRectangle(cornerRadius: 4.3)
                                .stroke(draft.selected ? WFColors.accent : checkboxStroke, lineWidth: 1.5)
                        }
                        .frame(width: 17, height: 17)
                    if draft.selected {
                        Image(systemName: "checkmark")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(WFColors.onAccent)
                    }
                }
                .frame(width: 19, height: 19)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isApplied)
            .hoverTip(draft.selected ? "不创建这项" : "创建这项")
            .accessibilityLabel("采用候选任务：\(draft.title)")

            Button {
                guard !isApplied else { return }
                if let rect = anchor.rect { onEdit(rect) }
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(draft.title.isEmpty ? "未命名任务" : draft.title)
                            .font(WFType.listBody)
                            .foregroundStyle(draft.selected ? WFColors.text : WFColors.secondaryText)
                            .lineLimit(2)
                        Spacer(minLength: 4)
                        if let dueText {
                            Text(dueText)
                                .font(WFType.taskMeta)
                                .foregroundStyle(draft.selected ? dueColor : WFColors.tertiaryText)
                                .lineLimit(1)
                        }
                    }
                    if draft.quote.isEmpty == false || deadlineText != nil {
                        HStack(spacing: 6) {
                            if !draft.quote.isEmpty {
                                Text(draft.quote)
                                    .font(WFType.taskMeta)
                                    .foregroundStyle(WFColors.tertiaryText)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 4)
                            if let deadlineText {
                                Text(deadlineText)
                                    .font(WFType.compactCaption)
                                    .foregroundStyle(WFColors.tertiaryText)
                                    .lineLimit(1)
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isApplied)
            .accessibilityLabel("编辑候选任务：\(draft.title)")
            .workflowActionAnchor("note.ai.draft.\(index)")
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 8)
        .background(hovering && !isApplied ? WFColors.hover : Color.clear,
                    in: RoundedRectangle(cornerRadius: 7))
        .onHover { hovering = $0 }
        .background(PlanningAnchorProbe(ref: anchor))
        .opacity(isApplied ? 0.62 : 1)
    }
}

// MARK: - 润色 / 整理结果

private struct NoteAIRewriteExchangeView: View {
    @ObservedObject var exchange: NoteAIExchange
    @ObservedObject var session: NoteRewriteSession
    let canReplaceBody: Bool
    let sourceModeActive: Bool
    let onReplaceBody: (NoteAIContext, String) async -> Bool
    let onOpenNote: (UUID) -> Void
    let onRetry: () -> Void

    @EnvironmentObject private var environment: AppEnvironment
    @State private var confirmReplace = false
    @State private var saving = false
    @State private var replacing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            switch session.phase {
            case .loading:
                streaming
            case let .failed(message):
                AIWorkflowFailureView(message: message, retryAt: session.retryAt, retry: onRetry,
                    retryDisabled: sourceModeActive)
                    .padding(12)
                    .background(WFColors.content, in: RoundedRectangle(cornerRadius: 8))
            case .ready:
                ready
            }
        }
    }

    private var streaming: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 7) {
                ProgressView().controlSize(.small)
                Text(session.status).font(WFType.caption).foregroundStyle(WFColors.secondaryText)
            }
            if !session.preview.isEmpty {
                Text(session.preview)
                    .font(WFType.caption)
                    .foregroundStyle(WFColors.secondaryText)
                    .lineLimit(12)
                    .textSelection(.enabled)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(WFColors.content, in: RoundedRectangle(cornerRadius: 8))
        .overlay {
            RoundedRectangle(cornerRadius: 8).stroke(WFColors.overlayBorder, lineWidth: 1)
        }
    }

    private var ready: some View {
        VStack(alignment: .leading, spacing: 9) {
            TextEditor(text: $session.draft)
                .font(WFType.body)
                .scrollContentBackground(.hidden)
                .padding(8)
                .frame(height: 200)
                .compactTextEditorScrollbars()
                .background(WFColors.content, in: RoundedRectangle(cornerRadius: 8))
                .overlay {
                    RoundedRectangle(cornerRadius: 8).stroke(WFColors.overlayBorder, lineWidth: 1)
                }
                .accessibilityLabel("AI 笔记草稿")
            HStack(spacing: 8) {
                Button("保存为新笔记") { save() }
                    .buttonStyle(.bordered)
                    .disabled(saving || exchange.savedNoteID != nil)
                    .workflowActionAnchor("note.ai.save")
                Button("替换正文") { confirmReplace = true }
                    .buttonStyle(.bordered)
                    .disabled(!canReplaceBody || sourceModeActive || exchange.didReplaceBody || replacing)
                    .workflowActionAnchor("note.ai.replace")
                    .hoverTip(replaceHint)
                Spacer()
                Button { copy() } label: {
                    Image(systemName: "doc.on.doc").frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
                .hoverTip("复制结果")
            }
            if let noteID = exchange.savedNoteID {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(WFColors.accent)
                    Text("已保存为新笔记").font(WFType.compact)
                    Button("打开") { onOpenNote(noteID) }
                        .buttonStyle(.plain).font(WFType.compact)
                        .foregroundStyle(WFColors.accent)
                }
            }
            if exchange.didReplaceBody {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(WFColors.accent)
                    Text("已替换当前正文").font(WFType.compact)
                }
            }
            if let error = exchange.saveError {
                Text(error).font(WFType.compact).foregroundStyle(WFColors.danger)
            }
            Text("保存会另建笔记并附来源链接，不覆盖原文")
                .font(WFType.compactFine)
                .foregroundStyle(WFColors.tertiaryText)
        }
        .workfollowAlert(
            "替换当前笔记正文？",
            message: "原文将被 AI 结果覆盖，标题保持不变。",
            isPresented: $confirmReplace,
            actions: [
                .cancel(),
                .destructive("替换") { replace() }
            ])
    }

    private func save() {
        guard !saving, let request = exchange.rewriteRequest else { return }
        saving = true
        defer { saving = false }
        do {
            let id = try environment.notesWorkspace.createAIRewrite(session.draft, request: request, select: false)
            exchange.markSaved(noteID: id)
        } catch {
            exchange.saveError = error.localizedDescription
        }
    }

    private func replace() {
        guard canReplaceBody, !sourceModeActive, !replacing else { return }
        replacing = true
        _Concurrency.Task { @MainActor in
            defer { replacing = false }
            if await onReplaceBody(exchange.context, session.draft) {
                exchange.markReplaced()
            } else {
                exchange.saveError = "原文已改变或已切换笔记。请重新生成，或将结果保存为新笔记。"
            }
        }
    }

    private var replaceHint: String {
        if sourceModeActive { return NoteAIPaneView.sourceModeHint }
        return canReplaceBody ? "用结果覆盖当前笔记正文" : "浮窗编辑中或笔记保留了原始富文本，暂不支持替换"
    }

    private func copy() {
        let board = NSPasteboard.general
        board.clearContents()
        board.setString(session.draft, forType: .string)
    }
}
