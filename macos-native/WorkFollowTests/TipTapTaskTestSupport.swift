import AppKit
import SwiftUI
import WebKit
import XCTest
@testable import WorkFollow

@MainActor
enum TipTapTaskTestSupport {
    static func compactBody(_ document: NativeDocument) throws -> NativeDocument {
        NativeDocument(blocks: document.blocks, noteBlocks: try LegacyQuillToTipTapMigrator.compactDocument(document))
    }

    static func editors(in view: NSView) -> [TipTapCompactWebView] {
        if let editor = view as? TipTapCompactWebView { return [editor] }
        return view.subviews.flatMap { editors(in: $0) }
    }

    static func editor(in host: NSView, id: UUID? = nil, readOnly: Bool? = nil) throws -> TipTapCompactWebView {
        let matching = { (editor: TipTapCompactWebView) in
            editor.presentedID != nil && (id == nil || editor.presentedID == id)
                && (readOnly == nil || editor.isReadOnly == readOnly)
        }
        try wait("TipTap 正文未完成加载") { editors(in: host).contains(where: matching) }
        return try XCTUnwrap(editors(in: host).first(where: matching))
    }

    static func loadedEditor(in host: NSView, id: UUID) async throws -> TipTapCompactWebView {
        try await TipTapCompactTestSupport.wait("TipTap 正文未完成加载") {
            editors(in: host).contains { $0.presentedID == id }
        }
        return try XCTUnwrap(editors(in: host).first { $0.presentedID == id })
    }

    static func open(_ document: NativeDocument, id: UUID = UUID(),
                     width: CGFloat = 760, height: CGFloat = 620,
                     onChange: @escaping (NativeDocument) -> Void = { _ in }) async throws -> (TipTapCompactWebView, NSWindow) {
        let editor = TipTapCompactWebView(directory: NativePreviewRepository.directory, label: "测试正文")
        let window = InspectorPanelTestSupport.ownerWindow(for: editor, width: width, height: height)
        editor.onChange = onChange
        display(document, id: id, in: editor)
        do {
            try await TipTapCompactTestSupport.wait("TipTap 正文未完成加载") { editor.presentedID == id }
            return (editor, window)
        } catch {
            window.close()
            throw error
        }
    }

    static func display(_ document: NativeDocument, id: UUID, in editor: TipTapCompactWebView) {
        editor.display(.init(id: id, document: document, options: .init(), dark: false, readOnly: false,
                             dismissOnEscape: false, titleHandoff: false))
    }

    static func selectionTarget(_ editor: TipTapCompactWebView, text: String) async throws -> AISelectionTarget {
        let range = (editor.document.plainText as NSString).range(of: text)
        XCTAssertNotEqual(range.location, NSNotFound)
        try select(editor, range)
        let value = try await editor.call("aiSelectionSnapshot")
        return try XCTUnwrap(AISelectionTarget(editor: editor, packet: try XCTUnwrap(value as? [String: Any])))
    }

    static func wait(_ message: String, timeout: TimeInterval = 8, _ condition: () -> Bool) throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else {
                throw NSError(domain: "TipTapTaskEditorTests", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
    }

    @discardableResult
    static func run(_ editor: WKWebView, _ source: String,
                    arguments: [String: Any] = [:]) throws -> Any? {
        var reply: Result<Any, Error>?
        editor.callAsyncJavaScript(source, arguments: arguments, in: nil, in: .page) { reply = $0 }
        try wait("TipTap WebKit 调用超时") { reply != nil }
        do { return try XCTUnwrap(reply).get() }
        catch {
            let failure = error as NSError
            guard let message = failure.userInfo["WKJavaScriptExceptionMessage"] as? String else { throw error }
            throw NSError(domain: failure.domain, code: failure.code,
                          userInfo: [NSLocalizedDescriptionKey: message])
        }
    }

    @discardableResult
    static func script(_ editor: WKWebView, _ source: String) throws -> Any? {
        try run(editor, "return (" + source + ");")
    }

    @discardableResult
    static func command(_ editor: TipTapCompactWebView, _ name: String, _ payload: [String: Any] = [:]) throws -> Any? {
        try run(editor, """
            const e = document.querySelector('.note-body').editor;
            if (name === 'insertText') {
              e.view.dispatch(e.state.tr.insertText(payload.text));
              return true;
            }
            return window.tipTapNotes.command({name, token, ...payload});
            """, arguments: ["name": name, "payload": payload, "token": try XCTUnwrap(editor.activeToken)])
    }

    static func select(_ editor: TipTapCompactWebView, _ range: NSRange) throws {
        _ = try run(editor, """
            const e = document.querySelector('.note-body').editor;
            return e.commands.setTextSelection({from: from + 1, to: to + 1});
            """, arguments: ["from": range.location, "to": NSMaxRange(range)])
    }

    static func range(_ editor: TipTapCompactWebView) throws -> NSRange {
        let values = try XCTUnwrap(script(editor, """
            (() => {
              const {from,to} = document.querySelector('.note-body').editor.state.selection;
              return [from - 1, to - from];
            })()
            """) as? [Int])
        return NSRange(location: values[0], length: values[1])
    }

    static func inputClient(_ editor: TipTapCompactWebView) throws -> any NSTextInputClient {
        editor.focusEditor()
        try command(editor, "focus")
        if let responder = editor.window?.firstResponder as? NSView, responder.isDescendant(of: editor),
           let client = responder as? any NSTextInputClient { return client }
        func find(_ root: NSView) -> (any NSTextInputClient)? {
            if let client = root as? any NSTextInputClient { return client }
            return root.subviews.lazy.compactMap(find).first
        }
        return try XCTUnwrap(find(editor))
    }

    static func isFocused(_ editor: TipTapCompactWebView) -> Bool {
        guard let responder = editor.window?.firstResponder as? NSView else { return false }
        return responder === editor || responder.isDescendant(of: editor)
    }
}

extension TipTapCompactWebView {
    var documentIdentity: UUID? { presentedID }
    var document: NativeDocument { presentedDocument ?? .empty }
    var isReadOnly: Bool { !permitsEditing }
    var isDocumentReady: Bool { presentedID != nil }
}

struct TaskRelationTestEditor: View {
    @ObservedObject var workspace: TaskWorkspaceModel
    let id: UUID
    let handle: TipTapCompactHandle
    var readOnly = false
    var floating = true
    var taskActions: TaskEditorHostActions?

    var body: some View {
        if let task = workspace.task(for: id) {
            TipTapCompactEditorView(documentID: id, document: task.document, options: .task(task, floating: floating, aiSelection: false),
                readOnly: readOnly, handle: handle, onDocumentChange: { _ = workspace.setDocument(id, $0) },
                taskActions: taskActions ?? .forTask(id, workspace: workspace, environment: nil, createChild: {}, openTags: {}, openRelation: {}))
        }
    }
}
