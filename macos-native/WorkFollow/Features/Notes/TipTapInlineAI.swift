import Combine
import Foundation

@MainActor
final class TipTapInlineAI {
    private struct Request {
        let id: Int
        let version: TipTapAIEditorVersion
    }

    private struct Turn {
        let request: Request
        let model: NoteAIConversationModel
        let conversation: AIConversationModel
        let target: AISelectionTarget
        let generate: AIConversationModel.Generate
        let answerID: UUID
        let answerIndex: Int
    }

    private weak var editor: TipTapNoteWebView?
    private var request: Request?
    private var turn: Turn?
    private var observation: AnyCancellable?
    private var lastMessage: AIConversationMessage?
    private var takingResult = false

    init(editor: TipTapNoteWebView) { self.editor = editor }

    func begin(_ packet: [String: Any], using makeGenerator: (AIConversationModel) -> AIConversationModel.Generate) {
        guard let editor, let id = packet["request"] as? Int, let version = TipTapAIEditorVersion(packet: packet),
              let raw = packet["intent"] as? String, let preset = AIConversationPreset(rawValue: raw == "extract" ? "checklist" : raw),
              let target = AISelectionTarget(editor: editor, packet: packet), !editor.commandState.value.source else { return }
        reset()
        let request = Request(id: id, version: version)
        self.request = request
        let model = NoteAIConversationStore.shared.model(for: version.noteID)
        let generate = makeGenerator(model.conversation)
        guard !model.isRunning else {
            send(request, state: "failed", message: "这篇笔记已有回复在生成，可到右侧对话查看。")
            return
        }
        model.backToCurrent()
        guard let answer = model.askSelection(preset, target: target, includeDraft: false, using: generate) else { return }
        follow(request, model: model, target: target, generate: generate, answer: answer)
    }

    func act(_ packet: [String: Any]) {
        guard let editor, let request, packet["request"] as? Int == request.id,
              packet["token"] as? String == request.version.token, editor.activeToken == request.version.token,
              let action = packet["action"] as? String else { return }
        if action == "dismiss" { reset(); return }
        if action == "transfer" {
            let model = NoteAIConversationStore.shared.model(for: request.version.noteID)
            if let turn, turn.conversation !== model.conversation {
                model.viewHistory(turn.conversation.record.id)
            } else {
                model.backToCurrent()
            }
            reset()
            editor.onOpenWritingConversation?()
            return
        }
        guard !takingResult, let turn, let message = answer(in: turn.conversation.record, for: turn) else { return }
        let result = writing(in: message)
        switch action {
        case "stop":
            if message.state == .generating, turn.conversation.record.messages.last?.id == message.id { turn.model.stop() }
        case "regenerate":
            guard request.version.matches(editor), !editor.commandState.value.source else {
                send(request, state: "stale", text: result ?? message.text)
                return
            }
            guard turn.model.conversation === turn.conversation, !turn.model.isRunning else {
                let isCurrent = turn.model.conversation === turn.conversation
                send(request, state: message.state.rawValue, text: result ?? message.text,
                     message: isCurrent ? "已有回复在生成，请稍后重试。" : "这轮对话已归档。",
                     canApply: result != nil, canRetry: isCurrent)
                return
            }
            turn.model.retry(messageID: message.id, using: turn.generate)
            guard let answer = turn.conversation.record.messages.last?.id, answer != message.id else { return }
            follow(request, model: turn.model, target: turn.target, generate: turn.generate, answer: answer)
        case "replace", "insert":
            guard message.state == .complete, let text = result else { return }
            guard request.version.matches(editor) else {
                send(request, state: "stale", text: text)
                return
            }
            takingResult = true
            let inserting = action == "insert"
            _Concurrency.Task {
                let applied = await turn.target.applyAsync(text, inserting: inserting)
                if applied {
                    turn.model.consumeSelectionTarget(for: message)
                    turn.model.noteLastWrite(target: turn.target, kind: inserting ? "插入" : "替换")
                }
                guard self.request?.id == request.id, self.request?.version == request.version else { return }
                takingResult = false
                if applied {
                    send(request, state: "applied")
                    reset()
                } else {
                    send(request, state: "stale", text: text, message: "选区已变化，请重新选中文字。")
                }
            }
        default: break
        }
    }

    func reset() {
        observation = nil
        request = nil
        turn = nil
        lastMessage = nil
        takingResult = false
    }

    private func follow(_ request: Request, model: NoteAIConversationModel, target: AISelectionTarget,
                        generate: @escaping AIConversationModel.Generate, answer: UUID) {
        observation = nil
        let conversation = model.conversation
        let index = conversation.record.messages.count - 1
        let turn = Turn(request: request, model: model, conversation: conversation, target: target,
                        generate: generate, answerID: answer, answerIndex: index)
        self.turn = turn
        lastMessage = nil
        observation = conversation.$record.sink { [weak self] record in
            guard let self, let turn = self.turn, let message = self.answer(in: record, for: turn),
                  self.lastMessage != message else { return }
            self.lastMessage = message
            let result = self.writing(in: message)
            self.send(turn.request, state: message.state.rawValue, text: result ?? message.text,
                      message: message.error, canApply: result != nil, canRetry: true)
        }
    }

    private func answer(in record: AIConversationRecord, for turn: Turn) -> AIConversationMessage? {
        guard record.messages.indices.contains(turn.answerIndex) else { return nil }
        let value = record.messages[turn.answerIndex]
        return value.id == turn.answerID ? value : nil
    }

    private func writing(in message: AIConversationMessage) -> String? {
        message.artifacts?.first(where: { $0.kind == .writing && !$0.content.isEmpty })?.content
    }

    private func send(_ request: Request, state: String, text: String = "", message: String? = nil,
                      canApply: Bool = false, canRetry: Bool = false) {
        guard let editor, editor.activeToken == request.version.token else { return }
        editor.sendInlineWritingState(["request": request.id, "token": request.version.token, "state": state, "text": text,
                                       "message": message ?? "", "canApply": canApply, "canRetry": canRetry])
    }
}
