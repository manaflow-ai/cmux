import XCTest

/// Delete Account end to end on the development backend, the path App Review takes (Guideline
/// 5.1.1(v); rejected 2026-12-03 because the reviewer did not find it on an iPad Air 11-inch).
///
/// Each test makes a brand-new throwaway account on the development Stack project (password
/// sign-up with the app's own public development key: a random `@mailinator.com` address that
/// nobody else uses), signs the DEBUG app in with it, walks launch -> Settings tab -> Delete Account
/// -> "Delete your cmux account?" -> Delete Account, and then checks on the server that the account
/// is gone: its password sign-in and its refresh token are refused, and `users/me` no longer
/// answers with it. It never touches any other account. The DEBUG app sends the deletion to the
/// development web origin (`CmuxMobileAuthModel.developmentAccountOrigin`).
///
/// Run on the fleet: `scripts/ci/cmux-next-ios-sim.sh test ui=AccountDeletionLiveUITests video`
/// (`device=ipad-11` for App Review's iPad Air 11-inch, in compatibility mode).
final class AccountDeletionLiveUITests: XCTestCase {
    private static let stackAPI = URL(string: "https://api.stack-auth.com/api/v1")!
    // The development Stack project and its publishable client key: public values, the same ones
    // every DEBUG build carries (CmuxAuthRuntime AuthConfig).
    private static let projectID = "454ecd03-1db2-4050-845e-4ce5b0cd9895"
    private static let publishableKey = "pck_xb63160bwe9699vtxfzfj6emmxpafg5mkjrtp6ehzxv5g"

    private var taps = 0

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    /// A plain new account: what "creating a new account" gives a reviewer.
    @MainActor
    func testANewAccountIsDeletedFromSettingsAndSignsOut() throws {
        try deleteThroughTheApp(label: "plain", demo: false)
    }

    /// A review-demo account: the simulated MacBook Pro the App Review demo account gets
    /// (`CMUX_MOBILE_REVIEW_DEMO`, the same client mode `cmuxReviewDemoContent` turns on).
    @MainActor
    func testAReviewDemoAccountIsDeletedFromSettingsAndSignsOut() throws {
        try deleteThroughTheApp(label: "review-demo", demo: true)
    }

    // MARK: - The walk

    @MainActor
    private func deleteThroughTheApp(label: String, demo: Bool) throws {
        let account = try Self.signUpThrowawayAccount()
        note(label, "created", ["email": account.email, "userId": account.userID,
                                "usersMeBefore": String(Self.usersMeStatus(accessToken: account.accessToken))])
        XCTAssertEqual(Self.usersMeStatus(accessToken: account.accessToken), 200, "the new account must exist before deletion")

        let arguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-cmux-mobile-no-restore",
                         "-cmuxMobile.setupComplete", "YES"]
        // Start signed out, in a launch of its own: an earlier test's session survives in the Keychain, and
        // auto-login keeps a session it finds (the 2026-12-04 demo run deleted the plain run's account), while
        // CMUX_MOBILE_CLEAR_AUTH in the same launch would stop the auto-login.
        let signedOut = XCUIApplication()
        signedOut.launchArguments += arguments
        signedOut.launchEnvironment["CMUX_MOBILE_CLEAR_AUTH"] = "1"
        signedOut.launch()
        XCTAssertTrue(signedOut.buttons["Continue with email"].waitForExistence(timeout: 30),
                      "the app must start signed out; on screen: \(signedOut.debugDescription.prefix(1500))")
        signedOut.terminate()

        let app = XCUIApplication()
        app.launchArguments += arguments
        app.launchEnvironment["CMUX_MOBILE_STACK_EMAIL"] = account.email
        app.launchEnvironment["CMUX_MOBILE_STACK_PASSWORD"] = account.password
        if demo { app.launchEnvironment["CMUX_MOBILE_REVIEW_DEMO"] = "1" }
        app.launch()
        app.passFirstRunSetup(team: "Personal", appearTimeout: 5)
        XCTAssertTrue(app.tabBars.firstMatch.waitForExistence(timeout: 60),
                      "the signed-in shell must show; on screen: \(app.debugDescription.prefix(1500))")
        capture("\(label)-01-launched", app)

        // Tap 1: the Settings tab.
        let settingsTab = app.tabBars.buttons["Settings"]
        XCTAssertTrue(settingsTab.waitForExistence(timeout: 10), "the tab bar must have Settings")
        tap(settingsTab)
        let shown = app.staticTexts.containing(NSPredicate(format: "label CONTAINS[c] %@", account.email)).firstMatch
        XCTAssertTrue(shown.waitForExistence(timeout: 10),
                      "Settings must show the new account \(account.email); on screen: \(app.debugDescription.prefix(1500))")
        capture("\(label)-02-settings", app)

        // Tap 2: Delete Account, in the Account section at the top of Settings, no scrolling.
        let delete = app.buttons["settings.root.deleteAccount"]
        XCTAssertTrue(delete.waitForExistence(timeout: 10) && delete.isHittable,
                      "Settings must show Delete Account without scrolling; on screen: \(app.debugDescription.prefix(1500))")
        capture("\(label)-03-delete-account-row", app)
        tap(delete)

        // Tap 3: the confirmation's Delete Account.
        let ask = app.alerts["Delete your cmux account?"]
        XCTAssertTrue(ask.waitForExistence(timeout: 20), "Delete Account must ask first; on screen: \(app.debugDescription.prefix(1500))")
        capture("\(label)-04-confirmation", app)
        tap(ask.buttons["Delete Account"])

        // Deleted and signed out: the welcome screen, never "Account not deleted".
        let welcome = app.buttons["Continue with email"]
        let failure = app.alerts["Account not deleted"]
        let deadline = Date().addingTimeInterval(120)
        while Date() < deadline, !welcome.exists, !failure.exists { _ = welcome.waitForExistence(timeout: 1) }
        if failure.exists {
            capture("\(label)-05-failed", app)
            XCTFail("deletion failed in the app: \(failure.staticTexts.allElementsBoundByIndex.map(\.label))")
            return
        }
        XCTAssertTrue(welcome.exists, "the app must sign out to the welcome screen; on screen: \(app.debugDescription.prefix(1500))")
        capture("\(label)-05-signed-out", app)

        // The server: the account is gone.
        let signIn = Self.passwordSignIn(email: account.email, password: account.password)
        let refresh = Self.refresh(refreshToken: account.refreshToken)
        let me = Self.usersMeStatus(accessToken: account.accessToken)
        note(label, "deleted", ["email": account.email, "userId": account.userID,
                                "taps": String(taps), "settingsSwipes": String(swipes),
                                "passwordSignIn": "\(signIn.status) \(signIn.code)",
                                "refresh": "\(refresh.status) \(refresh.code)",
                                "usersMeAfter": String(me)])
        XCTAssertNotEqual(signIn.status, 200, "the deleted account's password sign-in must be refused")
        XCTAssertNotEqual(refresh.status, 200, "the deleted account's session must be refused")
        XCTAssertNotEqual(me, 200, "users/me must no longer answer for the deleted account")
        XCTAssertEqual(taps, 3, "Settings tab, Delete Account, confirm")
        app.terminate()
    }

    @MainActor
    private func tap(_ element: XCUIElement) {
        element.tap()
        taps += 1
    }

    // MARK: - The development Stack project

    private struct Account {
        let email: String
        let password: String
        let userID: String
        let accessToken: String
        let refreshToken: String
    }

    private static func signUpThrowawayAccount() throws -> Account {
        let suffix = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12).lowercased()
        let email = "cmux-del-\(suffix)@mailinator.com"
        let password = UUID().uuidString + "Aa1!"
        let reply = call("auth/password/sign-up", body: ["email": email, "password": password])
        guard reply.status == 200, let userID = reply.json["user_id"] as? String,
              let access = reply.json["access_token"] as? String, let refresh = reply.json["refresh_token"] as? String else {
            throw XCTSkip("the development Stack project refused a throwaway sign-up (\(reply.status) \(reply.code))")
        }
        return Account(email: email, password: password, userID: userID, accessToken: access, refreshToken: refresh)
    }

    private static func passwordSignIn(email: String, password: String) -> (status: Int, code: String) {
        let reply = call("auth/password/sign-in", body: ["email": email, "password": password])
        return (reply.status, reply.code)
    }

    private static func refresh(refreshToken: String) -> (status: Int, code: String) {
        let reply = call("auth/sessions/current/refresh", body: [:], headers: ["x-stack-refresh-token": refreshToken])
        return (reply.status, reply.code)
    }

    private static func usersMeStatus(accessToken: String) -> Int {
        call("users/me", method: "GET", headers: ["x-stack-access-token": accessToken]).status
    }

    /// One Stack client-API call. Returns the status, the JSON body and Stack's error code (never a token).
    private static func call(_ path: String, method: String = "POST", body: [String: String]? = nil,
                             headers: [String: String] = [:]) -> (status: Int, json: [String: Any], code: String) {
        var request = URLRequest(url: stackAPI.appendingPathComponent(path), timeoutInterval: 30)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.setValue(projectID, forHTTPHeaderField: "x-stack-project-id")
        request.setValue("client", forHTTPHeaderField: "x-stack-access-type")
        request.setValue(publishableKey, forHTTPHeaderField: "x-stack-publishable-client-key")
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        if let body { request.httpBody = try? JSONSerialization.data(withJSONObject: body) }
        let done = DispatchSemaphore(value: 0)
        var status = 0
        var json: [String: Any] = [:]
        URLSession.shared.dataTask(with: request) { data, response, _ in
            status = (response as? HTTPURLResponse)?.statusCode ?? 0
            json = (data.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]) ?? [:]
            done.signal()
        }.resume()
        _ = done.wait(timeout: .now() + 40)
        return (status, json, json["code"] as? String ?? "")
    }

    // MARK: - Evidence

    /// One console line per step (the fleet artifact keeps the console), with no token in it.
    private func note(_ label: String, _ step: String, _ fields: [String: String]) {
        let data = (try? JSONSerialization.data(withJSONObject: fields.merging(["run": label, "step": step]) { a, _ in a },
                                                options: [.sortedKeys])) ?? Data()
        let line = String(decoding: data, as: UTF8.self)
        print("ACCOUNT_DELETION_EVIDENCE \(line)")
        let attachment = XCTAttachment(string: line)
        attachment.name = "account-deletion-\(label)-\(step)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    private func capture(_ name: String, _ app: XCUIApplication) {
        let environment = ProcessInfo.processInfo.environment
        let device = (environment["SIMULATOR_MODEL_IDENTIFIER"] ?? "").hasPrefix("iPad") ? "ipad" : "iphone"
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "account-deletion-live-\(device)-\(name)"
        shot.lifetime = .keepAlways
        add(shot)
    }
}
