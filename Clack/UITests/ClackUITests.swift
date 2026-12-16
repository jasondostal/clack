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

    func testQuickConnectOffersRex() {
        let app = start("-debugQuickConnect", "ops@example.net:2200")
        tap(app.buttons["Rex"])
        XCTAssertTrue(app.buttons["Rex"].isSelected)
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'Rex server'")).firstMatch.exists)
        tap(app.buttons["SSH"])
        XCTAssertFalse(app.buttons["Rex"].isSelected)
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
        XCTAssertTrue(app.buttons["Files"].waitForExistence(timeout: 8))
        XCTAssertFalse(app.buttons["rex-panes"].exists)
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

    func testEditPasteCanRemoveReturnOrReviewMultipleLines() {
        let app = start("-demo", "YES", "-debugPaste", "echo one\\necho two\\n")
        let editor = app.textViews["composer-input"]
        tap(app.buttons["Edit paste"])
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        tap(app.buttons["Remove trailing Return"])
        XCTAssertEqual(editor.value as? String, "echo one\necho two")
        tap(app.buttons["Review"])
        // Use the confirmation's identifier. The terminal behind the editor
        // has a Paste button too.
        tap(app.buttons["confirm-Paste"])
        XCTAssertTrue(editor.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.buttons["session-chip"].isHittable)
    }

    func testComposeKeepsAnUnsentDraftAndInsertsWithoutReturn() {
        let app = start("-demo", "YES")
        tap(app.buttons["session-chip"])
        tap(app.buttons["Compose"])
        let editor = app.textViews["composer-input"]
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Insert"].isEnabled)
        let command = "git log --format='%s'"
        editor.typeText(command + "\n")
        tap(app.buttons["Close composer"])
        tap(app.buttons["Keep editing"])
        tap(app.buttons["Remove trailing Return"])
        XCTAssertEqual(editor.value as? String, command)
        tap(app.buttons["Insert"])
        XCTAssertTrue(editor.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.buttons["session-chip"].isHittable)
    }

    func testReadingWithKeyboardHiddenSurvivesMenuAndCancel() throws {
        let app = start("-demo", "YES")
        let keyboard = app.keyboards.firstMatch
        guard keyboard.waitForExistence(timeout: 6) else {
            throw XCTSkip("The keyboard visibility test needs a software keyboard.")
        }
        tap(app.buttons["Hide keyboard"])
        XCTAssertTrue(keyboard.waitForNonExistence(timeout: 4))
        tap(app.buttons["session-chip"])
        tap(app.buttons["Close session menu"])
        XCTAssertTrue(app.buttons["Show keyboard"].waitForExistence(timeout: 4))
        tap(app.buttons["session-chip"])
        tap(app.buttons["Compose"])
        XCTAssertTrue(keyboard.waitForExistence(timeout: 4))
        tap(app.buttons["Close composer"])
        XCTAssertTrue(app.textViews["composer-input"].waitForNonExistence(timeout: 4))
        XCTAssertTrue(keyboard.waitForNonExistence(timeout: 4))
        XCTAssertTrue(app.buttons["Show keyboard"].isHittable)
    }

    func testSessionMenuOpensFind() {
        let app = start("-demo", "YES")
        XCTAssertTrue(app.buttons["Files"].waitForExistence(timeout: 8))
        tap(app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'demo,'")).firstMatch)
        tap(app.buttons["Find"])
        XCTAssertTrue(app.textFields.firstMatch.waitForExistence(timeout: 5))
    }
}
