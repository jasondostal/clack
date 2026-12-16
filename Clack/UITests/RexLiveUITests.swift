import XCTest

/// tools/test-rex/run.sh --ui supplies a fresh simulator, a seeded profile and
/// the public fingerprint of the throwaway, loopback-only SSH server.
@MainActor
final class RexLiveUITests: XCTestCase {
    private let app = XCUIApplication()

    private func tap(_ button: String, file: StaticString = #filePath, line: UInt = #line) {
        let element = app.buttons[button].firstMatch
        XCTAssertTrue(element.waitForExistence(timeout: 12), file: file, line: line)
        element.tap()
    }

    private func name(_ value: String, action: String) {
        let field = app.alerts.firstMatch.textFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText(value)
        tap(action)
    }

    private func expectTerminal(_ label: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(app.buttons["Files"].waitForExistence(timeout: 15), file: file, line: line)
        let chip = app.buttons["session-chip"]
        XCTAssertTrue(chip.label.contains("over rex"), file: file, line: line)
        XCTAssertTrue(chip.label.contains(label), file: file, line: line)
        let panes = app.buttons["rex-panes"]
        XCTAssertTrue(panes.waitForExistence(timeout: 5), file: file, line: line)
        XCTAssertTrue(panes.isHittable, file: file, line: line)
        XCTAssertGreaterThanOrEqual(panes.frame.width, 44, file: file, line: line)
        XCTAssertGreaterThanOrEqual(panes.frame.height, 40, file: file, line: line)
        XCTAssertLessThanOrEqual(chip.frame.maxX, panes.frame.minX, file: file, line: line)
        XCTAssertLessThanOrEqual(panes.frame.maxX, app.buttons["Files"].frame.minX, file: file, line: line)
    }

    private func session(_ fragment: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label CONTAINS %@", fragment)).firstMatch
    }

    private func openRexFromMoshProfile() {
        tap("More for Studio")
        tap("Open with")
        let rex = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Rex")).firstMatch
        XCTAssertTrue(rex.waitForExistence(timeout: 8))
        rex.tap()
    }

    private func shot(_ name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    func testRexPreviewSecondWindowAndColdReturn() throws {
        let env = ProcessInfo.processInfo.environment
        guard let fingerprint = env["CLACK_REX_UI_FINGERPRINT"], fingerprint.hasPrefix("SHA256:"),
              let simulator = env["SIMULATOR_UDID"], env["CLACK_REX_UI_DEVICE"] == simulator else {
            throw XCTSkip("Run tools/test-rex/run.sh --ui with a trusted test host.")
        }
        continueAfterFailure = false
        let flags = ["-debugSteadyCursor", "YES", "-debugSync", "off", "-debugNoAutoResume", "YES"]
        let viaMosh = env["CLACK_REX_UI_DEFAULT"] == "mosh"
        app.launchArguments = viaMosh ? flags : flags + ["-open", "Studio"]
        app.launch()
        if viaMosh { openRexFromMoshProfile() }
        let key = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", fingerprint))
        guard key.firstMatch.waitForExistence(timeout: 12) else { return XCTFail("Wrong loopback SSH host key") }
        tap("Trust and connect")
        tap("New Rex session")
        name("Workspace", action: "Create")
        expectTerminal("Workspace")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 6))
        app.typeText("PS1='workspace $ '; clear\nstty size\n")

        shot("RexToolbar")
        tap("rex-panes")
        XCTAssertTrue(session("Current pane").waitForExistence(timeout: 10))
        let workspaceID = session("Current pane").identifier
        XCTAssertTrue(workspaceID.hasPrefix("rex-block:"))
        shot("RexCurrent")
        tap("Back to terminal")
        expectTerminal("Workspace")

        XCUIDevice.shared.orientation = .landscapeLeft
        expectTerminal("Workspace")
        shot("RexLandscape")
        tap("rex-panes")
        XCTAssertTrue(session("Current pane").waitForExistence(timeout: 10))
        tap("Back to terminal")
        XCUIDevice.shared.orientation = .portrait
        expectTerminal("Workspace")

        // Back goes to Hosts as before. The alternate protocol must
        // expose the picker there too, even if the default has no tab.
        tap("Hosts")
        tap("More for Studio")
        XCTAssertTrue(app.buttons["Rex panes"].waitForExistence(timeout: 5))
        shot("RexHostMenu")
        tap("Rex panes")
        XCTAssertTrue(session("Open in Clack").waitForExistence(timeout: 10))
        XCTAssertFalse(session("Current pane").exists)
        tap("Preview Workspace")
        XCTAssertTrue(app.buttons["Return to session"].waitForExistence(timeout: 10))
        tap("Close preview")
        tap("New window in Workspace")
        name("Build", action: "Create")
        expectTerminal("Build")
        tap("session-chip")
        tap("Rename pane")
        name("Review", action: "Rename")
        XCTAssertTrue(app.buttons["Rename pane"].waitForNonExistence(timeout: 8))
        expectTerminal("Review")

        // Returning to the other tab must discard the temporary picker.
        tap("rex-panes")
        let other = session("Open in Clack")
        XCTAssertTrue(other.waitForExistence(timeout: 10))
        // Workspace is a session heading. The shell row underneath can
        // show a program name, so identify it by the same Rex block ID.
        XCTAssertEqual(other.identifier, workspaceID)
        XCTAssertTrue(session("Current pane").label.contains("Review"))
        shot("RexChoose")
        other.tap()
        expectTerminal("Workspace")
        tap("session-chip")
        XCTAssertTrue(app.staticTexts["2 of 8 open"].waitForExistence(timeout: 5))
        session("Review, over rex").tap()
        expectTerminal("Review")

        // Exercise the same OSC reports a cooperating agent sends. No
        // installed agent, login token, or network call to a model.
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        let report = #"printf '\033]7501;state=working:id=tests:app=tests:progress=63\033\\'; sleep 8; "# +
            #"clear; printf 'Review\n\nApply the suggested edits? [y/N] '; "# +
            #"printf '\033]7501;state=blocked:id=edit:kind=permission:app=review\033\\'; read -r answer; "# +
            #"printf '\033]7501;state=clear:id=edit\033\\'; read -r answer; printf '\033]7501;state=clear:id=tests\033\\'"#
        app.typeText(report + "\n")
        XCTAssertTrue(session("Working · 63%").waitForExistence(timeout: 8))
        tap("session-chip")
        let first = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Workspace, over rex")).firstMatch
        XCTAssertTrue(first.waitForExistence(timeout: 8))
        first.tap()
        expectTerminal("Workspace")
        XCTAssertFalse(app.buttons["session-chip"].label.contains("Review"))
        XCTAssertTrue(session("another session needs you").waitForExistence(timeout: 12))
        XCTAssertFalse(app.buttons["session-chip"].label.contains("Needs approval"))
        shot("AgentBadge")
        tap("session-chip")
        let menuPanes = app.buttons["session-menu-rex-panes"]
        XCTAssertTrue(menuPanes.waitForExistence(timeout: 6))
        XCTAssertEqual(menuPanes.label, "Rex panes")
        XCTAssertTrue(menuPanes.isHittable)
        menuPanes.tap()
        tap("Show waiting panes")
        XCTAssertTrue(app.buttons["Show all panes"].waitForExistence(timeout: 5))
        XCTAssertTrue(session("Needs approval").waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Preview Workspace"].exists)
        shot("AgentFilter")
        tap("Show all panes")
        XCTAssertTrue(app.buttons["Preview Workspace"].waitForExistence(timeout: 6))
        tap("Back to terminal")
        expectTerminal("Workspace")
        tap("session-chip")
        let waiting = session("Needs approval")
        XCTAssertTrue(waiting.waitForExistence(timeout: 8))
        XCTAssertTrue(waiting.label.contains("Review"))
        XCTAssertFalse(app.buttons["Allow"].exists)
        shot("AgentAttention")
        waiting.tap()
        expectTerminal("Review")
        XCTAssertFalse(app.buttons["session-chip"].label.contains("another session needs you"))
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        shot("AgentPrompt")
        app.typeText("no\n")
        XCTAssertTrue(session("Needs approval").waitForNonExistence(timeout: 8))
        XCTAssertTrue(session("Working · 63%").waitForExistence(timeout: 8))

        // This switch does not log in again. Cold return should still open
        // the first tab because it is now the last pane seen.
        tap("session-chip")
        XCTAssertTrue(first.waitForExistence(timeout: 8))
        shot("AgentResolved")
        first.tap()
        expectTerminal("Workspace")
        XCTAssertFalse(app.buttons["session-chip"].label.contains("another session needs you"))
        tap("session-chip")
        tap("Detach")
        tap("confirm-Detach")
        XCTAssertTrue(app.buttons["Add host"].waitForExistence(timeout: 8))
        app.terminate()

        app.launchArguments = flags
        app.launch()
        tap("More for Studio")
        tap(viaMosh ? "Return to last Rex pane" : "Return to last pane")
        expectTerminal("Workspace")
        XCTAssertFalse(app.buttons["session-chip"].label.contains("Review"),
                       "Return should open the last pane viewed, not the last connection made.")
        tap("session-chip")
        tap("Detach")
        tap("confirm-Detach")
        XCTAssertTrue(app.buttons["Add host"].waitForExistence(timeout: 8))

        // A normal login after the final Detach must offer the directory.
        // From a different server session, use the toolbar to get back to
        // the original pane by ID, even when more than one runs Bash.
        if viaMosh {
            openRexFromMoshProfile()
        } else {
            let host = session("Studio, over rex")
            XCTAssertTrue(host.waitForExistence(timeout: 6))
            host.tap()
        }
        tap("New Rex session")
        name("Notes", action: "Create")
        expectTerminal("Notes")
        tap("rex-panes")
        XCTAssertTrue(app.buttons[workspaceID].waitForExistence(timeout: 10))
        shot("RexSessions")
        tap(workspaceID)
        expectTerminal("Workspace")
        tap("session-chip")
        XCTAssertTrue(app.staticTexts["2 of 8 open"].waitForExistence(timeout: 5))
        XCTAssertTrue(session("Notes, over rex").exists)
        app.terminate()
    }
}
