import XCTest
import SafarierCore
@testable import Safarier

@MainActor
final class ProfileTableImportTests: XCTestCase {
    private var root: URL!
    private var workspace: SafarierWorkspace!
    private let credentials = InMemoryCredentialStore()

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        workspace = SafarierWorkspace(root: root)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }

    func testWorkbookPreviewThenImportValidRowsWithGroupAndPrivateProxy() async throws {
        let url = root.appendingPathComponent("sample.xlsx")
        let headers = ProfileImportTable.headers
        let first = ["id": "47", "name": "One", "group": "Team", "platform": "HTTPS://EXAMPLE.ORG/",
                     "username": "00123", "password": "sample-skipped", "fakey": "sample-skipped",
                     "cookie": "sample-skipped", "proxy": "192.0.2.1:1080:sample:fixture-only", "proxyid": "17",
                     "remark": "Line 1\nLine 2 & 3", "ipchecker": "IPFoxy"]
        let second = ["group": "team", "name": "Two", "proxytype": "direct"]
        let invalid = ["name": "Invalid", "proxyid": "17"]
        try ProfileExportTarget.writeWorkbook([headers] + [first, second, invalid].map { fields in
            headers.map { fields[$0] ?? "" }
        }, sheetName: "user_list", to: url)
        let model = ManagerModel(workspace: workspace, credentials: credentials)
        let batch = model.bulkProfiles
        batch.method = .table
        await batch.read(.workbook(url), proxies: [])
        XCTAssertNil(batch.error)
        XCTAssertEqual(batch.importRows.map(\.number), [2, 3, 4])
        XCTAssertEqual(batch.importRows[0].skipped, ["id", "password", "fakey", "cookie", "proxyid"])
        XCTAssertNil(batch.importRows[2].profile)
        XCTAssertNotNil(batch.importRows[2].error)
        XCTAssertTrue(try workspace.profiles.all().isEmpty)
        await batch.importTable(using: model)
        let profiles = try workspace.profiles.all()
        XCTAssertEqual(profiles.map(\.name), ["One", "Two"])
        XCTAssertEqual(batch.created, 2)
        XCTAssertTrue(batch.failures.isEmpty)
        XCTAssertEqual(model.organization.groups.map(\.name), ["Team"])
        XCTAssertEqual(profiles.compactMap(\.groupID), Array(repeating: model.organization.groups[0].id, count: 2))
        XCTAssertEqual(profiles.compactMap { model.profileNumbers[$0.id] }, [0, 1])
        let saved = profiles[0]
        XCTAssertEqual(saved.notes, "Line 1\nLine 2 & 3")
        XCTAssertEqual(saved.accounts.first?.platform, "example.org")
        XCTAssertEqual(saved.accounts.first?.username, "00123")
        XCTAssertNil(saved.accounts.first?.twoFactorReference)
        XCTAssertNil(saved.accounts.first?.passwordReference)
        XCTAssertNil(try workspace.pendingCookieImports.load(for: saved.id))
        XCTAssertEqual(saved.privateProxy?.kind, .socks5)
        XCTAssertEqual(saved.ipLookupService, .ipFoxy)
        XCTAssertEqual(try credentials.password(forKey: ProfileProxy.credentialKey(for: saved.id)), "fixture-only")
        let metadata = try String(contentsOf: root.appendingPathComponent("profiles.json"), encoding: .utf8)
        XCTAssertFalse(metadata.contains("sample-skipped"))
        XCTAssertFalse(metadata.contains("fixture-only"))
        await batch.importTable(using: model)
        XCTAssertEqual(try workspace.profiles.all().count, 2)
    }

    func testMalformedAndQuotedPasteAndUnresolvedProxyStayInPreview() throws {
        let lines = try ProfileImportWorkbook.pasted("\u{feff}name,remark,proxytype,proxy,proxyurl\r\nFirst,\"note, with \"\"quote\"\"\nnext\",,,\nMissing,,socks5,,\nUnknown,,https,192.0.2.1:443,\nEndpoint,,,http://192.0.2.1:80/refresh,\nRefresh,,,,http://example.org/\n")
        let rows = try ProfileImportTable.prepare(lines, proxies: [])
        XCTAssertEqual(rows.map(\.number), [2, 4, 5, 6, 7])
        XCTAssertEqual(rows.first?.profile?.notes, "note, with \"quote\"\nnext")
        XCTAssertTrue(rows.dropFirst().allSatisfy { $0.error != nil && $0.profile == nil })
        XCTAssertThrowsError(try ProfileImportWorkbook.pasted("name\n\"unfinished"))
        XCTAssertThrowsError(try ProfileImportTable.prepare(ProfileImportWorkbook.pasted("name,name\nx,x"), proxies: []))
        XCTAssertThrowsError(try ProfileImportTable.prepare(ProfileImportWorkbook.pasted("name"), proxies: []))
    }

    func testRetryOnlyFailedImportRowPreservesNumberAndGroup() async throws {
        let model = ManagerModel(workspace: workspace, credentials: credentials)
        let proxy = ProxySettings(name: "Saved", kind: .socks5, host: "192.0.2.2", port: 1080)
        try workspace.insertProxy(proxy)
        let batch = model.bulkProfiles
        batch.method = .table
        let pasted = "name\tgroup\tproxyid\nOne\tTeam\t\nTwo\tTeam\t" + proxy.id.uuidString
        await batch.read(.text(pasted), proxies: [proxy])
        let id = try XCTUnwrap(batch.importRows.last?.profile?.id)
        _ = try workspace.proxies.delete(id: proxy.id)
        await batch.importTable(using: model)
        XCTAssertEqual(batch.created, 1)
        XCTAssertEqual(batch.failures.map(\.id), [id])
        try workspace.insertProxy(proxy)
        await batch.retry(using: model)
        XCTAssertEqual(batch.created, 2)
        XCTAssertTrue(batch.failures.isEmpty)
        XCTAssertEqual(try workspace.profiles.record(id: id)?.proxyID, proxy.id)
        XCTAssertEqual(model.organization.groups.count, 1)
        batch.reset()
        XCTAssertTrue(batch.importRows.isEmpty)
        XCTAssertTrue(batch.failures.isEmpty)
    }

    func testPlatformDraftCancelEditCopyAndLastReferenceCleanup() async throws {
        let model = ManagerModel(workspace: workspace, credentials: credentials)
        let editor = ProfileEditorState(original: nil)
        editor.values.name = "Accounts"
        editor.values.outboundKind = .direct
        editor.values.languageSource = .system
        editor.values.timeZoneSource = .system
        var first = ProfileAccountDraft(account: ProfilePlatformAccount(platform: "EXAMPLE.ORG", username: "sample"))
        first.password = "sample-first"
        first.twoFactor = "sample-second"
        editor.values.accounts = [first, ProfileAccountDraft(account: .init(platform: "example.net"))]
        let created = await editor.save(using: model, selectSavedProfile: false)
        XCTAssertTrue(created, editor.errorText ?? "")
        let saved = try XCTUnwrap(editor.original)
        XCTAssertEqual(saved.accounts.map(\.platform), ["example.org", "example.net"])
        let passwordKey = "profile-account." + first.newPasswordReference.uuidString
        let factorKey = "profile-account." + first.newTwoFactorReference.uuidString
        XCTAssertEqual(try credentials.password(forKey: passwordKey), "sample-first")
        XCTAssertEqual(try credentials.password(forKey: factorKey), "sample-second")
        editor.values.accounts.removeLast()
        editor.values.accounts[0].password = "sample-discarded"
        editor.reset(to: saved)
        XCTAssertEqual(editor.values.accounts.count, 2)
        XCTAssertFalse(editor.hasChanges)
        let copy = try XCTUnwrap(model.duplicate(saved))
        editor.values.accounts[0].password = "sample-replacement"
        editor.values.accounts[0].account.twoFactorReference = nil
        let updated = await editor.save(using: model, selectSavedProfile: false)
        XCTAssertTrue(updated, editor.errorText ?? "")
        let edited = try XCTUnwrap(editor.original)
        let nextKey = "profile-account." + (try XCTUnwrap(edited.accounts[0].passwordReference)).uuidString
        XCTAssertNotEqual(nextKey, passwordKey)
        XCTAssertEqual(try credentials.password(forKey: nextKey), "sample-replacement")
        XCTAssertEqual(try credentials.password(forKey: factorKey), "sample-second")
        XCTAssertEqual(try workspace.profiles.record(id: copy.id)?.accounts, saved.accounts)
        _ = try workspace.profiles.delete(id: copy.id, credentials: credentials)
        XCTAssertNil(try credentials.password(forKey: factorKey))
        XCTAssertNil(try credentials.password(forKey: passwordKey))
        XCTAssertEqual(try credentials.password(forKey: nextKey), "sample-replacement")
        let metadata = try String(contentsOf: root.appendingPathComponent("profiles.json"), encoding: .utf8)
        for secret in ["sample-first", "sample-second", "sample-discarded", "sample-replacement"] {
            XCTAssertFalse(metadata.contains(secret))
        }
        editor.values.accounts[0].account.platform = "example.org/private"
        let invalid = await editor.save(using: model, selectSavedProfile: false)
        XCTAssertFalse(invalid)
        XCTAssertEqual(editor.errorSection, .accounts)
        XCTAssertEqual(try workspace.profiles.record(id: saved.id), edited)
        _ = try workspace.profiles.delete(id: saved.id, credentials: credentials)
        XCTAssertNil(try credentials.password(forKey: nextKey))
    }
}
