import Foundation
import XCTest
@testable import KeepPasswordCore

final class AppGroupProbeTests: XCTestCase {
    func testNewRequestRequiresNewAcknowledgement() throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let app = AppGroupProbe(container: directory)
        let extensionProcess = AppGroupProbe(container: directory)

        XCTAssertEqual(try app.status(), .notStarted)
        XCTAssertThrowsError(try extensionProcess.acknowledge())
        try app.start()
        XCTAssertEqual(try app.status(), .waitingForExtension)
        try extensionProcess.acknowledge()
        XCTAssertEqual(try app.status(), .confirmed)

        try app.start()
        XCTAssertEqual(try app.status(), .waitingForExtension)
        try extensionProcess.acknowledge()
        XCTAssertEqual(try app.status(), .confirmed)
    }
}
