// For UI test bundles only: it needs XCTest, which an app can't link. iOS-only, as they are.
#if os(iOS)

import XCTest

// MARK: - AccessibilityAudit

/// Goes through an app's screens and has the system check each one: that everything has a name, can be
/// hit, can be read against what is behind it, and grows with the text size.
/// It can't tell whether what VoiceOver says makes sense; `agent_docs/accessibility.md` covers that part.
@available(iOS 17.0, *)
@MainActor
public final class AccessibilityAudit {

    /// The text sizes each screen is checked at.
    public enum TextSize: String, CaseIterable {
        case usual = "UICTContentSizeCategoryL"
        case largest = "UICTContentSizeCategoryAccessibilityXXXL"
    }

    public let app = XCUIApplication()
    private let test: XCTestCase
    private let arguments: [String]
    private var size = TextSize.usual
    private var found: [String] = []

    /// - Parameter prefix: the app's `keychainPrefix`, which names its settings.
    /// - Parameter server: the server ``register()`` uses. Leave it out to check the signed-out screens.
    public init(_ test: XCTestCase, prefix: String = "", server: String? = nil) {
        self.test = test
        arguments = server.map { ["-\(prefix).server_host", $0] } ?? []
    }

    /// Starts the app afresh, still signed in to whatever it was signed in to.
    public func launch(_ size: TextSize) {
        self.size = size
        app.terminate()
        app.launchArguments = arguments + ["-UIPreferredContentSizeCategoryName", size.rawValue]
        app.launch()
        // Now and then, mostly on a simulator that has just installed the app, the system doesn't take it
        // for the app in front, and won't audit it ("Invalid target app"). Opening it again five times didn't
        // help. Leaving it for the home screen may: the fault hasn't come back since to show it.
        for _ in 1..<8 where !isReady {
            XCUIDevice.shared.press(.home)
            _ = app.wait(for: .runningBackground, timeout: 5)
            app.activate()
            _ = app.wait(for: .runningForeground, timeout: 5)
        }
    }

    private var isReady: Bool {
        do { try app.performAccessibilityAudit(for: .trait) { _ in true } } catch {
            return (error as NSError).code != -902 // "Invalid target app"
        }
        return true
    }

    /// The server to sign in to, or a skipped test where there is none.
    public static func server() throws -> String {
        guard let server = ProcessInfo.processInfo.environment["AUDIT_SERVER"] else {
            throw XCTSkip("Set TEST_RUNNER_AUDIT_SERVER to a test server to check the screens behind sign-in.")
        }
        return server
    }

    // MARK: Checking

    /// Checks what is on screen. Everything found is reported together by ``finish()``.
    ///
    /// Text that is cut off is left to the screenshots attached to the test: the system's check for it
    /// measures halfway through a change of text size, and reports rows that fit.
    ///
    /// - Parameter scrolled: a list that isn't at its top. The check makes the text larger and smaller as it
    ///   goes, which moves such a list along under it, and it then measures one row and reports another; so
    ///   only names, traits and hit areas are checked, and the rest is what the screenshots are for.
    public func check(_ screen: String, scrolled: Bool = false) throws {
        let name = "\(screen), \(size == .usual ? "usual" : "largest") text"
        // Before the check, which changes the text size as it goes and leaves the screen scrolled elsewhere.
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        test.add(shot)
        // Bar titles, buttons and tabs stop growing by design (holding one shows it large), and are drawn
        // on whatever scrolls under them. Found once: looking is slow, and a screen can have many reports.
        let bars = [app.navigationBars, app.tabBars, app.toolbars].flatMap(\.allElementsBoundByIndex).map(\.frame)
        let bottom = app.windows.firstMatch.frame.maxY
        try app.performAccessibilityAudit(for: scrolled ? [.sufficientElementDescription, .trait, .hitRegion] : .all.subtracting(.textClipped)) { issue in
            if self.isSystems(issue, bars: bars, bottom: bottom) { return true }
            let element = issue.element.map { "\($0.elementType.rawValue) \u{201C}\($0.label)\u{201D} \($0.frame.integral)" } ?? "?"
            self.found.append("\(name): \(issue.compactDescription) \u{2014} \(element)")
            return true
        }
    }

    /// What the system draws or decides, and an app can do nothing about.
    private func isSystems(_ issue: XCUIAccessibilityAuditIssue, bars: [CGRect], bottom: CGFloat) -> Bool {
        guard let element = issue.element else {
            // Nothing to point at: the audit's own guess from the pixels.
            return [.contrast, .elementDetection, .dynamicType].contains(issue.auditType)
        }
        let frame = element.frame
        let isInBar = bars.contains { $0.insetBy(dx: -2, dy: -8).contains(frame) }
        // A list goes on under the bars, faded, and off the screen.
        let isUnderBar = frame.minY < 0 || frame.maxY > bottom || bars.contains { $0.insetBy(dx: 0, dy: -30).intersects(frame) }
        switch issue.auditType {
        // "Partially" is a row that the larger text pushed off the screen before it could be measured.
        case .dynamicType:
            return isInBar || issue.compactDescription.contains("partially")
        // A disabled control is meant to look faint, and is exempt from WCAG's contrast rule. "Nearly
        // passed" is Apple's own grey for secondary text, which Increase Contrast darkens.
        case .contrast:
            return isInBar || isUnderBar || !element.isEnabled || issue.compactDescription.contains("nearly")
        // A list drops the contents of a row it has scrolled under a bar, and keeps the row.
        case .sufficientElementDescription:
            return isUnderBar && !isInBar && element.label.isEmpty
        default:
            return false
        }
    }

    /// Fails the test with everything that was found.
    public func finish(file: StaticString = #filePath, line: UInt = #line) {
        guard !found.isEmpty else { return }
        XCTFail("\(found.count) accessibility problems:\n" + found.joined(separator: "\n"), file: file, line: line)
    }

    // MARK: Screens every app has

    /// Sign in and create account, down to the bottom of each. The app has to be signed out: on a
    /// simulator, `xcrun simctl uninstall` it and `xcrun simctl keychain <device> reset`.
    public func signedOutScreens(_ size: TextSize) throws {
        launch(size)
        guard app.buttons["Sign In"].waitForExistence(timeout: 20) else { throw XCTSkip("The app is signed in.") }
        try check("Sign in")
        reveal(app.buttons["Create Account"])
        try check("Sign in, lower half")
        reveal(app.buttons["Create Account"])
        app.buttons["Create Account"].tap()
        acceptUnencryptedServer()
        XCTAssertTrue(app.navigationBars["Create Account"].waitForExistence(timeout: 5))
        try check("Create account")
        reveal(app.buttons["Create Free Account"])
        try check("Create account, lower half")
    }

    /// Creates an account, makes its key, and checks every tab at both sizes. Needs a server.
    /// `keyScreen` starts the label of the settings row that leads to `keyButton`, where it has a
    /// screen of its own.
    public func signedInScreens(tabs: [String], keyScreen: String? = nil,
                                keyButton: String? = "Set Up Encryption Key") throws {
        register()
        try checkAndCloseKeyPrompt()
        if kitSaved.waitForExistence(timeout: 5) {
            // Docs goes on to it by itself.
            try saveKit()
        } else if let keyButton {
            open(tab: "Settings")
            if let keyScreen {
                let row = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", keyScreen)).firstMatch
                reveal(row)
                row.tap()
                try check(keyScreen)
            }
            try setUpEncryption(keyButton)
        }
        for size in TextSize.allCases {
            launch(size)
            try checkAndCloseKeyPrompt()
            try check(tabs: tabs)
            scroll()
            try check("Settings, further down", scrolled: true)
        }
    }

    /// Creates an account in the app itself.
    public func register() {
        launch(.usual)
        reveal(app.buttons["Create Account"])
        app.buttons["Create Account"].tap()
        acceptUnencryptedServer()
        let password = "Passw0rd-\(UUID().uuidString.prefix(8))"
        // The sign-in screen is still there under the sheet, with fields of the same names.
        let form = app.scrollViews.containing(.staticText, identifier: "Create your Neutrino account").firstMatch
        fill(form.textFields["Your name"], "Audit Person")
        fill(form.textFields["Email"], "audit-\(UUID().uuidString.lowercased())@example.com")
        // Shown first: into a hidden one, iOS offers a strong password of its own and drops what is typed.
        for name in ["Password", "Confirm password"] {
            reveal(form.secureTextFields[name])
            form.buttons["Show password"].firstMatch.tap()
            fill(form.textFields[name], password + (name == "Password" ? "" : "\n"))
        }
        XCTAssertTrue(form.waitForNonExistence(timeout: 30), "the account wasn't created")
    }

    /// Some apps ask for a missing key as soon as they open, on a sheet that would hide every other screen.
    private func checkAndCloseKeyPrompt() throws {
        let bar = app.navigationBars.matching(NSPredicate(format: "identifier ==[c] 'Restore your key'")).firstMatch
        guard bar.waitForExistence(timeout: 5) else { return }
        try check("Restore your key")
        bar.buttons.firstMatch.tap()
        XCTAssertTrue(bar.waitForNonExistence(timeout: 5), "the key prompt didn't close")
        // The screen under it moves back into place.
        Thread.sleep(forTimeInterval: 1)
    }

    /// Makes the account's key, from the settings screen that offers it.
    public func setUpEncryption(_ button: String = "Set Up Encryption Key") throws {
        // Offered once the server has said that there is no key yet, by when it could have been scrolled past.
        _ = app.buttons[button].waitForExistence(timeout: 5)
        reveal(app.buttons[button])
        app.buttons[button].tap()
        XCTAssertTrue(kitSaved.waitForExistence(timeout: 30), "no recovery kit was shown")
        try saveKit()
    }

    private var kitSaved: XCUIElement { app.switches["I have saved my recovery kit somewhere safe."] }

    private func saveKit() throws {
        try check("Recovery kit")
        let kit = app.descendants(matching: .any)["Recovery kit"].firstMatch
        XCTAssertFalse((kit.value as? String ?? "").isEmpty, "VoiceOver can't read the recovery kit out")
        reveal(kitSaved)
        kitSaved.switches.firstMatch.tap()
        app.buttons["Done"].tap()
    }

    /// Opens a tab, from the list behind "More" if there are too many for the bar.
    public func open(tab: String) {
        XCTAssertTrue(app.tabBars.firstMatch.waitForExistence(timeout: 20))
        if app.tabBars.buttons[tab].exists {
            app.tabBars.buttons[tab].tap()
        } else {
            app.tabBars.buttons["More"].tap()
            // Tapped once it goes back from the last one to the list.
            if !app.tables.staticTexts[tab].waitForExistence(timeout: 2) { app.tabBars.buttons["More"].tap() }
            app.tables.staticTexts[tab].tap()
        }
        Thread.sleep(forTimeInterval: 1.5)
    }

    /// Opens tabs one after the other and checks each.
    public func check(tabs: [String]) throws {
        for tab in tabs {
            open(tab: tab)
            try check(tab)
        }
    }

    // MARK: Moving around

    /// Scrolls until something can be tapped.
    public func reveal(_ element: XCUIElement) {
        let screen = app.windows.firstMatch.frame.insetBy(dx: 0, dy: 60)
        for _ in 0..<15 where !(element.exists && screen.contains(element.frame)) { scroll() }
    }

    /// Half a screen up, by the edge: a swipe that starts on a field or a slider would move that instead.
    public func scroll() {
        let edge = { self.app.coordinate(withNormalizedOffset: CGVector(dx: 0.04, dy: $0)) }
        edge(0.75).press(forDuration: 0.05, thenDragTo: edge(0.25), withVelocity: .default, thenHoldForDuration: 0.1)
    }

    private func fill(_ field: XCUIElement, _ text: String) {
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        reveal(field)
        field.tap()
        field.typeText(text)
    }

    private func acceptUnencryptedServer() {
        let anyway = app.alerts.buttons["Use Anyway"]
        if anyway.waitForExistence(timeout: 2) { anyway.tap() }
    }
}

#endif
