import Foundation
import XCTest
@testable import WorkFollow

final class TaskSideEffectRoutingContractTests: XCTestCase {
    func testReminderRoutingConsumesCommittedChangesRatherThanUIRevisions() throws {
        let app = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("WorkFollow/App/AppEnvironment.swift")
        let source = try String(contentsOf: app, encoding: .utf8)
        if let revisionStart = source.range(of: "taskWorkspace.$revision"),
           let revisionEnd = source.range(of: ".store(in: &subscriptions)", range: revisionStart.upperBound..<source.endIndex) {
            XCTAssertFalse(source[revisionStart.lowerBound..<revisionEnd.lowerBound].contains("reminders.reconcile"),
                           "A UI invalidation must not restart reminder work")
        }
        XCTAssertNotNil(source.range(of: #"taskWorkspace\.taskChanges\s*\.reminderInvalidations\(\)"#,
                                     options: .regularExpression))
        let changesStart = try XCTUnwrap(source.range(of: "taskWorkspace.taskChanges.sink"))
        let changesEnd = try XCTUnwrap(source.range(of: "}.store(in: &subscriptions)",
            range: changesStart.upperBound..<source.endIndex))
        XCTAssertTrue(source[changesStart.lowerBound..<changesEnd.lowerBound]
            .contains("persistence.schedule(changes: changes)"))
    }
}
