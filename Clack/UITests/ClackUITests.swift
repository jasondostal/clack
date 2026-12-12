import XCTest

@MainActor
final class ClackUITests: XCTestCase {
    private func start(_ options: String...) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-debugSteadyCursor", "YES", "-debugSync", "off", "-debugNoAutoResume", "YES"] + options
        app.launch()
        return app
    }

    private func tap(_ element: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(element.waitForExistence(timeout: 8), file: file, line: line)
        element.tap()
    }

    func testQuickConnectCanImportWithoutLeaving() {
        let app = start("-debugQuickConnect", "ops@example.net:2200")
        tap(app.buttons["Key"])
        XCTAssertFalse(app.buttons["Connect"].isEnabled)
        tap(app.buttons["Import a private key"])
        XCTAssertTrue(app.buttons["Import"].waitForExistence(timeout: 5))
    }

    func testNewHostValidationAndDiscard() {
        let app = start()
        tap(app.buttons["Add host"])
        tap(app.buttons["Save"])
        XCTAssertTrue(app.descendants(matching: .any)["Problem: Enter the server's hostname or IP address."].waitForExistence(timeout: 5))
        let field = app.textFields["Hostname"]
        tap(field)
        field.typeText("example.net")
        tap(app.buttons["Cancel"])
        tap(app.buttons["Keep editing"])
        XCTAssertEqual(field.value as? String, "example.net")
        tap(app.buttons["Cancel"])
        tap(app.buttons["Discard changes"])
        XCTAssertTrue(app.buttons["Add host"].waitForExistence(timeout: 5))
    }

    func testTerminalFilesAndReturnToHosts() {
        let app = start("-demo", "YES")
        tap(app.buttons["Files"])
        let search = app.textFields["Search this folder"]
        tap(search)
        search.typeText("readme")
        tap(app.buttons["More for README.txt"])
        XCTAssertTrue(app.buttons["Rename"].waitForExistence(timeout: 5))
        search.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.5)).tap()
        tap(app.buttons["Clear search"])
        tap(app.buttons["Close"])
        tap(app.buttons["Hosts"])
        XCTAssertTrue(app.staticTexts["Open sessions"].waitForExistence(timeout: 5))
    }

    func testSessionMenuOpensFind() {
        let app = start("-demo", "YES")
        XCTAssertTrue(app.buttons["Files"].waitForExistence(timeout: 8))
        tap(app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'demo,'")).firstMatch)
        tap(app.buttons["Find"])
        XCTAssertTrue(app.textFields.firstMatch.waitForExistence(timeout: 5))
    }
}
