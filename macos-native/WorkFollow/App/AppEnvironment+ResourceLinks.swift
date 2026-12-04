import AppKit

extension AppEnvironment {
    @discardableResult
    func revealFloatingNote(_ id: UUID, query: String = "", blockID: UUID? = nil,
                            recordVisit: Bool = true) -> Bool {
        let opened = FloatingNoteWindowController.shared.revealSearchMatch(
            SearchRevealRequest(targetID: id, query: query.trimmingCharacters(in: .whitespacesAndNewlines), blockID: blockID),
            in: self)
        if opened, recordVisit {
            notesWorkspace.visitHistory.select(id)
            if let blockID { notesWorkspace.visitHistory.locate(blockID, in: id) }
        }
        return opened
    }

    func moveNoteVisit(by offset: Int) {
        let cameFromFloatingNote = NSApp.keyWindow is FloatingEditorPanel
        notesWorkspace.moveVisit(by: offset) { [self] visit in
            if revealFloatingNote(visit.noteID, blockID: visit.blockID, recordVisit: false) { return true }
            if navigation.destination != .notes { navigate(to: .notes) }
            if cameFromFloatingNote {
                if let window = visibleTipTapNoteEditor?.window { window.makeKeyAndOrderFront(nil) }
                else { NativeMainWindowPresenter.activate() }
            }
            return false
        }
    }

    private func noteTarget(of link: NativeResourceLink) -> UUID? {
        switch link {
        case .note(let id): return id
        case .task(let id) where taskWorkspace.task(for: id)?.isNoteTask == true: return id
        default: return nil
        }
    }

    func isFloatingNoteLink(_ url: URL) -> Bool {
        guard let link = NativeResourceLink(url: url), let id = noteTarget(of: link) else { return false }
        return floatingTipTapEditors[id] != nil
    }

    /// Returns true for recognized local links, including unavailable targets,
    /// so an internal link never falls back to opening an unrelated URL handler.
    @discardableResult
    func openResourceLink(_ url: URL) -> Bool {
        if let destination = TaskWidgetLink.destination(for: url) {
            if destination == .quickAdd {
                widgetQuickAdd.present()
                return true
            }
            navigation.taskSelectionToPreserveOnNextNavigation = nil
            taskWorkspace.activeList = nil
            taskWorkspace.activeTag = nil
            taskWorkspace.openFilter(nil)
            taskWorkspace.clearBulkSelection()
            taskWorkspace.select(nil)
            switch destination {
            case .today: navigate(to: .today)
            case .weekPlan:
                weeklyPlanning.goCurrent()
                weeklyPlanning.listName = nil
                navigation.calendarRevealRequest = weeklyPlanning.weekStart
                navigate(to: .calendar)
            case .quickAdd: break // Presented independently above.
            case .countdowns: navigate(to: .countdown)
            }
            return true
        }
        if let action = WelcomeGuide.Action(url: url) {
            return openGuideAction(action)
        }
        guard let link = NativeResourceLink(url: url) else { return false }
        if let reference = CalendarTaskReference(url: url) {
            if !openCalendarTask(reference) { feedback.show(FeedbackEvent(kind: .error, message: "该周期已不可用")) }
            return true
        }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let blockID = items.first(where: { $0.name == "block" })?.value.flatMap(UUID.init(uuidString:))
        let query = items.first(where: { $0.name == "match" })?.value ?? ""
        if let id = noteTarget(of: link), revealFloatingNote(id, query: query, blockID: blockID) { return true }
        if !NativeResourceLinkRouter.open(link, tasks: taskWorkspace, notes: notesWorkspace, navigation: navigation, meetings: meetingStore) {
            feedback.show(FeedbackEvent(kind: .error, message: "链接目标不存在或已不可用"))
        } else if !items.isEmpty {
            switch link {
            case .task(let id):
                if taskWorkspace.task(for: id)?.isNoteTask == true {
                    notesWorkspace.requestSearchReveal(noteID: id, query: query, blockID: blockID)
                } else { taskWorkspace.requestSearchReveal(taskID: id, query: query, blockID: blockID) }
            case .note(let id):
                notesWorkspace.requestSearchReveal(noteID: id, query: query, blockID: blockID)
            case .meeting(let id):
                if let line = items.first(where: { $0.name == "line" })?.value.flatMap(UUID.init(uuidString:)) {
                    meetingStore.revealTranscript(meetingID: id, lineID: line)
                }
            }
        }
        return true
    }
}
