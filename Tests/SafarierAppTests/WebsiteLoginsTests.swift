import AppKit
import WebKit
import XCTest
import SafarierCore
@testable import Safarier

@MainActor
final class WebsiteLoginsTests: XCTestCase {
    private var environment: TestBrowserEnvironment!
    private var credentials: InMemoryCredentialStore!
    private var session: BrowserSession!
    private let host = "example.org"
    private var activationPolicy: NSApplication.ActivationPolicy!

    override func setUp() async throws {
        environment = try TestBrowserEnvironment()
        credentials = InMemoryCredentialStore()
        let profile = Profile(name: "Logins", mode: .persistent)
        try environment.workspace.profiles.insert(profile)
        session = try environment.makeSession(profile: profile, loginCredentials: credentials)
        session.onProfilesDidChange = { _ in }
        activationPolicy = NSApp.activationPolicy()
    }

    override func tearDown() async throws {
        environment.tearDown()
        if NSApp.activationPolicy() != activationPolicy { NSApp.setActivationPolicy(activationPolicy) }
        session = nil
        credentials = nil
        environment = nil
    }

    @discardableResult private func save() throws -> ProfilePlatformAccount {
        let draft = ProfileAccountDraft(account: .init(platform: host, username: "user@example.org"), password: "sample-only")
        return try session.saveWebsiteLogin(draft, replacing: nil, host: host)
    }

    func testLoginHostIsNotASuffixOrArbitrarySubdomainMatch() {
        let account = ProfilePlatformAccount(platform: host)
        XCTAssertTrue(account.matchesLoginHost(host))
        XCTAssertTrue(account.matchesLoginHost("www.example.org"))
        for site in ["wrongexample.org", "example.org.invalid", "login.example.org"] {
            XCTAssertFalse(account.matchesLoginHost(site))
        }
        XCTAssertEqual(ProfilePlatformAccount.loginHost(URL(string: "https://EXAMPLE.org:443/path")), host)
        for value in ["http://example.org", "https://example.org:8443", "https://user@example.org", "about:blank", "file:///example.org"] {
            XCTAssertNil(ProfilePlatformAccount.loginHost(URL(string: value)))
        }
    }

    func testSaveUpdateRefreshAndProfileIsolation() async throws {
        var sync = [String]()
        session.onProfilesDidChange = { sync.append($0) }
        let account = try save()
        XCTAssertThrowsError(try save())
        let repo = environment.workspace.profiles
        let first = try XCTUnwrap(repo.record(id: session.profile.id))
        let other = Profile(name: "Other", mode: .persistent)
        try repo.insert(other)
        let otherSession = try environment.makeSession(profile: other, loginCredentials: credentials)
        XCTAssertTrue(try otherSession.websiteLogins(for: host).isEmpty)
        XCTAssertEqual(first.accounts, [account])
        XCTAssertEqual(account.password, "sample-only")
        XCTAssertNil(account.passwordReference)
        XCTAssertTrue(try String(contentsOf: environment.root.appendingPathComponent("profiles.json"), encoding: .utf8).contains("sample-only"))
        let copy = try environment.makeSession(profile: first, loginCredentials: credentials)
        let initial = try await account.resolvedPassword(in: copy.loginCredentials)
        XCTAssertEqual(initial, "sample-only")
        try repo.mutate(id: first.id) { $0.notes = "unchanged" }
        let edit = ProfileAccountDraft(account: account, password: "replacement-only")
        let updated = try session.saveWebsiteLogin(edit, replacing: account, host: host)
        XCTAssertEqual(updated.id, account.id)
        XCTAssertEqual(updated.password, "replacement-only")
        XCTAssertNil(updated.passwordReference)
        XCTAssertEqual(try copy.websiteLogins(for: host), [updated])
        XCTAssertEqual(try repo.record(id: first.id)?.notes, "unchanged")
        XCTAssertThrowsError(try session.saveWebsiteLogin(edit, replacing: account, host: host))
        XCTAssertEqual(sync, Array(repeating: ProfilesSyncNotification.workspaceScope(for: environment.root), count: 2))
    }

    func testExplicitPasswordUpdateWhenOldKeychainItemIsInaccessible() throws {
        struct Denied: CredentialStore {
            let oldKeys: Set<String>
            let store: InMemoryCredentialStore
            func password(forKey key: String) throws -> String? {
                if oldKeys.contains(key) { throw CredentialStoreError.keychain(-25308) }
                return try store.password(forKey: key)
            }
            func setPassword(_ password: String, forKey key: String) throws { try store.setPassword(password, forKey: key) }
            func removePassword(forKey key: String) throws { try store.removePassword(forKey: key) }
        }
        let initial = ProfileAccountDraft(account: .init(platform: host, username: "sample"), password: "sample-only", twoFactor: "MZXW6===")
        let old = try session.saveWebsiteLogin(initial, replacing: nil, host: host)
        let oldFactor = ProfilePlatformAccount.credentialKey(for: try XCTUnwrap(old.twoFactorReference))
        let store = Denied(oldKeys: [oldFactor], store: credentials)
        let reopened = try environment.makeSession(profile: session.profile, loginCredentials: store)
        reopened.onProfilesDidChange = { _ in }
        XCTAssertThrowsError(try environment.workspace.profiles.delete(id: session.profile.id, credentials: store))
        var clearFactor = ProfileAccountDraft(account: old, password: "replacement")
        clearFactor.account.twoFactorReference = nil
        XCTAssertThrowsError(try reopened.saveWebsiteLogin(clearFactor, replacing: old, host: host))
        let draft = ProfileAccountDraft(account: old, password: "reentered-fixture", twoFactor: "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ")
        let saved = try reopened.saveWebsiteLogin(draft, replacing: old, host: host)
        let newFactor = ProfilePlatformAccount.credentialKey(for: try XCTUnwrap(saved.twoFactorReference))
        XCTAssertEqual(try store.password(forKey: newFactor), draft.twoFactor)
        XCTAssertEqual(try credentials.password(forKey: oldFactor), initial.twoFactor)
        XCTAssertEqual(saved.password, "reentered-fixture")
        XCTAssertNil(saved.passwordReference)
        XCTAssertEqual(try session.websiteLogins(for: host), [saved])
    }

    private func loginPage(_ html: String) async throws -> BrowserWindowController {
        let controller = session.openWindow(url: nil)
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        controller.window.makeKeyAndOrderFront(nil)
        let url = try XCTUnwrap(URL(string: "https://example.org/login"))
        controller.webView.loadHTMLString("<!doctype html><title>Login fixture</title>" + html, baseURL: url)
        // XCTest 没有启动 AppKit 的事件循环，需派发窗口激活事件才能实测原生文本输入。
        for _ in 0..<80 {
            while let event = NSApp.nextEvent(matching: .appKitDefined, until: .distantPast, inMode: .default, dequeue: true) {
                NSApp.sendEvent(event)
            }
            if controller.loginHost != nil && controller.window.isKeyWindow { break }
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertTrue(controller.window.isKeyWindow)
        XCTAssertEqual(controller.loginHost, host)
        return controller
    }

    private func expectAutomaticFill(_ c: BrowserWindowController, _ condition: String, line: UInt = #line) async throws {
        for _ in 0..<40 {
            if try await c.webView.evaluateJavaScript(condition) as? Bool == true { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        let form = WebsiteLoginForm(host: host)
        let found = try await form.isPresent(in: c.webView)
        let field = try await form.focusedField(in: c.webView)
        XCTFail("Login did not fill on its own: present=\(found) focus=\(String(describing:field)) key=\(c.window.isKeyWindow) responder=\(c.window.firstResponder === c.webView)", line: line)
    }

    func testAutomaticallyFillsBothFieldsOnLoadWithoutFocusingOrClicking() async throws {
        try save()
        let c = try await loginPage("""
        <form method="post" action="/login"><input type="email" autocomplete="username">
        <input type="password" autocomplete="current-password"><button>Log in</button></form>
        """)
        XCTAssertTrue(c.webView.configuration.userContentController.userScripts.isEmpty)
        XCTAssertTrue(c.window.toolbar?.items.contains { $0.itemIdentifier.rawValue == "logins" } == true)
        try await expectAutomaticFill(c, "document.forms[0][0].value === 'user@example.org' && document.forms[0][1].value === 'sample-only'")
        XCTAssertNil(c.loginPopover)
        XCTAssertEqual(c.webView.url?.path, "/login")
    }

    func testSeparatePasswordStepAndRefuseStaleRecord() async throws {
        let login = try save()
        let c = try await loginPage("<form method='post'><input type='password' autocomplete='current-password' autofocus><button>Sign in</button></form>")
        try await expectAutomaticFill(c, "document.querySelector('input').value === 'sample-only'")
        try environment.workspace.profiles.mutate(id: session.profile.id, credentials: credentials) { $0.accounts = [] }
        do { try await c.fillLogin(login, host: host); XCTFail("Removed account reused") }
        catch WebsiteLoginError.changed {}
    }

    func testAutofillSeesAccountAddedByManagerAfterLaunch() async throws {
        let draft = ProfileAccountDraft(account: .init(platform: host, username: "user@example.org"), password: "fixture")
        var secrets = [UUID: String]()
        draft.addSecrets(to: &secrets)
        try environment.workspace.profiles.mutate(id: session.profile.id, accountSecrets: secrets, credentials: credentials) {
            $0.accounts = [try draft.validated(original: nil)]
        }
        XCTAssertTrue(session.profile.accounts.isEmpty)
        let c = try await loginPage("<form method='post'><label>Password</label><input type='password' autocomplete='current-password' autofocus><button>Sign in</button></form>")
        try await expectAutomaticFill(c, "document.querySelector('input').value === 'fixture'")
        XCTAssertEqual(session.profile.accounts.first?.password, "fixture")
        XCTAssertNil(session.profile.accounts.first?.passwordReference)
    }

    func testAutomaticPasswordStepSkipsHelpButton() async throws {
        try save()
        let c = try await loginPage("""
        <form method="post" action="/login"><input autocomplete="username" autofocus>
        <button type="button">Help</button><input type="password" autocomplete="current-password"></form>
        """)
        try await expectAutomaticFill(c, "document.forms[0][0].value === 'user@example.org' && document.forms[0][2].value === 'sample-only'")
    }

    func testPasswordStepAfterSameDocumentRouteChange() async throws {
        try save()
        let c = try await loginPage("<form method='post'><input autocomplete='username'><button>Next</button></form>")
        try await expectAutomaticFill(c, "document.forms[0][0].value === 'user@example.org'")
        _ = try await c.webView.evaluateJavaScript("""
        document.forms[0].innerHTML = '<input type="password" autocomplete="current-password"><button>Submit</button>';
        document.forms[0][0].focus();
        history.pushState(null, '', '/login/password');
        """)
        try await expectAutomaticFill(c, "document.forms[0][0].value === 'sample-only'")
    }

    func testVerificationStepOffersConfiguredAccountWithoutWritingCode() async throws {
        var account = ProfilePlatformAccount(platform: host, username: "user@example.org")
        let reference = UUID()
        account.twoFactorReference = reference
        try environment.workspace.profiles.mutate(id: session.profile.id, accountSecrets: [reference: "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ"], credentials: credentials) {
            $0.accounts = [account]
        }
        let c = try await loginPage("<form method='post'><input autocomplete='one-time-code' inputmode='numeric' autofocus><button>Next</button></form>")
        for _ in 0..<40 where c.loginPopover == nil { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertTrue(c.loginPopover?.isShown == true)
        let empty = try await c.webView.evaluateJavaScript("document.querySelector('input').value === ''")
        XCTAssertEqual(empty as? Bool, true)
        c.loginPopover?.close()
    }

    func testVerificationStepExcludesCrossSiteFormsAndHiddenCodes() async throws {
        let c = try await loginPage("""
        <form method="post" action="https://other.example.org/login"><input autocomplete="one-time-code"><button>Next</button></form>
        <form method="post"><input hidden name="otp"><button>Next</button></form>
        """)
        let visible = try await WebsiteLoginForm(host: host).requestsVerificationCode(in: c.webView)
        XCTAssertFalse(visible)
        XCTAssertNil(c.loginPopover)
    }

    func testDelayedUsernameStepFillsWithoutShortcut() async throws {
        try save()
        let c = try await loginPage("""
        <form method="post" action="https://example.org/login"><input name="email" type="email" autocomplete="username" hidden><button>Next</button></form>
        <script>setTimeout(() => document.querySelector('input').hidden = false, 130)</script>
        """)
        try await expectAutomaticFill(c, "document.querySelector('input').value === 'user@example.org'")
    }

    func testDoesNotOverwriteExistingUsernameOrFillItsPassword() async throws {
        try save()
        let c = try await loginPage("""
        <form method="post"><input name="username" value="other" autofocus><input type="password"><button>Sign in</button></form>
        """)
        try await Task.sleep(for: .milliseconds(250))
        let intact = try await c.webView.evaluateJavaScript("document.forms[0][0].value === 'other' && !document.forms[0][1].value")
        XCTAssertEqual(intact as? Bool, true)
    }

    func testMultipleAccountsOfferChoiceOnLoadWithoutFilling() async throws {
        try save()
        let another = ProfileAccountDraft(account: .init(platform: host, username: "another"), password: "another-fixture")
        _ = try session.saveWebsiteLogin(another, replacing: nil, host: host)
        let c = try await loginPage("<form method='post'><input name='username'><input type='password'><button>Login</button></form>")
        for _ in 0..<30 where c.loginPopover == nil { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(c.loginPopover?.isShown == true)
        let empty = try await c.webView.evaluateJavaScript("!document.forms[0][0].value && !document.forms[0][1].value")
        XCTAssertEqual(empty as? Bool, true)
        c.loginPopover?.close()
    }

    func testShortcutFillsSingleStepAndOffersChoiceForMultipleLogins() async throws {
        let c = try await loginPage("<input autocomplete='username' autofocus>")
        try save()
        let menu = NSMenu()
        let paste = NSMenuItem()
        paste.identifier = .init(BrowserContextMenu.ID.paste)
        menu.addItem(paste)
        BrowserContextMenu.customize(menu, target: c.webView)
        XCTAssertEqual(menu.items.last?.action, #selector(BrowserActions.autofillLogin(_:)))
        c.autofillLogin(nil)
        var filled = false
        for _ in 0..<40 {
            filled = try await c.webView.evaluateJavaScript("document.querySelector('input').value === 'user@example.org'") as? Bool == true
            if filled { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(filled)
        let another = ProfileAccountDraft(account: .init(platform: host, username: "another"), password: "another-fixture")
        _ = try session.saveWebsiteLogin(another, replacing: nil, host: host)
        c.autofillLogin(nil)
        XCTAssertTrue(c.loginPopover?.isShown == true)
        c.webView(c.webView, didStartProvisionalNavigation: nil)
        XCTAssertNil(c.loginPopover)
    }

    func testRefusesNewPasswordOtherOriginAndFrames() async throws {
        let login = try save()
        let c = try await loginPage("""
        <input id="new" type="password" autocomplete="new-password" autofocus>
        <form action="https://other.example.org/login"><input id="other" type="password" autocomplete="current-password"></form>
        <iframe srcdoc="<input type='password'>"></iframe>
        """)
        let detected = try await WebsiteLoginForm(host: host).isPresent(in: c.webView)
        XCTAssertFalse(detected)
        for focus in ["document.querySelector('#new')", "document.querySelector('#other')", "document.querySelector('iframe').contentDocument.querySelector('input')"] {
            _ = try await c.webView.evaluateJavaScript(focus + ".focus()")
            do { try await c.fillLogin(login, host: host); XCTFail("Unexpected fill") }
            catch WebsiteLoginError.focus {}
            let untouched = try await c.webView.evaluateJavaScript(focus + ".value.length === 0")
            XCTAssertEqual(untouched as? Bool, true)
        }
    }
}
