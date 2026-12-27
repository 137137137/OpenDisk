import XCTest

#if DEBUG
@MainActor
final class OpenDiskUITests: XCTestCase {
    private func withFixture(
        pause: Bool = false, chartStyle: String = "rings", _ test: (XCUIApplication, URL) throws -> Void
    ) throws {
        continueAfterFailure = false
        let id = UUID().uuidString
        let manager = FileManager.default
        let root = manager.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("OpenDiskUITests-\(id)", isDirectory: true)
        try manager.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: root) }
        try manager.createDirectory(at: root.appendingPathComponent("Projects"), withIntermediateDirectories: false)
        try Data(repeating: 1, count: 262144).write(to: root.appendingPathComponent("large.bin"))
        try Data(repeating: 2, count: 65536).write(to: root.appendingPathComponent("notes.txt"))
        try Data(repeating: 3, count: 8192).write(to: root.appendingPathComponent("Projects/needle.txt"))

        let app = XCUIApplication()
        app.launchEnvironment["OPENDISK_UI_TEST_ID"] = id
        app.launchEnvironment["OPENDISK_UI_TEST_ROOT"] = root.path
        app.launchEnvironment["OPENDISK_PAUSE_FIRST_SCAN"] = pause ? "1" : "0"
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-inspector_visible", "YES"]
        app.launchArguments += ["-chart_style", chartStyle]
        app.launch()
        defer { app.terminate() }
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 30))
        XCTAssertTrue(row(pause ? "Pending" : "large.bin", in: app).waitForExistence(timeout: 15))
        try test(app, root)
    }

    private func row(_ name: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: "analysis.row.\(name)").firstMatch
    }

    private func collectLargest(in app: XCUIApplication) {
        app.typeKey(.downArrow, modifierFlags: [])
        app.typeKey(.delete, modifierFlags: .command)
        XCTAssertTrue(app.buttons["collector.delete"].waitForExistence(timeout: 5))
        XCTAssertTrue(row("large.bin", in: app).waitForNonExistence(timeout: 5))
    }

    func testWindowShowsScannedFixture() throws {
        try withFixture { app, _ in
            XCTAssertTrue(self.row("Projects", in: app).exists)
            XCTAssertTrue(self.row("notes.txt", in: app).exists)
            XCTAssertFalse(self.row("needle.txt", in: app).exists)
        }
    }

    func testNavigateAndReturn() throws {
        try withFixture { app, _ in
            self.row("Projects", in: app).doubleClick()
            XCTAssertTrue(self.row("needle.txt", in: app).waitForExistence(timeout: 5))
            app.descendants(matching: .any).matching(identifier: "analysis.back").firstMatch.click()
            XCTAssertTrue(self.row("Projects", in: app).waitForExistence(timeout: 5))
        }
    }

    func testTreemapFollowsFolderNavigation() throws {
        try withFixture(chartStyle: "treemap") { app, _ in
            let map = app.descendants(matching: .any).matching(identifier: "analysis.treemap").firstMatch
            XCTAssertTrue(map.waitForExistence(timeout: 5))
            let up = app.buttons["treemap.up"]
            XCTAssertFalse(up.exists)
            self.row("Projects", in: app).doubleClick()
            XCTAssertTrue(self.row("needle.txt", in: app).waitForExistence(timeout: 5))
            XCTAssertTrue(up.waitForExistence(timeout: 5))
            up.click()
            XCTAssertTrue(self.row("Projects", in: app).waitForExistence(timeout: 5))
            XCTAssertTrue(up.waitForNonExistence(timeout: 5))
        }
    }

    func testSearchAndClear() throws {
        try withFixture { app, _ in
            app.typeKey("f", modifierFlags: .command)
            let search = app.searchFields.firstMatch
            XCTAssertTrue(search.waitForExistence(timeout: 5))
            search.click()
            search.typeText("needle")
            XCTAssertTrue(self.row("needle.txt", in: app).waitForExistence(timeout: 5))
            XCTAssertFalse(self.row("large.bin", in: app).exists)
            search.typeKey("a", modifierFlags: .command)
            search.typeKey(.delete, modifierFlags: [])
            XCTAssertTrue(self.row("large.bin", in: app).waitForExistence(timeout: 5))
        }
    }

    func testExtendKeyboardSelection() throws {
        try withFixture { app, _ in
            app.typeKey(.downArrow, modifierFlags: [])
            app.typeKey(.downArrow, modifierFlags: .shift)
            app.typeKey(.delete, modifierFlags: .command)
            XCTAssertTrue(app.buttons["collector.delete"].waitForExistence(timeout: 5))
            XCTAssertTrue(self.row("notes.txt", in: app).waitForNonExistence(timeout: 5))
            XCTAssertFalse(self.row("large.bin", in: app).exists)
            XCTAssertTrue(self.row("Projects", in: app).exists)
        }
    }

    func testAddAndRemoveFromCollector() throws {
        try withFixture { app, _ in
            self.collectLargest(in: app)
            app.buttons["collector.delete"].hover()
            let remove = app.buttons["collector.remove.large.bin"]
            XCTAssertTrue(remove.waitForExistence(timeout: 5))
            remove.click()
            XCTAssertTrue(self.row("large.bin", in: app).waitForExistence(timeout: 5))
            XCTAssertFalse(app.buttons["collector.delete"].exists)
        }
    }

    func testReversingShiftSelectionCollectsOnlyTheFirstFile() throws {
        try withFixture { app, _ in
            app.typeKey(.downArrow, modifierFlags: [])
            app.typeKey(.downArrow, modifierFlags: .shift)
            app.typeKey(.upArrow, modifierFlags: .shift)
            app.typeKey(.delete, modifierFlags: .command)
            XCTAssertTrue(self.row("large.bin", in: app).waitForNonExistence(timeout: 5))
            XCTAssertTrue(self.row("notes.txt", in: app).exists)
            app.typeKey("l", modifierFlags: [.command, .option])
            XCTAssertTrue(app.buttons["collector.remove.large.bin"].waitForExistence(timeout: 5))
            XCTAssertFalse(app.buttons["collector.remove.notes.txt"].exists)
        }
    }

    func testFailedTrashRemainsReviewable() throws {
        try withFixture { app, root in
            self.collectLargest(in: app)
            app.buttons["collector.delete"].click()
            let trash = app.windows.buttons["Move to Trash"].firstMatch
            XCTAssertTrue(trash.waitForExistence(timeout: 5))
            trash.click()
            let detail = app.descendants(matching: .any).matching(identifier: "collector.failure.large.bin").firstMatch
            XCTAssertTrue(detail.waitForExistence(timeout: 8))
            XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("large.bin").path))
            app.typeKey("l", modifierFlags: [.command, .option])
            XCTAssertTrue(detail.waitForNonExistence(timeout: 5))
            app.buttons["collector.review"].click()
            XCTAssertTrue(detail.waitForExistence(timeout: 5))
            app.buttons["collector.remove.large.bin"].click()
            XCTAssertTrue(detail.waitForNonExistence(timeout: 5))
        }
    }

    func testUndoCollection() throws {
        try withFixture { app, _ in
            self.collectLargest(in: app)
            app.typeKey("z", modifierFlags: .command)
            XCTAssertTrue(self.row("large.bin", in: app).waitForExistence(timeout: 5))
            XCTAssertFalse(app.buttons["collector.delete"].exists)
        }
    }

    func testCancelDeletionKeepsSelectionAndFile() throws {
        try withFixture { app, root in
            self.collectLargest(in: app)
            app.buttons["collector.delete"].click()
            let cancel = app.windows.buttons["Cancel"].firstMatch
            XCTAssertTrue(cancel.waitForExistence(timeout: 5))
            cancel.click()
            XCTAssertTrue(cancel.waitForNonExistence(timeout: 5))
            XCTAssertTrue(app.buttons["collector.delete"].exists)
            XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("large.bin").path))
            app.typeKey("z", modifierFlags: .command)
            XCTAssertTrue(self.row("large.bin", in: app).waitForExistence(timeout: 5))
        }
    }

    func testRefreshCancelsAndReplacesActiveScan() throws {
        try withFixture(pause: true) { app, _ in
            app.buttons["analysis.refresh"].click()
            XCTAssertTrue(self.row("large.bin", in: app).waitForExistence(timeout: 10))
            XCTAssertFalse(self.row("Pending", in: app).exists)
        }
    }
}
#endif
