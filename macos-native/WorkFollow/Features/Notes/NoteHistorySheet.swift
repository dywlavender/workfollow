import SwiftUI

struct NoteHistorySheet: View {
    private enum Display: String, CaseIterable {
        case page = "原样排版", changes = "高亮变更"
    }

    private struct Comparison: Equatable {
        let selection: UUID?
        let display: Display
    }

    let noteID: UUID
    @EnvironmentObject private var environment: AppEnvironment
    @Environment(\.dismiss) private var dismiss
    @State private var revisions: [NoteRevision] = []
    @State private var selection: UUID?
    @State private var previewNote: Note?
    @State private var preview: TipTapNoteWebView?
    @State private var error: String?
    @State private var busy = false
    @State private var loaded = false
    @State private var display = Display.page
    @State private var differences: [NoteHistoryDifference]?

    private var selected: NoteRevision? { revisions.first { $0.id == selection } }

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                HStack {
                    Text("版本历史").font(WFType.detailTitle)
                    Spacer()
                    Button("保存快照") {
                        perform {
                            try await environment.saveNoteSnapshot(noteID, reason: .manual)
                            try await loadRevisions()
                            selection = revisions.first?.id
                        }
                    }
                    .controlSize(.small)
                    .disabled(busy)
                }
                if !revisions.isEmpty {
                    Picker("版本查看方式", selection: $display) {
                        ForEach(Display.allCases, id: \.self) { mode in Text(mode.rawValue).tag(mode) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                }
            }
            .padding(.horizontal, 18)
            .frame(height: 48)
            Divider()
            if let error {
                Label(error, systemImage: "exclamationmark.circle")
                    .font(WFType.caption).foregroundStyle(WFColors.secondaryText)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                Divider()
            }
            if !loaded {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if revisions.isEmpty {
                ContentUnavailableView("还没有版本", systemImage: "clock")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HStack(spacing: 0) {
                    List(selection: $selection) {
                        ForEach(Array(revisions.enumerated()), id: \.element.id) { index, revision in
                            timelineRow(revision, index: index).tag(revision.id)
                                .listRowInsets(EdgeInsets(top: 2, leading: 10, bottom: 2, trailing: 10))
                                .listRowBackground(
                                    RoundedRectangle(cornerRadius: 8)
                                        .fill(selection == revision.id ? WFColors.selection : .clear)
                                        .padding(.horizontal, 4)
                                )
                        }
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                    .tint(WFColors.accent.opacity(0.18))
                    .frame(width: 228)
                    Divider()
                    ZStack {
                        if let preview, let previewNote {
                            TipTapNoteEditor(webView: preview, note: previewNote, outline: false, readOnlyOverride: true)
                                .onAppear { preview.onIssue = { error = $0 } }
                                .opacity(display == .page ? 1 : 0)
                                .allowsHitTesting(display == .page)
                                .accessibilityHidden(display != .page)
                        } else if display == .page {
                            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                        if display == .changes { changesView }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider()
            HStack {
                Button("关闭", role: .cancel) { dismiss() }
                Spacer()
                if let selected {
                    Button("复制正文 Markdown") {
                        perform {
                            guard let preview else { throw TipTapNoteWebView.Failure.notOpen }
                            let token = try await preview.prepareExport(for: selected.id)
                            _ = try await preview.call("command", ["name": "copyMarkdown", "token": token])
                        }
                    }
                    Button("另存为新笔记") {
                        perform {
                            try await environment.copyNoteVersion(selected)
                            dismiss()
                        }
                    }
                    Button("恢复此版本") {
                        perform {
                            try await environment.restoreNoteVersion(selected)
                            dismiss()
                        }
                    }
                    .buttonStyle(.borderedProminent)
                }
            }.padding(14).disabled(busy)
        }
        .frame(minWidth: 770, minHeight: 490)
        .task {
            preview = environment.makeTipTapNoteEditor(commandState: TipTapNoteCommandState())
            defer { loaded = true }
            do { try await loadRevisions() }
            catch { self.error = error.localizedDescription }
        }
        .task(id: selection) { await loadPreview() }
        .task(id: Comparison(selection: selection, display: display)) { await loadComparison() }
        .onDisappear { preview?.onIssue = nil }
    }

    @ViewBuilder private var changesView: some View {
        if let differences {
            if differences.isEmpty {
                ContentUnavailableView("与当前版本正文一致", systemImage: "text.document")
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 14) {
                        Text("与当前版本比较").font(WFType.caption).foregroundStyle(WFColors.secondaryText)
                        ForEach(differences) { change in
                            VStack(spacing: 2) {
                                ForEach(Array(change.removed.enumerated()), id: \.offset) { index, text in
                                    changeRow(text, index: change.previousOffset + index + 1, inserted: false)
                                }
                                ForEach(Array(change.inserted.enumerated()), id: \.offset) { index, text in
                                    changeRow(text, index: change.currentOffset + index + 1, inserted: true)
                                }
                            }
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                        }
                    }.padding(16)
                }
            }
        } else {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func changeRow(_ text: String, index: Int, inserted: Bool) -> some View {
        let color: Color = inserted ? .green : .red
        return HStack(alignment: .top, spacing: 8) {
            Text("\(inserted ? "+" : "−") \(index)")
                .font(WFType.caption).monospacedDigit()
                .foregroundStyle(color)
                .frame(minWidth: 30, alignment: .leading)
            Text(text.isEmpty ? "空白段落" : text)
                .font(WFType.body).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(7)
        .background(color.opacity(0.12))
        .accessibilityLabel((inserted ? "新增 " : "删减 ") + text)
    }

    private func timelineRow(_ revision: NoteRevision, index: Int) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(revision.createdAt.formatted(.dateTime.year().month().day().hour().minute()))
                .font(WFType.supporting.weight(.medium))
                .monospacedDigit()
            HStack {
                Text(revision.reason.label)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(WFColors.quickAddIdleFill, in: Capsule())
                Spacer()
                Text(wordCountLabel(revision, index: index))
                    .monospacedDigit()
            }
            .font(WFType.caption).foregroundStyle(WFColors.secondaryText)
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 3)
    }

    private func wordCountLabel(_ revision: NoteRevision, index: Int) -> String {
        guard revisions.indices.contains(index + 1) else { return "\(revision.wordCount) 字" }
        let difference = revision.wordCount - revisions[index + 1].wordCount
        return (difference > 0 ? "+" : "") + "\(difference) 字"
    }

    private func loadRevisions() async throws {
        revisions = try await environment.noteHistoryStore.revisions(noteID: noteID)
        if selection == nil || selected == nil { selection = revisions.first?.id }
    }

    private func loadPreview() async {
        guard let revision = selected else { previewNote = nil; return }
        do {
            let root = try await environment.noteHistoryStore.document(at: revision)
            guard !_Concurrency.Task.isCancelled, selection == revision.id else { return }
            previewNote = Note(id: revision.id, title: revision.title, document: root.nativeBody(),
                               folder: NoteFolderTree.unfiledName, updatedAt: revision.createdAt)
        } catch {
            if !_Concurrency.Task.isCancelled { self.error = error.localizedDescription }
        }
    }

    private func loadComparison() async {
        guard display == .changes, let revision = selected else { return }
        differences = nil
        do {
            let historical = try await environment.noteHistoryStore.document(at: revision)
            let current = try await environment.currentNoteForComparison(noteID)
            let changes = await _Concurrency.Task.detached(priority: .userInitiated) {
                NoteHistoryDifference.compare(historical, current)
            }.value
            guard !_Concurrency.Task.isCancelled, selection == revision.id else { return }
            differences = changes
        } catch {
            if !_Concurrency.Task.isCancelled { self.error = error.localizedDescription }
        }
    }

    private func perform(_ operation: @escaping () async throws -> Void) {
        guard !busy else { return }
        busy = true
        error = nil
        _Concurrency.Task {
            defer { busy = false }
            do { try await operation() }
            catch { self.error = error.localizedDescription }
        }
    }
}
