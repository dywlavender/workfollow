import AppKit
import SwiftUI

private struct MeetingFinishFollowUpButton: View {
    @ObservedObject var followUps: MeetingFollowUpStore
    let meeting: MeetingRecord
    let canFinish: Bool
    let finish: () -> Void

    var body: some View {
        if followUps.enabled && canFinish && !followUps.hasProcessed(meeting) {
            Button("结束会议", action: finish).controlSize(.small)
                .workflowActionAnchor("assistant.meeting.finish.\(meeting.id)")
        }
    }
}

struct MeetingMinutesButtonFrameKey: PreferenceKey {
    static let defaultValue = CGRect.zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let next = nextValue()
        if !next.isEmpty { value = next }
    }
}

/// 会议纪要工作区：左栏会议列表 + 右栏详情。
///
/// **结构照 `NotesWorkspaceView` 抄**——两者是同一类页面（一列 + 一详情 + 中间一条线），
/// 所以列宽、行几何、分割线、选中底色、工具行高度全部与任务列/笔记列同口径。
///
/// 详情栏内部再分两栏（2026-10-06，用户选定）：**左「对话记录」右「滚动纪要」**，
/// 各带自己的滚动条与底部操作行。原来这两样是 segmented tab 二选一，但它们是
/// **摘要 ↔ 依据**的关系（`MeetingStore` 里 Pi 就是拿「新增且未被总结」的转写行去
/// 更新纪要的），核对时要对着看，tab 强制你来回切。数据里的 `summarizedLineIDs`
/// 还让「哪些行还没进纪要」本来就可识别——分栏之后这条信息才用得上。
///
/// 右栏纪要默认 Markdown 渲染展示，「编辑」切到源码编辑器。录音中每五分钟或点击按钮时，AI 根据全部定稿重新编写；
/// 两种触发互斥，手动编辑暂停自动替换。
///
/// 这一页在 `RootShellView` 里是 **rail-only 目的地**（和日历 / 四象限 / 倒数一样，
/// 不挂导航栏），所以它自带列表列是合理的；不合理的只是那一列的实现方式。
struct MeetingWorkspaceView: View {
    @ObservedObject var store: MeetingStore
    @EnvironmentObject private var environment: AppEnvironment
    @Environment(\.openSettings) private var openSettings
    @State private var aiTaskRequest: AITaskRequest?
    @State private var transcriptQuery = ""
    @State private var minutesEditorIsEmpty = true
    /// 纪要双模式：默认 Markdown 渲染展示，「编辑」切到源码编辑器。
    @State private var editingMinutes = false
    @StateObject private var audioPlayer = MeetingAudioPlayer()
    @State private var correction: MeetingCorrectionTarget?
    @State private var retranscriptionTarget: UUID?

    /// 窄窗口下只显示一栏时的「当前在哪一栏」。宽窗口下恒为 false（两栏都在）。
    @State private var detailOnly = false

    // 列表列与详情栏之间那条线
    @State private var listDragOrigin: CGFloat?
    /// 默认宽度与拖动下限都取 `MeetingMetrics.listWidth`（与 AI 对话侧栏同宽），
    /// 不再取 `WFMetrics.listPreferred`——两页文件栏忽宽忽窄是用户点名的问题。
    @State private var paneWidth = MeetingMetrics.listWidth

    // 详情栏内部那条线：横向时是左栏宽度占比，纵向时是上栏高度占比
    @State private var splitDragOrigin: CGFloat?
    /// 用户自己拖出来的转写栏占比。`nil` = 还没拖过，按相位取默认值。
    /// **不落盘、不加字段**——所以回看时天然回到「对半」。
    @State private var userTranscriptFraction: CGFloat?
    @State private var minutesFraction: CGFloat = 0.45

    // 对话记录的自动跟随。**贴底才跟随**：用内容底边与视口底边的距离判断，
    // 用户上翻回看历史时不能拽人，滚回底部后恢复跟随（聊天 App 的标准做法）。
    @State private var transcriptPinned = true
    @State private var transcriptContentBottom: CGFloat = 0
    @State private var transcriptViewportHeight: CGFloat = 0

    private static let transcriptSpace = "meeting-transcript-scroll"
    private static let bottomAnchorID = "meeting-transcript-bottom"
    /// 贴底判定余量：一行转写的高度以内都算「还在底部」。
    private static let autoFollowThreshold: CGFloat = 60

    /// 转写栏实际占比：**录制中把大栏让给转写**（用户原话：「过程中是转写重要，
    /// 右边显示纪要」），其余时候（暂停 / 回看）回到对半。
    ///
    /// 「相位」是**算出来的，不是存下来的**——只由 `recordingID` 决定，所以不用给
    /// `MeetingRecord` 加字段（用户明确不要），也不必手动切。代价是按下暂停时布局
    /// 会回到对半，这是「不加字段」的必然结果，已与用户确认过。
    /// 用户一旦自己拖过，就一律用他的值，不再被相位改动。
    private var transcriptFraction: CGFloat {
        if let userTranscriptFraction { return userTranscriptFraction }
        return store.recordingID == nil
            ? MeetingMetrics.idleTranscriptFraction
            : MeetingMetrics.recordingTranscriptFraction
    }

    var body: some View {
        GeometryReader { geometry in
            // 门槛与任务页/笔记页共用同一个值。内容区宽度不够两栏时退化成单栏，
            // 否则列表列会被 `maximum` 顶到最小值、详情栏被挤成负宽度。
            // 两栏门槛仍用全局 `splitMinimum`：列表列下限降到 224 后它虽然偏保守
            // （真下限是 224+320+1=545），但代价只是窄窗口下晚一点出双栏。
            let wide = geometry.size.width >= WFMetrics.splitMinimum
            let maximum = max(MeetingMetrics.listWidth, min(WFMetrics.listMaximum,
                geometry.size.width - WFMetrics.inspectorMinimum - WFMetrics.divider))
            let width = min(max(paneWidth, MeetingMetrics.listWidth), maximum)
            HStack(spacing: 0) {
                if wide || !detailOnly || store.selected == nil {
                    list(compact: !wide).frame(width: wide ? width : nil)
                        .frame(maxWidth: wide ? nil : .infinity)
                }
                if wide || (detailOnly && store.selected != nil) {
                    if wide { listDivider(width: width, maximum: maximum) }
                    detailPane
                }
            }
        }
        .coordinateSpace(name: "meeting-minutes-workspace")
        .workfollowPageSurface()
        .sheet(item: $aiTaskRequest) { AITaskComposerView(request: $0) }
        .sheet(item: $correction) { target in
            MeetingTranscriptEditor(line: target.line) { text, speaker, all in
                store.correctTranscript(meetingID: target.meetingID, lineID: target.line.id, text: text, speaker: speaker, renameAll: all)
            }
        }
        .workfollowAlert(
            "重新转写录音？",
            message: "使用当前语音模型重新识别本地录音；成功后替换对话文字，支持撤销。",
            isPresented: Binding(get: { retranscriptionTarget != nil }, set: { if !$0 { retranscriptionTarget = nil } }),
            actions: [
                .cancel(),
                .primary("开始重新转写") {
                    if let id = retranscriptionTarget { store.retranscribe(id) }
                    retranscriptionTarget = nil
                }
            ])
        .onChange(of: store.selectedID) { _, _ in
            audioPlayer.stop()
            transcriptQuery = ""
            if store.transcriptRevealRequest?.meetingID == store.selectedID { detailOnly = true }
        }
        .onAppear { if store.transcriptRevealRequest?.meetingID == store.selectedID { detailOnly = true } }
        .onDisappear { audioPlayer.stop() }
    }

    /// 列表列与详情栏之间那条线。与任务页/笔记页同一条可拖分隔条（原来是系统
    /// `Divider()`，既拖不动、又比另外两页那条线深一档）。
    private func listDivider(width: CGFloat, maximum: CGFloat) -> some View {
        Rectangle().fill(WFColors.border).frame(width: WFMetrics.divider)
            .overlay {
                Color.clear.frame(width: WFSpace.sm).contentShape(Rectangle())
                    .onHover { inside in
                        if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
                    }
                    .gesture(DragGesture(minimumDistance: 1).onChanged { value in
                        if listDragOrigin == nil { listDragOrigin = width }
                        paneWidth = min(max((listDragOrigin ?? width) + value.translation.width,
                                            WFMetrics.listMinimum), maximum)
                    }.onEnded { _ in listDragOrigin = nil })
            }
    }

    /// 详情栏内部那条线。`vertical` 为真时左右分（拖的是宽度），否则上下分（拖的是高度）。
    /// `span` 是容器在拖动方向上的总长，`fraction` 是**被拖动那一侧**占的比例——
    /// 存比例而不是存绝对值，窗口缩放时两栏才会一起变，不会一边撑满一边挤没。
    private func splitDivider(vertical: Bool,
                              span: CGFloat,
                              fraction: Binding<CGFloat>) -> some View {
        Rectangle()
            .fill(WFColors.border)
            .frame(width: vertical ? WFMetrics.divider : nil,
                   height: vertical ? nil : WFMetrics.divider)
            .overlay {
                Color.clear
                    .frame(width: vertical ? WFSpace.sm : nil,
                           height: vertical ? nil : WFSpace.sm)
                    .contentShape(Rectangle())
                    .onHover { inside in
                        if inside {
                            (vertical ? NSCursor.resizeLeftRight : NSCursor.resizeUpDown).push()
                        } else {
                            NSCursor.pop()
                        }
                    }
                    .gesture(DragGesture(minimumDistance: 1).onChanged { value in
                        guard span > 0 else { return }
                        if splitDragOrigin == nil { splitDragOrigin = fraction.wrappedValue }
                        let delta = vertical ? value.translation.width : value.translation.height
                        fraction.wrappedValue = min(
                            max((splitDragOrigin ?? fraction.wrappedValue) + delta / span,
                                MeetingMetrics.minFraction),
                            MeetingMetrics.maxFraction)
                    }.onEnded { _ in splitDragOrigin = nil })
            }
    }

    // MARK: - 列表列

    private func list(compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: WFSpace.sm) {
            ProjectFolderList(projects: $store.projects, records: store.meetings, selectedID: store.selectedID) { addFolder in
                WorkspacePageHeader(title: "会议纪要", leading: {
                    if compact, store.selected != nil {
                        Button { detailOnly = false } label: { Image(systemName: "chevron.left") }
                            .buttonStyle(.plain).hoverTip("返回会议列表")
                    }
                }, trailing: {
                    HStack(spacing: WFSpace.sm) {
                        addFolder
                        Button { store.create() } label: {
                            Image(systemName: "plus").frame(width: 28, height: 28)
                        }
                        .buttonStyle(.plain).foregroundStyle(WFColors.onAccent)
                        .background(WFColors.accent, in: RoundedRectangle(cornerRadius: 6))
                        .hoverTip("新建会议").accessibilityLabel("新建会议")
                    }
                })
                .padding(.bottom, WFSpace.sm)
            } empty: {
                Text("还没有会议记录")
                    .font(WFType.supporting).foregroundStyle(WFColors.secondaryText)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, WFSpace.md)
                    .padding(.top, WFSpace.xl)
            } row: { meeting, moveMenu in
                if moveMenu.folders.isEmpty {
                    row(meeting)
                } else {
                    row(meeting).businessContextMenu { moveMenu }
                }
            }

            Divider().padding(.horizontal, WFSpace.md)

            // 原来是一个裸 `Button("Pi 接入设置")` 贴在白条上，像个走错片场的链接。
            // 它是这一模块的设置入口，按「导航行」的样子做：图标 + 文字 + 整行可点。
            Button { environment.settingsSection = .ai; openSettings() } label: {
                HStack(spacing: WFSpace.inline) {
                    Image(systemName: "gearshape")
                    Text("AI 模型设置").font(WFType.supporting)
                    Spacer(minLength: 0)
                }
                .foregroundStyle(WFColors.secondaryText)
                .padding(.horizontal, WFSpace.md)
                .frame(height: 30)
                .contentShape(Rectangle())
                .rowHoverBackground(cornerRadius: 6)
            }
            .buttonStyle(.plain)
            .help("打开设置中的 AI 模型页面")
        }
        .padding(.horizontal, WFSpace.control)
        .padding(.bottom, WFSpace.lg)
        // 文件栏宽度锚点：运行时测试用它量列表列的实际宽度，
        // 与 AI 对话页「ai.chat.history」锚点对齐，断言两页文件栏同宽。
        .accessibilityIdentifier("meeting.list").workflowActionAnchor("meeting.list")
    }

    private func row(_ meeting: MeetingRecord) -> some View {
        MeetingListRow(
            meeting: meeting,
            selected: store.selectedID == meeting.id,
            recording: store.recordingID == meeting.id,
            canDelete: store.canDelete(meeting.id),
            onSelect: {
                store.selectedID = meeting.id
                detailOnly = true
            },
            onDelete: { _ = store.delete(meeting.id) })
    }

    // MARK: - 详情栏

    @ViewBuilder private var detailPane: some View {
        if let meeting = store.selected {
            detail(meeting)
        } else {
            emptyState
        }
    }

    /// 空态走全站统一范式 `WorkspaceEmptyState`（符号 + 标题 + 说明 + 主行动）。
    private var emptyState: some View {
        WorkspaceEmptyState(symbol: NativeDestination.meetings.symbol,
                            title: "记录对话，持续整理同一份纪要",
                            message: "录音保存在本地；配置 Pi 可同时进行实时转写。",
                            actionTitle: "新建会议", action: { store.create() })
    }

    private func detail(_ meeting: MeetingRecord) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            // 工具行与标题块横跨两栏：录音控制与会议身份属于整场会议，不属于某一栏。
            toolbar(meeting)
            Divider()
            if audioPlayer.duration > 0 {
                HStack(spacing: 10) {
                    Button { audioPlayer.toggle() } label: { Image(systemName: audioPlayer.playing ? "pause.fill" : "play.fill") }
                    Slider(value: Binding(get: { audioPlayer.position }, set: { audioPlayer.seek($0) }), in: 0...max(1, audioPlayer.duration))
                    Text(timestamp(audioPlayer.position) + " / " + timestamp(audioPlayer.duration)).font(WFType.caption).monospacedDigit()
                    Button { audioPlayer.stop() } label: { Image(systemName: "xmark") }
                }.buttonStyle(.plain).padding(.horizontal, WFSpace.xl).padding(.vertical, 8)
            }
            if store.retranscribingID == meeting.id {
                HStack { ProgressView().controlSize(.small); Text(store.retranscriptionProgress); Spacer(); Button("取消") { store.cancelRetranscription() } }
                    .font(WFType.supporting).padding(.horizontal, WFSpace.xl).padding(.vertical, 8)
            }
            if let error = audioPlayer.error { Text(error).font(WFType.supporting).foregroundStyle(WFColors.danger).padding(.horizontal, WFSpace.xl) }
            titleBlock(meeting)
                .padding(.horizontal, WFSpace.xl)
                .padding(.vertical, WFSpace.md)
            if let error = store.error {
                errorBanner(error)
                    .padding(.horizontal, WFSpace.xl)
                    .padding(.bottom, WFSpace.md)
            }
            Divider()
            contentSplit(meeting)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// 详情栏内部的两栏。宽度够就左右分（转写在左），不够就上下分（纪要在上）——
    /// 两种形态都同时看得见两样东西，任何宽度下都不再把其中一样藏进 tab 里。
    private func contentSplit(_ meeting: MeetingRecord) -> some View {
        GeometryReader { geometry in
            let size = geometry.size
            if size.width >= MeetingMetrics.splitMinimum {
                let left = min(max(size.width * transcriptFraction,
                                   size.width * MeetingMetrics.minFraction),
                               size.width * MeetingMetrics.maxFraction)
                HStack(spacing: 0) {
                    transcriptColumn(meeting).frame(width: left)
                    splitDivider(vertical: true, span: size.width,
                                 fraction: Binding(get: { transcriptFraction },
                                                   set: { userTranscriptFraction = $0 }))
                    minutesColumn(meeting).frame(maxWidth: .infinity)
                }
                // 只给「相位切换」这一件事加动画：拖分割线时不走这条，
                // 否则拖动会带上 0.22s 的滞后，手感变糊。
                .animation(.easeInOut(duration: 0.22), value: store.recordingID)
            } else {
                let top = min(max(size.height * minutesFraction,
                                  size.height * MeetingMetrics.minFraction),
                              size.height * MeetingMetrics.maxFraction)
                VStack(spacing: 0) {
                    minutesColumn(meeting).frame(height: top)
                    splitDivider(vertical: false, span: size.height,
                                 fraction: $minutesFraction)
                    transcriptColumn(meeting).frame(maxHeight: .infinity)
                }
            }
        }
    }

    /// 详情栏工具行：44pt，与笔记检查器那一条同高。录音控制住在这一条里，
    /// 正文区因此只剩下「内容」，不再被一排按钮切断。
    private func toolbar(_ meeting: MeetingRecord) -> some View {
        HStack(spacing: WFSpace.md) {
            if store.recordingID == meeting.id {
                Label("录音中", systemImage: "record.circle")
                    .font(WFType.supporting).foregroundStyle(WFColors.danger)
                Button("暂停录音") { store.stopRecording() }.controlSize(.small)
            } else {
                Button(meeting.duration == 0 ? "开始录音" : "继续录音") {
                    _Concurrency.Task { await store.startRecording() }
                }
                .buttonStyle(.borderedProminent)
                .disabled(store.recordingID != nil || store.requestingPermission || store.transcribing || store.retranscribingID != nil || !store.savingRecordingIDs.isEmpty)
            }
            MeetingFinishFollowUpButton(followUps: environment.meetingFollowUps, meeting: meeting,
                canFinish: store.recordingID == meeting.id || (!meeting.transcript.isEmpty
                    && store.recordingID == nil && !store.transcribing && store.retranscribingID == nil
                    && !store.savingRecordingIDs.contains(meeting.id))) {
                store.finishForFollowUp(meeting.id)
            }
            if store.requestingPermission {
                ProgressView().controlSize(.small)
                Text("正在准备录音").font(WFType.supporting).foregroundStyle(WFColors.secondaryText)
                Button("取消等待") { store.stopRecording() }.controlSize(.small)
            }
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                Text("已采集 \(MeetingStore.durationText(store.recordedSeconds(meeting)))")
                    .font(WFType.listMeta).foregroundStyle(WFColors.secondaryText)
                    .monospacedDigit()
            }
            Spacer(minLength: WFSpace.sm)
            if !store.recordingFiles(for: meeting).isEmpty {
                BusinessMenu(title: "录音操作") {
                    Button("从头播放") { playRecording(at: 0) }
                    Button("重新转写…") { retranscriptionTarget = meeting.id }
                    if meeting.previousTranscript != nil { Button("撤销转写修改") { store.restoreTranscript(meeting.id) } }
                    Divider()
                    Button("在 Finder 中查看录音") { NSWorkspace.shared.activateFileViewerSelecting(store.recordingFiles(for: meeting)) }
                } label: {
                    HStack(spacing: 4) {
                        Text("录音").font(WFType.supporting)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(WFColors.secondaryText)
                    }
                    .frame(minHeight: 24)
                }
                    .fixedSize()
                    .disabled(store.recordingID != nil || store.retranscribingID != nil || store.savingRecordingIDs.contains(meeting.id))
            }
            if store.savingRecordingIDs.contains(meeting.id) {
                ProgressView().controlSize(.small)
                Text("正在保存录音").font(WFType.supporting).foregroundStyle(WFColors.secondaryText)
            }
            if store.transcribing {
                ProgressView().controlSize(.small)
                Text(store.recordingID == nil ? "正在完成最后一段转写"
                     : (store.configuration.usesHTTPTranscription ? "分段转写中" : "转写中"))
                    .font(WFType.supporting).foregroundStyle(WFColors.secondaryText)
            }
            if store.updatingMinutes {
                ProgressView().controlSize(.small)
                Text("AI 编写纪要中").font(WFType.supporting).foregroundStyle(WFColors.secondaryText)
            }
        }
        .padding(.horizontal, WFSpace.xl)
        .frame(height: 44)
    }

    private func titleBlock(_ meeting: MeetingRecord) -> some View {
        VStack(alignment: .leading, spacing: WFSpace.xs) {
            TextField("会议标题", text: Binding(get: { store.selected?.title ?? "" }, set: store.rename))
                .textFieldStyle(.plain).font(WFType.detailTitle)
                .accessibilityLabel("会议标题")
            Text(meeting.createdAt.formatted(
                .dateTime.year().month().day().hour().minute().locale(.appDate)))
                .font(WFType.caption).foregroundStyle(WFColors.secondaryText)
            // 转写模式的实现细节（提交节奏/存储格式/讲话人）不再常驻标题下；
            // 只在未配置 Pi 音频扩展时保留一句可行动的引导。
            if !store.audioConfigured {
                Text("本地录音可用。配置 Pi 音频扩展后可同时转写；录音文件可用于回放和复测。")
                    .font(WFType.caption).foregroundStyle(WFColors.secondaryText)
                    .padding(.top, WFSpace.xs)
            }
        }
    }

    private func errorBanner(_ error: String) -> some View {
        HStack(alignment: .top, spacing: WFSpace.sm) {
            Image(systemName: "exclamationmark.circle").foregroundStyle(WFColors.danger)
            Text(error).font(WFType.supporting).foregroundStyle(WFColors.danger)
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: WFSpace.sm)
            Button("关闭提示") { store.error = nil }
                .buttonStyle(.borderless).font(WFType.supporting)
        }
        .padding(WFSpace.md)
        .background(WFColors.danger.opacity(0.08),
                    in: RoundedRectangle(cornerRadius: WFMetrics.corner))
    }

    // MARK: - 左栏：对话记录

    private func transcriptColumn(_ meeting: MeetingRecord) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text("对话记录").font(WFType.sectionSemibold)
                if let summary = transcriptSummary(meeting) {
                    Text(summary).font(WFType.caption).foregroundStyle(WFColors.secondaryText).lineLimit(1)
                }
                Spacer(minLength: 4)
                TextField("查找对话", text: $transcriptQuery).textFieldStyle(.roundedBorder)
                    .frame(width: 130).accessibilityIdentifier("meeting.find-transcript")
            }.padding(.horizontal, WFSpace.md).frame(height: MeetingMetrics.columnHeaderHeight)
            Divider()
            // 自己一条滚动条。原来整页共用一条外层 `ScrollView`，
            // 分栏之后两栏必须各滚各的，否则一边滚另一边跟着动。
            //
            // 贴底自动跟随：录音过程中新行、草稿更新不断追加，不滚的话最新
            // 内容永远在折叠线以下（用户反馈 #4）。贴底判断靠底部哨兵与视口
            // 两个 preference 相减；用户上翻超过阈值就停止跟随。
            ScrollViewReader { proxy in
                ScrollView {
                    transcript(meeting)
                        .padding(.vertical, WFSpace.xs)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .overlay(alignment: .bottom) { bottomSentinel }
                }
                .compactScrollbars()
                .coordinateSpace(name: Self.transcriptSpace)
                // 转写是整页里最长的连续正文，铺阅读面压住文字背后的动效；
                // 纪要编辑器本身已是不透明正文底，不需要重复加。
                .background { WorkfollowReadingSurface() }
                .background(viewportProbe)
                .onPreferenceChange(TranscriptBottomKey.self) {
                    transcriptContentBottom = $0
                    syncPinned()
                }
                .onPreferenceChange(TranscriptViewportKey.self) {
                    transcriptViewportHeight = $0
                    syncPinned()
                }
                .onAppear {
                    revealOrFollow(meeting, proxy: proxy)
                }
                .onChange(of: meeting.id) { _, _ in
                    revealOrFollow(meeting, proxy: proxy)
                }
                .onChange(of: store.transcriptRevealRequest) { _, request in
                    guard request?.meetingID == meeting.id else { return }
                    revealOrFollow(meeting, proxy: proxy)
                }
                .onChange(of: transcriptTail(meeting)) { _, _ in
                    guard transcriptPinned, transcriptQuery.isEmpty else { return }
                    withAnimation(.easeOut(duration: 0.18)) {
                        proxy.scrollTo(Self.bottomAnchorID, anchor: .bottom)
                    }
                }
            }
        }
    }

    private func revealOrFollow(_ meeting: MeetingRecord, proxy: ScrollViewProxy) {
        let request = store.transcriptRevealRequest
        let lineID = request?.meetingID == meeting.id ? request?.lineID : nil
        transcriptQuery = ""
        transcriptPinned = lineID == nil
        DispatchQueue.main.async {
            if let lineID { proxy.scrollTo(lineID, anchor: .center) }
            else { proxy.scrollTo(Self.bottomAnchorID, anchor: .bottom) }
        }
    }

    private func syncPinned() {
        transcriptPinned = transcriptContentBottom
            <= transcriptViewportHeight + Self.autoFollowThreshold
    }

    /// 触发指纹：行数 + 最后一行身份 + 草稿文本。草稿每条 delta 都在变，
    /// 直接拿字典当 onChange 值既要求 Equatable 又太重，拼个轻量字符串足够。
    private func transcriptTail(_ meeting: MeetingRecord) -> String {
        let drafts = store.streamDrafts[meeting.id]?.values
            .map(\.text).sorted().joined(separator: "\u{1}") ?? ""
        return "\(meeting.transcript.count)|\(meeting.transcript.last?.id.uuidString ?? "")|\(drafts)"
    }

    private var bottomSentinel: some View {
        Color.clear
            .frame(height: 1)
            .id(Self.bottomAnchorID)
            .background(GeometryReader { geo in
                Color.clear.preference(key: TranscriptBottomKey.self,
                                       value: geo.frame(in: .named(Self.transcriptSpace)).maxY)
            })
    }

    private var viewportProbe: some View {
        GeometryReader { geo in
            Color.clear.preference(key: TranscriptViewportKey.self, value: geo.size.height)
        }
    }

    /// 头部右侧的进度：「12 段 · 3 段未进纪要」。分栏之后这条信息才有地方放。
    ///
    /// 手动接管纪要之后不再报「几段未进纪要」——Pi 已经不跟进了，这个数只会一直涨，
    /// 报出来等于承诺一件不会发生的事。退回只报总段数。
    private func transcriptSummary(_ meeting: MeetingRecord) -> String? {
        guard !meeting.transcript.isEmpty else { return nil }
        guard !meeting.minutesIsManual else { return "\(meeting.transcript.count) 段" }
        let pending = meeting.transcript.count - meeting.summarizedLineCount
        return pending > 0
            ? "\(meeting.transcript.count) 段 · \(pending) 段未进纪要"
            : "\(meeting.transcript.count) 段"
    }

    private func transcript(_ meeting: MeetingRecord) -> some View {
        let done = Set(meeting.summarizedLineIDs)
        // 手动接管后没有「未进纪要」这回事，分界线一并撤掉。
        let boundary = meeting.minutesIsManual || !transcriptQuery.isEmpty
            ? nil
            : meeting.transcript.firstIndex { !done.contains($0.id) }
        let visible = Array(meeting.transcript.enumerated()).filter { _, line in
            MeetingTranscriptSearch.matches(line, query: transcriptQuery)
        }
        return LazyVStack(alignment: .leading, spacing: 0) {
            if meeting.transcript.isEmpty && (store.streamDrafts[meeting.id]?.isEmpty ?? true) {
                Text("尚无对话文字。录音不会被当作已转写。")
                    .font(WFType.body).foregroundStyle(WFColors.secondaryText)
                    .padding(.horizontal, WFSpace.md)
            }
            if !transcriptQuery.isEmpty && visible.isEmpty {
                Text("没有匹配的定稿发言").foregroundStyle(WFColors.secondaryText).padding(WFSpace.md)
            }
            ForEach(visible, id: \.element.id) { index, line in
                // Pi 是按顺序总结的，所以「已进纪要 / 未进纪要」的分界就在第一条
                // 未被总结的行之前。`summarizedLineIDs` 是现成的，不用新加字段。
                if index == boundary, let boundary, boundary > 0 {
                    pendingBoundary(meeting.transcript.count - meeting.summarizedLineCount)
                }
                transcriptRow(line, inMinutes: done.contains(line.id))
                    .background(store.transcriptRevealRequest?.meetingID == meeting.id && store.transcriptRevealRequest?.lineID == line.id
                        ? WFColors.selection : .clear)
                    .id(line.id)
                    .accessibilityIdentifier("meeting.line.\(line.id)")
                    .workflowActionAnchor("meeting.line.\(line.id)")
            }
            ForEach((store.streamDrafts[meeting.id]?.values.filter { MeetingTranscriptSearch.matches($0, query: transcriptQuery) } ?? []).sorted { $0.offset < $1.offset }) { line in
                VStack(alignment: .leading, spacing: WFSpace.xs) {
                    Text("正在转写 · 草稿").font(WFType.caption).foregroundStyle(WFColors.secondaryText)
                    transcriptRow(line)
                }
                .opacity(0.7)
                .accessibilityLabel("实时转写草稿：\(line.text)")
            }
        }
    }

    /// 一条转写。时间与说话人各占一列、正文一列——分栏之后每栏只有一半宽，
    /// 「说话人+时刻」再单独占一行会把每条都撑成两行，扫读也看不出谁在什么时候说的。
    ///
    /// 每行显示简短说话人标签；完整片段作用域保留在悬浮提示中。
    /// - `inMinutes`：这一行**已经进了纪要**，左侧画一条 2pt 强调色竖线。
    ///   原来只有那条横向分界线，一滚出屏幕就失了锚——这条竖线跟着行走，
    ///   所以不靠滚动位置也能看出哪些进了纪要。
    private func transcriptRow(_ line: MeetingTranscriptLine,
                               inMinutes: Bool = false) -> some View {
        HStack(alignment: .top, spacing: WFSpace.sm) {
            Button { playRecording(at: line.offset) } label: { Text(timestamp(line.offset)) }
                .buttonStyle(.plain).hidesSystemFocusEffect().help("播放此处录音")
                .font(WFType.caption).foregroundStyle(WFColors.tertiaryText)
                .monospacedDigit()
                .frame(width: MeetingMetrics.timeColumn, alignment: .trailing)
            Text(line.speakerDisplayName)
                .font(WFType.caption).foregroundStyle(WFColors.secondaryText)
                .frame(width: MeetingMetrics.speakerColumn, alignment: .leading)
                .help(line.speaker)
                .accessibilityLabel(line.speaker)
            Text(line.text)
                .font(WFType.body)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, WFSpace.md)
        .padding(.vertical, WFSpace.xs)
        .businessContextMenu {
            Button("播放此处录音") { playRecording(at: line.offset) }
            Button("校正文字和讲话人…") {
                if let meeting = store.selected { correction = .init(meetingID: meeting.id, line: line) }
            }.disabled(store.recordingID != nil || store.retranscribingID != nil)
        }
        .overlay(alignment: .leading) {
            Rectangle()
                .fill(inMinutes ? WFColors.accent : Color.clear)
                .frame(width: MeetingMetrics.inMinutesBar)
        }
    }

    private func playRecording(at offset: TimeInterval) {
        guard let meeting = store.selected else { return }
        let tracks = store.recordingPlaylist(for: meeting, offset: offset)
        guard !tracks.isEmpty else {
            store.error = "找不到这段发言对应的本地录音。"; return
        }
        audioPlayer.play(tracks: tracks, from: offset)
    }

    /// 「以下 N 段尚未进入纪要」的分界线。
    ///
    /// **只画线、不把下面的字调淡**：未进纪要的是**最新**的几段，不是最不重要的几段。
    /// 调淡会读成「过期 / 已禁用」，方向正好反了。
    private func pendingBoundary(_ count: Int) -> some View {
        HStack(spacing: WFSpace.sm) {
            Rectangle().fill(WFColors.listRowSeparator)
                .frame(height: WFMetrics.divider)
                .frame(maxWidth: .infinity)
            Text("以下 \(count) 段尚未进入纪要")
                .font(WFType.caption).foregroundStyle(WFColors.tertiaryText)
                .fixedSize()
            Rectangle().fill(WFColors.listRowSeparator)
                .frame(height: WFMetrics.divider)
                .frame(maxWidth: .infinity)
        }
        .padding(.horizontal, WFSpace.md)
        .padding(.vertical, WFSpace.sm)
    }

    // MARK: - 右栏：滚动纪要

    private func minutesColumn(_ meeting: MeetingRecord) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: WFSpace.sm) {
                Text("滚动纪要").font(WFType.sectionSemibold)
                Spacer(minLength: WFSpace.sm)
                if store.updatingMinutes && store.minutesPreviewID == meeting.id {
                    Button("停止") { store.cancelMinutes() }.controlSize(.small)
                }
                if !(store.updatingMinutes && store.minutesPreviewID == meeting.id) {
                    Button(editingMinutes ? "完成" : "编辑") {
                        editingMinutes.toggle()
                    }
                    .controlSize(.small)
                    .accessibilityIdentifier("meeting.edit-minutes")
                    .workflowActionAnchor("meeting.edit-minutes")
                    .help(editingMinutes ? "结束编辑，回到渲染视图" : "编辑 Markdown 源码")
                }
                Button(store.updatingMinutes ? "AI 编写中…" : "AI 编写纪要") {
                    store.updateMinutesNow()
                }
                .controlSize(.small)
                .disabled(!store.canGenerateMinutes(for: meeting))
                .accessibilityIdentifier("meeting.generate-minutes")
                .help("根据全部已定稿对话重新编写完整纪要；生成期间暂停定时任务，完成后重新计时 30 分钟")
                .background(GeometryReader { geometry in
                    Color.clear.preference(key: MeetingMinutesButtonFrameKey.self,
                        value: geometry.frame(in: .named("meeting-minutes-workspace")))
                })
            }
            .padding(.horizontal, WFSpace.md)
            .frame(height: MeetingMetrics.columnHeaderHeight)
            Divider()
            if store.updatingMinutes && store.minutesPreviewID == meeting.id {
                AIStreamingTextView(text: store.minutesPreview, status: store.minutesStatus)
            } else if editingMinutes {
                minutesEditor(meeting)
            } else {
                minutesRendered(meeting)
            }
            Divider()
            minutesFooter(meeting)
        }
        // AI 重新编写完成（或被停止）后回到渲染视图，让新纪要以成稿形式出现。
        .onChange(of: store.updatingMinutes) { _, updating in
            if !updating { editingMinutes = false }
        }
        // 切换会议时退出编辑态，避免把上一场会议的编辑框带给下一场。
        .onChange(of: store.selected?.id) { _, _ in
            editingMinutes = false
        }
    }

    /// 纪要展示：Markdown 渲染成标题/列表/代码块富文本，与 AI 回复同一渲染器
    /// （连续选区、段落排版）。外层 ScrollView 负责滚动——AIMessageContent
    /// 自适应高度，不能再套内部滚动。
    private func minutesRendered(_ meeting: MeetingRecord) -> some View {
        Group {
            if meeting.minutes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                VStack(alignment: .leading, spacing: WFSpace.sm) {
                    Text("还没有纪要。").font(WFType.body).foregroundStyle(WFColors.secondaryText)
                    Text("点击「AI 编写纪要」根据对话生成，或点「编辑」手动记录。")
                        .font(WFType.supporting).foregroundStyle(WFColors.tertiaryText)
                }
                .padding(WFSpace.md)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                ScrollView {
                    AIMessageContent(text: meeting.minutes)
                        .padding(WFSpace.md)
                }
                .background { WorkfollowReadingSurface() }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// 表头右侧：自动模式下报「更新于 hh:mm」，手动接管后改成说明状态。
    /// 两者互斥——手动接管后 `minutesUpdatedAt` 停在接管前的时刻，再报它就没有意义了。
    private func minutesHeaderTrailing(_ meeting: MeetingRecord) -> String? {
        if meeting.minutesIsManual { return "已手动编辑" }
        return meeting.minutesUpdatedAt.map {
            "更新于 \($0.formatted(.dateTime.hour().minute().locale(.appDate)))"
        }
    }

    /// 纪要源码编辑器（「编辑」模式下才出现；默认是 Markdown 渲染展示）。
    ///
    /// 自己就是一块 `TextEditor`，所以**外面不要再套 `ScrollView`**——两者都带滚动条，
    /// 套起来会出现「外层滚不动、内层滚到头」的夹层手感。渲染视图负责成稿展示，
    /// 编辑视图负责改源码，两者共用同一份 minutes 存储。
    private func minutesEditor(_ meeting: MeetingRecord) -> some View {
        ZStack(alignment: .topLeading) {
            // `LiveTextEditor` 负责回传实时空态：输入法的拼音还没上屏时，
            // 绑定仍是空的，占位文案不能压在组合串下面等提交。
            LiveTextEditor(text: Binding(
                get: { store.selected?.minutes ?? "" },
                set: { store.editMinutes($0) }
            ),
            font: .systemFont(ofSize: 14),
            accessibilityLabel: "会议纪要",
            onLiveTextIsEmptyChange: { minutesEditorIsEmpty = $0 })
            // 与同页的转写区、笔记页、任务详情页、摘要正文统一：铺同一层正文
            // 阅读面。原来这里是不透明底，同一页里会出现两种白。
            .background { WorkfollowReadingSurface() }
            if meeting.minutes.isEmpty && minutesEditorIsEmpty {
                Text("有定稿文字后，点击“AI 编写纪要”；录音中每 30 分钟自动编写，也可以直接在这里写。")
                    .font(WFType.body).foregroundStyle(WFColors.tertiaryText)
                    .padding(.top, WFSpace.sm)
                    .padding(.leading, WFSpace.xs)
                    .allowsHitTesting(false)
                    .livePlaceholderProbe("meeting.minutes.placeholder")
            }
        }
        .padding(WFSpace.sm)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Both generation triggers consume the full finalized transcript and share one slot.
    private func minutesFooter(_ meeting: MeetingRecord) -> some View {
        HStack(spacing: WFSpace.sm) {
            Button("提取待办") {
                aiTaskRequest = environment.aiTaskRequest(for: store.selected ?? meeting)
            }
            .controlSize(.small)
            .guideTourAnchor("meeting.extract")
            .disabled(meeting.minutes.isEmpty && meeting.transcript.isEmpty)
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(meeting.minutes, forType: .string)
            } label: { Image(systemName: "doc.on.doc") }
            .controlSize(.small)
            .disabled(meeting.minutes.isEmpty)
            .hoverTip("复制纪要").accessibilityLabel("复制纪要")
            Spacer(minLength: WFSpace.sm)
            if meeting.minutesIsManual {
                Text("自动编写已暂停").font(WFType.caption).foregroundStyle(WFColors.secondaryText).lineLimit(1)
            } else if store.recordingID == meeting.id {
                Text("每 30 分钟自动编写").font(WFType.caption).foregroundStyle(WFColors.secondaryText).lineLimit(1)
            } else if let updated = minutesHeaderTrailing(meeting) {
                Text(updated).font(WFType.caption).foregroundStyle(WFColors.secondaryText).lineLimit(1)
            }
        }
        .padding(.horizontal, WFSpace.md)
        .frame(height: MeetingMetrics.columnFooterHeight)
    }

    // MARK: - 共用小件

    /// 两栏各自的表头：标题在左、进度在右，30pt。
    ///
    /// **不加底色。** 试过 `WFColors.secondarySurface`，两处都不成立，已回退：
    /// ① 它是 `NSColor.controlBackgroundColor`，浅色外观下解出来就是**纯白**，
    ///    和 `content` 的白底没有明度差——实测表头带像素 `(255,255,255)`，等于没加；
    /// ② 全项目没有任何一页给表头带填色（侧栏/任务管理面板的 `sectionHeader` 都是
    ///    纯文字 + 内边距），加了反而和自家不一致；
    /// ③ 而且这一条本来就是我的误判——表头下面**已经有** `Divider()`（实测表头带
    ///    下沿 y=212 处有一条 1px 灰线），并不「与正文糊在一起」。
    private func columnHeader(_ title: String, trailing: String? = nil) -> some View {
        HStack(spacing: WFSpace.sm) {
            Text(title).font(WFType.sectionSemibold)
            if let trailing {
                Text(trailing)
                    .font(WFType.caption).foregroundStyle(WFColors.secondaryText)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, WFSpace.md)
        .frame(height: MeetingMetrics.columnHeaderHeight)
    }

    private func timestamp(_ offset: TimeInterval) -> String {
        let total = Int(offset)
        return "\(total / 60):\(String(format: "%02d", total % 60))"
    }


}

private struct MeetingListRow: View {
    let meeting: MeetingRecord
    let selected: Bool
    let recording: Bool
    let canDelete: Bool
    let onSelect: () -> Void
    let onDelete: () -> Void
    @State private var hovered = false

    var body: some View {
        let displayTitle = meeting.title.isEmpty ? "未命名会议" : meeting.title
        HStack(spacing: 0) {
            Button(action: onSelect) {
                VStack(alignment: .leading, spacing: WFSpace.xs) {
                    Text(displayTitle)
                        .font(WFType.listTitleMedium)
                        .foregroundStyle(WFColors.text)
                        .lineLimit(1)
                    HStack(spacing: WFSpace.sm) {
                        Text(meeting.createdAt.formatted(
                            .dateTime.month().day().hour().minute().locale(.appDate)))
                            .font(WFType.listMeta).foregroundStyle(WFColors.secondaryText)
                        if recording {
                            Label("录音中", systemImage: "record.circle")
                                .font(WFType.listMeta).foregroundStyle(WFColors.danger)
                        }
                        Spacer(minLength: 0)
                    }
                }
                .padding(.horizontal, WFSpace.md)
                .padding(.vertical, WFMetrics.rowVerticalPadding)
                .frame(minHeight: WFMetrics.rowHeight, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .hidesSystemFocusEffect()
            .accessibilityIdentifier("meeting.history.\(meeting.id)")
            Button(action: onDelete) {
                Image(systemName: "trash")
                    .font(WFType.supporting)
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .hidesSystemFocusEffect()
            .foregroundStyle(WFColors.secondaryText)
            .disabled(!canDelete)
            .opacity(hovered ? (canDelete ? 1 : 0.4) : 0)
            .allowsHitTesting(hovered)
            .accessibilityHidden(!hovered)
            .accessibilityLabel("删除会议记录：\(displayTitle)")
            .hoverTip(canDelete ? "删除会议记录" : "请结束录音及转写后再删除")
            .padding(.trailing, WFSpace.md)
        }
        .contentShape(Rectangle())
        .rowHoverBackground(selected: selected, onHoverChanged: { hovered = $0 })
        .overlay(alignment: .bottom) {
            if !selected {
                ListRowDivider(leading: ListRowMetrics.notesDividerLeading,
                               trailing: ListRowMetrics.notesDividerLeading)
            }
        }
    }
}

/// 对话记录贴底跟随的两个量：内容底边在滚动区坐标里的位置，和视口高度。
/// 相减小于阈值即视为贴底（见 `MeetingWorkspaceView.transcriptColumn`）。
private struct TranscriptBottomKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

private struct TranscriptViewportKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}
