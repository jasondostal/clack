import ClackTransport
import XCTest
@testable import Clack

// The terminal bell: who gets a notification, who gets a haptic, the rate limit, the
// permission, what the notification says, and the hook a tapped one goes through. The
// notification centre is a stand-in; nothing reaches the system's.

@MainActor
final class FakeNotificationCentre: BellNotificationCentre {
    var state: NotificationPermission = .allowed
    /// What the permission question answers.
    var grants = true
    private(set) var asked = 0
    private(set) var delivered: [BellNotice] = []

    func permission() async -> NotificationPermission { state }

    func requestPermission() async -> Bool {
        asked += 1
        state = grants ? .allowed : .denied
        return grants
    }

    func deliver(_ notice: BellNotice) async { delivered.append(notice) }
}

@MainActor
final class SessionBellTests: XCTestCase {
    private var centre: FakeNotificationCentre!
    private var defaults: UserDefaults!
    private var suite: String!
    private var clock: FakeClock!
    private var inView = true
    private var lockOn = false
    private var bell: SessionBell!
    private let session = UUID()
    private let other = UUID()

    override func setUp() async throws {
        centre = FakeNotificationCentre()
        suite = "bell-tests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        clock = FakeClock()
        inView = true
        lockOn = false
        let clock = clock!
        bell = SessionBell(centre: centre, defaults: defaults, now: { clock.now },
                           appInView: { [unowned self] in self.inView },
                           lockOn: { [unowned self] in self.lockOn })
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
    }

    private func notifyOn() { defaults.set(true, forKey: AppSettings.notifyOnBellKey) }

    // MARK: Where the bell goes

    func testDefaults() {
        XCTAssertFalse(AppSettings.notifyOnBell(in: defaults))
        XCTAssertTrue(AppSettings.bellHaptic(in: defaults))
        XCTAssertFalse(AppSettings.bellFlash(in: defaults))
    }

    func testTheSessionOnScreenGetsFeedbackNotANotification() async {
        notifyOn()
        let reaction = await bell.rang(sessionID: session, host: "build box", terminalTitle: nil, sessionOnScreen: true)
        XCTAssertEqual(reaction, .inView(haptic: true, flash: false))
        XCTAssertTrue(centre.delivered.isEmpty)
        defaults.set(false, forKey: AppSettings.bellHapticKey)
        defaults.set(true, forKey: AppSettings.bellFlashKey)
        let changed = await bell.rang(sessionID: session, host: "build box", terminalTitle: nil, sessionOnScreen: true)
        XCTAssertEqual(changed, .inView(haptic: false, flash: true))
        XCTAssertTrue(centre.delivered.isEmpty)
    }

    func testAnotherSessionInFrontNotifies() async {
        notifyOn()
        let reaction = await bell.rang(sessionID: other, host: "pi", terminalTitle: nil, sessionOnScreen: false)
        guard case .notified = reaction else { return XCTFail("\(reaction)") }
        XCTAssertEqual(centre.delivered.map(\.title), ["pi"])
    }

    func testInTheBackgroundNotifies() async {
        notifyOn()
        inView = false
        let reaction = await bell.rang(sessionID: session, host: "build box", terminalTitle: nil, sessionOnScreen: true)
        guard case .notified = reaction else { return XCTFail("\(reaction)") }
        XCTAssertEqual(centre.delivered.count, 1)
    }

    func testBehindTheAppLockCountsAsAway() async {
        // `appInView` is the lock's `isInView`: covered means not looking.
        let lock = AppLock(settings: FakeSettings(), authenticator: FakeAuthenticator(), enabledOverride: true)
        XCTAssertFalse(lock.isInView)
        notifyOn()
        inView = lock.isInView
        let reaction = await bell.rang(sessionID: session, host: "build box", terminalTitle: nil, sessionOnScreen: true)
        guard case .notified = reaction else { return XCTFail("\(reaction)") }
    }

    func testNotifyOffPostsNothing() async {
        inView = false
        let reaction = await bell.rang(sessionID: session, host: "build box", terminalTitle: nil, sessionOnScreen: true)
        XCTAssertEqual(reaction, .notifyOff)
        XCTAssertTrue(centre.delivered.isEmpty)
        XCTAssertEqual(centre.asked, 0, "a bell never asks for permission")
    }

    // MARK: Rate limit

    func testAtMostOneNotificationPerSessionPerTenSeconds() async {
        notifyOn()
        inView = false
        await bell.rang(sessionID: session, host: "a", terminalTitle: nil, sessionOnScreen: true)
        clock.advance(9.9)
        let held = await bell.rang(sessionID: session, host: "a", terminalTitle: nil, sessionOnScreen: true)
        XCTAssertEqual(held, .rateLimited)
        // Another session has its own limit.
        let elsewhere = await bell.rang(sessionID: other, host: "b", terminalTitle: nil, sessionOnScreen: false)
        guard case .notified = elsewhere else { return XCTFail("\(elsewhere)") }
        clock.advance(0.1)
        let again = await bell.rang(sessionID: session, host: "a", terminalTitle: nil, sessionOnScreen: true)
        guard case .notified = again else { return XCTFail("\(again)") }
        XCTAssertEqual(centre.delivered.map(\.title), ["a", "b", "a"])
        XCTAssertEqual(SessionBell.minimumInterval, 10)
    }

    func testFeedbackOnScreenIsNotRateLimited() async {
        notifyOn()
        for _ in 0..<3 {
            let reaction = await bell.rang(sessionID: session, host: "a", terminalTitle: nil, sessionOnScreen: true)
            XCTAssertEqual(reaction, .inView(haptic: true, flash: false))
        }
    }

    // MARK: Permission

    func testPermissionDeniedPostsNothingAndDoesNotUseUpTheLimit() async {
        notifyOn()
        inView = false
        centre.state = .denied
        let reaction = await bell.rang(sessionID: session, host: "a", terminalTitle: nil, sessionOnScreen: true)
        XCTAssertEqual(reaction, .notPermitted)
        XCTAssertTrue(centre.delivered.isEmpty)
        XCTAssertEqual(centre.asked, 0)
        centre.state = .allowed
        let next = await bell.rang(sessionID: session, host: "a", terminalTitle: nil, sessionOnScreen: true)
        guard case .notified = next else { return XCTFail("\(next)") }
    }

    func testTurningTheSettingOnAsksOnlyTheFirstTime() async {
        centre.state = .notDetermined
        centre.grants = true
        let allowed = await BellPermission.enable(using: centre)
        XCTAssertTrue(allowed)
        XCTAssertEqual(centre.asked, 1)
        let again = await BellPermission.enable(using: centre)
        XCTAssertTrue(again)
        XCTAssertEqual(centre.asked, 1, "already allowed: no question")
    }

    func testRefusedOrDeniedPermissionLeavesTheSettingOff() async {
        centre.state = .notDetermined
        centre.grants = false
        let refused = await BellPermission.enable(using: centre)
        XCTAssertFalse(refused)
        XCTAssertEqual(centre.asked, 1)
        // Denied in iOS Settings: iOS won't ask again, so neither do we (Settings links there).
        let denied = await BellPermission.enable(using: centre)
        XCTAssertFalse(denied)
        XCTAssertEqual(centre.asked, 1)
    }

    // MARK: What it says

    func testTitleIsTheHostAndBodyTheTerminalTitle() {
        let id = UUID()
        let notice = BellNotice.make(sessionID: id, host: "build box", terminalTitle: "  make: done  ", private: false)
        XCTAssertEqual(notice.title, "build box")
        XCTAssertEqual(notice.body, "make: done")
        XCTAssertEqual(notice.identifier, "bell." + id.uuidString, "a later bell replaces the earlier one")
        XCTAssertEqual(notice.threadIdentifier, "session." + id.uuidString)
    }

    func testBodyIsBellWithoutATitle() {
        XCTAssertEqual(BellNotice.make(sessionID: session, host: "h", terminalTitle: nil, private: false).body, "Bell")
        XCTAssertEqual(BellNotice.make(sessionID: session, host: "h", terminalTitle: " \n", private: false).body, "Bell")
    }

    func testTheAppLockKeepsTheTerminalTitleOutOfNotifications() async {
        XCTAssertEqual(BellNotice.make(sessionID: session, host: "h", terminalTitle: "vim secrets.txt", private: true).body, "Bell")
        notifyOn()
        inView = false
        lockOn = true
        let reaction = await bell.rang(sessionID: session, host: "h", terminalTitle: "vim secrets.txt", sessionOnScreen: true)
        guard case .notified(let notice) = reaction else { return XCTFail("\(reaction)") }
        XCTAssertEqual(notice.body, "Bell")
        XCTAssertEqual(notice.title, "h")
    }

    func testLongTitlesAreCut() {
        let long = String(repeating: "x", count: 1000)
        XCTAssertEqual(BellNotice.make(sessionID: session, host: "h", terminalTitle: long, private: false).body.count,
                       BellNotice.maxBody)
    }

    // MARK: The attention hook

    func testTheNotificationCarriesItsSessionAndATapAsksForIt() async throws {
        notifyOn()
        inView = false
        await bell.rang(sessionID: session, host: "h", terminalTitle: nil, sessionOnScreen: true)
        let notice = try XCTUnwrap(centre.delivered.first)
        XCTAssertEqual(notice.payload, [SessionOpenRequest.sessionIDKey: session.uuidString])
        let userInfo: [AnyHashable: Any] = notice.payload
        XCTAssertEqual(SessionOpenRequest.sessionID(in: userInfo), session)
        XCTAssertNil(SessionOpenRequest.sessionID(in: ["sessionID": "not a uuid"]))

        let center = NotificationCenter()
        var asked: UUID?
        let token = center.addObserver(forName: SessionOpenRequest.openRequested, object: nil, queue: nil) { note in
            asked = note.userInfo?[SessionOpenRequest.sessionIDKey] as? UUID
        }
        defer { center.removeObserver(token) }
        SessionOpenRequest.requestOpen(sessionID: session, center: center)
        XCTAssertEqual(asked, session)
        XCTAssertEqual(SessionOpenRequest.lastRequest, session)
    }

    func testEachSessionHasItsOwnStableID() {
        let a = TerminalSession(title: "a") { _ in throw TransportError.closed }
        let b = TerminalSession(title: "b") { _ in throw TransportError.closed }
        XCTAssertEqual(SessionOpenRequest.id(for: a), SessionOpenRequest.id(for: a))
        XCTAssertNotEqual(SessionOpenRequest.id(for: a), SessionOpenRequest.id(for: b))
    }

    func testTheFrontSessionDecidesWhatIsOnScreen() async {
        // The multi-session presentation sets `frontSessionID`; the terminal hook then
        // asks it instead of looking at the view.
        let a = TerminalSession(title: "a") { _ in throw TransportError.closed }
        let id = SessionOpenRequest.id(for: a)
        defer { SessionOpenRequest.frontSessionID = nil }
        SessionOpenRequest.frontSessionID = UUID()
        notifyOn()
        bell.ring(from: a, terminalTitle: "t", view: nil)
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(centre.delivered.map(\.identifier), ["bell." + id.uuidString])
        SessionOpenRequest.frontSessionID = id
        clock.advance(60)
        bell.ring(from: a, terminalTitle: "t", view: nil)
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(centre.delivered.count, 1, "in front and in view: feedback, not a notification")
    }

    // MARK: Demo

    func testTheDemoSessionRingsTheBellAndSetsATitle() async throws {
        let transport = DemoTransport(size: TerminalSize(cols: 60, rows: 20))
        try await transport.send(Data("bell\r".utf8))
        try await transport.send(Data("title build done\r".utf8))
        try await transport.send(Data("bell x\r".utf8))
        await transport.close()
        var output = Data()
        for await event in transport.events {
            if case .output(let data) = event { output.append(data) }
        }
        let text = String(decoding: output, as: UTF8.self)
        XCTAssertTrue(text.contains("\r\n\u{07}"))
        XCTAssertTrue(text.contains("\u{1b}]2;build done\u{1b}\\"))
        XCTAssertTrue(text.contains("usage: bell [seconds]"))
    }
}
