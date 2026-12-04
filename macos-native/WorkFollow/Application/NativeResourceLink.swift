import AppKit

enum NativeResourceLink: Equatable {
    case task(UUID), note(UUID), meeting(UUID)

    init?(url: URL) {
        guard url.scheme?.lowercased() == "workfollow",
              url.pathComponents.count == 2,
              let id = UUID(uuidString: url.lastPathComponent) else { return nil }
        switch url.host?.lowercased() {
        case "task": self = .task(id)
        case "note": self = .note(id)
        case "meeting": self = .meeting(id)
        default: return nil
        }
    }

    var url: URL {
        switch self {
        case let .task(id): return URL(string: "workfollow://task/\(id.uuidString)")!
        case let .note(id): return URL(string: "workfollow://note/\(id.uuidString)")!
        case let .meeting(id): return URL(string: "workfollow://meeting/\(id.uuidString)")!
        }
    }

    static func noteSectionURL(noteID: UUID, headingID: UUID) -> URL {
        Self.note(noteID).url.appending(queryItems: [URLQueryItem(name: "block", value: headingID.uuidString)])
    }

    @MainActor
    static func copyURL(_ url: URL, to pasteboard: NSPasteboard = .general) -> Bool {
        let item = NSPasteboardItem()
        item.setString(url.absoluteString, forType: .string)
        item.setString(url.absoluteString, forType: .URL)
        pasteboard.clearContents()
        return pasteboard.writeObjects([item])
    }
}

@MainActor
enum NativeResourceLinkRouter {
    @discardableResult
    static func open(_ link: NativeResourceLink, tasks: TaskWorkspaceModel,
                     notes: NotesWorkspaceModel, navigation: AppNavigation, meetings: MeetingStore? = nil) -> Bool {
        switch link {
        case let .task(id):
            // Old task links keep pointing at the same row after the in-place
            // note conversion; follow that row into its current projection.
            if let task = tasks.task(for: id), task.isNoteTask {
                return open(.note(id), tasks: tasks, notes: notes, navigation: navigation, meetings: meetings)
            }
            guard let task = tasks.task(for: id), task.deletedAt == nil,
                  task.skippedAt == nil, !task.isConverted else { return false }
            if let parentID = task.parentID {
                guard let parent = tasks.task(for: parentID), parent.deletedAt == nil,
                      !parent.isConverted, parent.skippedAt == nil else { return false }
                if tasks.collapsedTaskIDs.contains(parentID) { tasks.toggleExpanded(parentID) }
            }
            tasks.activeList = nil
            tasks.activeTag = nil
            tasks.openFilter(nil)
            tasks.clearBulkSelection()
            let destination: NativeDestination = task.isClosed ? .completed : .allTasks
            navigation.taskSelectionToPreserveOnNextNavigation = navigation.destination == destination ? nil : id
            navigation.destination = destination
            tasks.select(id)
            notes.selectedID = nil
        case let .note(id):
            guard notes.notes.contains(where: { $0.id == id && $0.deletedAt == nil }) else { return false }
            navigation.taskSelectionToPreserveOnNextNavigation = nil
            navigation.destination = .notes
            tasks.select(nil)
            notes.reveal(id)
        case let .meeting(id):
            guard let meetings, meetings.meetings.contains(where: { $0.id == id }) else { return false }
            meetings.selectedID = id
            navigation.destination = .meetings
        }
        return true
    }
}

@MainActor
enum TaskLinkClipboard {
    static func copy(_ task: Task, to pasteboard: NSPasteboard = .general) -> Bool {
        guard task.deletedAt == nil, task.skippedAt == nil, !task.isConverted else { return false }
        return NativeResourceLink.copyURL(NativeResourceLink.task(task.id).url, to: pasteboard)
    }
}

/// URL delivery can precede the first scene's environment wiring on cold launch.
@MainActor
final class NativeResourceLinkReceiver {
    private var pending: [URL] = []
    private var route: ((URL) -> Bool)?
    private var activate: (() -> Void)?
    private var usesFloatingWindow: (URL) -> Bool = { _ in false }
    private var pendingActivation = false

    func configure(route: @escaping (URL) -> Bool, activate: (() -> Void)? = nil,
                   usesFloatingWindow: @escaping (URL) -> Bool = { _ in false }) {
        self.route = route
        self.activate = activate
        self.usesFloatingWindow = usesFloatingWindow
        if pendingActivation, let activate {
            pendingActivation = false
            activate()
        }
        let urls = pending
        pending.removeAll()
        receive(urls)
    }

    func receive(_ urls: [URL]) {
        guard let route else { pending += urls; return }
        for url in urls where route(url) {
            guard TaskWidgetLink.destination(for: url) != .quickAdd, !usesFloatingWindow(url) else { continue }
            if let activate { activate() } else { pendingActivation = true }
        }
    }
}
