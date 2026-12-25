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
                     "username": "00123", "password": "  fixture-<&>one_x0041_  ", "fakey": "sample-factor",
                     "cookie": "sample-skipped", "proxy": "192.0.2.1:1080:sample:fixture-only", "proxyid": "17",
                     "remark": "Line 1\nLine 2 & 3", "ipchecker": "IPFoxy"]
        let second = ["group": "team", "name": "Two", "proxytype": "direct"]
        let invalid = ["name": "Invalid", "proxyid": "17"]
        try ProfileExportTarget.writeWorkbook([headers] + [first, second, invalid].map { fields in
            headers.map { fields[$0] ?? "" }
        }, sheetName: "user_list", textColumns: true, to: url)
        let model = ManagerModel(workspace: workspace, credentials: credentials)
        let batch = model.bulkProfiles
        batch.method = .table
        await batch.read(.workbook(url), proxies: [])
        XCTAssertNil(batch.error)
        XCTAssertEqual(batch.importRows.map(\.number), [2, 3, 4])
        XCTAssertEqual(batch.importRows[0].skipped, ["id", "cookie", "proxyid"])
        let account = try XCTUnwrap(batch.importRows[0].profile?.accounts.first)
        XCTAssertEqual(account.password, first["password"])
        XCTAssertNil(account.passwordReference)
        let factorKey = ProfilePlatformAccount.credentialKey(for: try XCTUnwrap(account.twoFactorReference))
        XCTAssertNil(try credentials.password(forKey: factorKey))
        XCTAssertNil(batch.importRows[2].profile)
        XCTAssertNotNil(batch.importRows[2].error)
        XCTAssertTrue(try workspace.profiles.all().isEmpty)
        await batch.importTable(using: model)
        let profiles = try workspace.profiles.all()
        XCTAssertEqual(profiles.map(\.name), ["One", "Two"])
        XCTAssertTrue(profiles.allSatisfy { $0.deviceModel.flatMap(MacDeviceModel.preset) != nil })
        XCTAssertEqual(batch.created, 2)
        XCTAssertTrue(batch.failures.isEmpty)
        XCTAssertEqual(model.organization.groups.map(\.name), ["Team"])
        XCTAssertEqual(profiles.compactMap(\.groupID), Array(repeating: model.organization.groups[0].id, count: 2))
        XCTAssertEqual(profiles.compactMap { model.profileNumbers[$0.id] }, [0, 1])
        let saved = profiles[0]
        XCTAssertEqual(saved.notes, "Line 1\nLine 2 & 3")
        XCTAssertEqual(saved.accounts.first?.platform, "example.org")
        XCTAssertEqual(saved.accounts.first?.username, "00123")
        XCTAssertEqual(saved.accounts, [account])
        XCTAssertTrue(profiles[1].accounts.isEmpty)
        XCTAssertEqual(saved.accounts.first?.password, first["password"])
        XCTAssertEqual(try credentials.password(forKey: factorKey), first["fakey"])
        XCTAssertNil(try workspace.pendingCookieImports.load(for: saved.id))
        XCTAssertEqual(saved.privateProxy?.kind, .socks5)
        XCTAssertEqual(saved.ipLookupService, .ipFoxy)
        XCTAssertEqual(try credentials.password(forKey: ProfileProxy.credentialKey(for: saved.id)), "fixture-only")
        let metadata = try String(contentsOf: root.appendingPathComponent("profiles.json"), encoding: .utf8)
        XCTAssertFalse(metadata.contains("sample-skipped"))
        XCTAssertFalse(metadata.contains("fixture-only"))
        XCTAssertTrue(metadata.contains("fixture-<&>one"))
        XCTAssertFalse(metadata.contains("sample-factor"))
        await batch.importTable(using: model)
        XCTAssertEqual(try workspace.profiles.all().count, 2)
    }

    func testAccountOnlyPasteAcceptsChineseHeadersAndPreservesQuotedPassword() async throws {
        let model = ManagerModel(workspace: workspace, credentials: credentials)
        let batch = model.bulkProfiles
        batch.method = .table
        await batch.read(.text("账户,密码,平台\n00123,\"  fixture,\"\"value\"\"  \",HTTPS://EXAMPLE.ORG/\nsecond,,example.org"), proxies: [])
        XCTAssertNil(batch.error)
        await batch.importTable(using: model)
        let profiles = try workspace.profiles.all()
        XCTAssertEqual(profiles.map(\.name), [L10n.text("环境-%lld", 2), L10n.text("环境-%lld", 3)])
        let accounts = profiles.flatMap(\.accounts)
        XCTAssertEqual(accounts.map(\.username), ["00123", "second"])
        XCTAssertEqual(accounts.map(\.platform), ["example.org", "example.org"])
        XCTAssertEqual(accounts.first?.password, "  fixture,\"value\"  ")
        XCTAssertNil(accounts.first?.passwordReference)
        XCTAssertNil(accounts.last?.passwordReference)
        XCTAssertThrowsError(try ProfileImportTable.prepare(ProfileImportWorkbook.pasted("平台,账号,username\nexample.org,a,b"), proxies: []))
    }

    func testWorkbookImportUnquotesWrappedSecretsWithoutChangingTheirContents() async throws {
        let url = root.appendingPathComponent("wrapped-secrets.xlsx")
        let headers = ["name", "platform", "username", "password", "fakey", "proxytype", "proxy"]
        try ProfileExportTarget.writeWorkbook([
            headers,
            ["Sample", "example.org", "user", "\"fixture-password\"", "\"fixture-factor\"",
             "socks5", "192.0.2.1:1080:proxy-user:\"fixture-proxy-password\""]
        ], sheetName: "user_list", textColumns: true, to: url)

        let model = ManagerModel(workspace: workspace, credentials: credentials)
        let batch = model.bulkProfiles
        batch.method = .table
        await batch.read(.workbook(url), proxies: [])

        let row = try XCTUnwrap(batch.importRows.first)
        let account = try XCTUnwrap(row.profile?.accounts.first)
        XCTAssertEqual(account.password, "fixture-password")
        let factor = try XCTUnwrap(account.twoFactorReference)
        XCTAssertEqual(row.accountSecrets[factor], "fixture-factor")
        XCTAssertEqual(row.proxyPassword, "fixture-proxy-password")
    }

    func testInvalidAccountOrProxyDoesNotKeepSecretsOrCreateEmptyProfile() throws {
        let lines = try ProfileImportWorkbook.pasted("""
        name,platform,username,password,fakey,proxyid
        No platform,,,fixture-one,,
        No platform either,,,,fixture-two,
        Bad domain,invalid,first,fixture-three,,
        Bad proxy,example.org,second,fixture-four,fixture-five,unknown
        """)
        let rows = try ProfileImportTable.prepare(lines, proxies: [])
        XCTAssertEqual(rows.count, 4)
        for row in rows {
            XCTAssertNil(row.profile)
            XCTAssertTrue(row.accountSecrets.isEmpty)
            XCTAssertFalse(try XCTUnwrap(row.error).contains("fixture-"))
        }
    }

    func testAccountFieldCombinationsKeepOnlyValidReferences() throws {
        let header = ProfileImportLine(number: 1, cells: ["name", "platform", "username", "password", "fakey", "proxyid"])
        // 三种平台输入 × 账号、密码、密钥是否填写 × 代理是否有效，共 48 种组合。
        for domain in ["", "invalid", "example.com"] {
            for flags in 0..<16 {
                let username = flags & 1 == 0 ? "" : "sample"
                let password = flags & 2 == 0 ? "" : "fixture-password"
                let factor = flags & 4 == 0 ? "" : "fixture-factor"
                let proxyID = flags & 8 == 0 ? "" : "unresolved"
                let line = ProfileImportLine(number: 2, cells: ["Sample", domain, username, password, factor, proxyID])
                let row = try XCTUnwrap(ProfileImportTable.prepare([header, line], proxies: []).first)
                let valid = flags == 0 && domain.isEmpty || (domain == "example.com" && proxyID.isEmpty)
                XCTAssertEqual(row.profile != nil, valid)
                XCTAssertEqual(row.error == nil, valid)
                guard valid && !domain.isEmpty else {
                    XCTAssertTrue(row.accountSecrets.isEmpty)
                    XCTAssertTrue(row.profile?.accounts.isEmpty ?? true)
                    continue
                }
                let account = try XCTUnwrap(row.profile?.accounts.first)
                XCTAssertEqual(account.username, username)
                XCTAssertEqual(account.password, password.isEmpty ? nil : password)
                XCTAssertEqual(account.twoFactorReference.flatMap { row.accountSecrets[$0] }, factor.isEmpty ? nil : factor)
                XCTAssertEqual(row.accountSecrets.count, factor.isEmpty ? 0 : 1)
            }
        }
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

    func testFillExistingWorkbookKeepsOldProfileAndIsIdempotent() async throws {
        let group = ProfileGroup(name: "Team")
        let old = Profile(name: "One", mode: .persistent, privateProxy: .init(kind: .socks5, host: "192.0.2.1", port: 1080),
                          startURL: URL(string: "https://example.com/home"), notes: "Edited", groupID: group.id,
                          accounts: [.init(platform: "example.net"), .init(platform: "example.com", username: "00123")])
        try workspace.profiles.saveProfiles([old], creating: .init(groups: [group]), credentials: credentials)
        let model = ManagerModel(workspace: workspace, credentials: credentials)
        let original = try XCTUnwrap(model.profiles.first)
        let number = model.profileNumbers[old.id]
        let url = root.appendingPathComponent("original.xlsx")
        try ProfileExportTarget.writeWorkbook([
            ["name", "group", "platform", "username", "password", "fakey", "remark", "proxyid"],
            ["One", "team", "HTTPS://EXAMPLE.COM/", "00123", "  fixture-new  ", "fixture-factor", "Old", "missing-proxy"]
        ], sheetName: "user_list", to: url)
        let batch = model.bulkProfiles
        batch.method = .table
        batch.fillExisting = true
        await batch.read(.workbook(url), proxies: [], profiles: model.profiles, groups: model.organization.groups)
        let preview = try XCTUnwrap(batch.importRows.first)
        XCTAssertEqual(preview.original, original)
        XCTAssertEqual(preview.profile?.deviceModel, original.deviceModel)
        XCTAssertEqual(preview.skipped, ["remark", "proxyid"])
        let accountPassword = try XCTUnwrap(preview.profile?.accounts.last?.password)
        let factor = try XCTUnwrap(preview.profile?.accounts.last?.twoFactorReference)
        XCTAssertEqual(try workspace.profiles.all(), [original])
        await batch.importTable(using: model)
        XCTAssertEqual(batch.created, 1)
        var expected = original
        expected.accounts[1].password = accountPassword
        expected.accounts[1].twoFactorReference = factor
        XCTAssertEqual(try workspace.profiles.all(), [expected])
        XCTAssertEqual(model.profileNumbers[old.id], number)
        XCTAssertEqual(expected.accounts[1].password, "  fixture-new  ")
        XCTAssertEqual(try credentials.password(forKey: ProfilePlatformAccount.credentialKey(for: factor)), "fixture-factor")
        XCTAssertTrue(try String(contentsOf: root.appendingPathComponent("profiles.json"), encoding: .utf8).contains("fixture-new"))

        batch.reset()
        await batch.read(.workbook(url), proxies: [], profiles: model.profiles, groups: model.organization.groups)
        let repeated = try XCTUnwrap(batch.importRows.first)
        XCTAssertNil(repeated.error)
        XCTAssertNil(repeated.profile)
        XCTAssertTrue(repeated.accountSecrets.isEmpty)
        await batch.importTable(using: model)
        XCTAssertEqual(batch.total, 0)
        XCTAssertEqual(try workspace.profiles.all(), [expected])
    }

    func testFillExistingOnlyAddsMissingFieldsAndHandlesEmptyAccounts() async throws {
        struct WriteOnly: CredentialStore {
            let values: InMemoryCredentialStore
            func password(forKey key: String) throws -> String? {
                XCTFail("Import must not read existing credentials")
                return nil
            }
            func setPassword(_ password: String, forKey key: String) throws {
                try values.setPassword(password, forKey: key)
            }
            func removePassword(forKey key: String) throws { XCTFail("Unexpected removal") }
        }
        let model = ManagerModel(workspace: workspace, credentials: WriteOnly(values: credentials))
        let batch = model.bulkProfiles
        batch.method = .table
        await batch.read(.text("name,platform,username,password\nOne,example.com,user,fixture-saved\nTwo,,,\nThree,example.org,,"), proxies: [])
        await batch.importTable(using: model)
        let old = model.profiles
        let saved = try XCTUnwrap(old.first?.accounts.first?.password)
        batch.reset()
        batch.fillExisting = true
        await batch.read(.text("""
        名称,平台,账号,密码,2FA 密钥
        ,example.com,user,fixture-do-not-use,fixture-new
        Two,example.net,second,fixture-second,
        Three,example.org,third,fixture-third,
        """), proxies: [], profiles: old)
        XCTAssertEqual(batch.importRows.compactMap(\.original?.id), old.map(\.id))
        XCTAssertEqual(batch.importRows.first?.accountSecrets.count, 1)
        await batch.importTable(using: model)
        XCTAssertEqual(batch.created, 3)
        XCTAssertEqual(model.profiles.map(\.id), old.map(\.id))
        let accounts = model.profiles.flatMap(\.accounts)
        XCTAssertEqual(accounts.map(\.username), ["user", "second", "third"])
        XCTAssertEqual(accounts.last?.id, old.last?.accounts.first?.id)
        XCTAssertEqual(accounts.first?.password, saved)
        XCTAssertNil(accounts.first?.passwordReference)
        let factor = try XCTUnwrap(accounts.first?.twoFactorReference)
        XCTAssertEqual(try credentials.password(forKey: ProfilePlatformAccount.credentialKey(for: factor)), "fixture-new")
    }

    func testFillExistingRejectsUnmatchedAmbiguousAndRepeatedTargets() throws {
        let group = ProfileGroup(name: "First")
        let first = Profile(name: "Same", mode: .persistent, groupID: group.id,
                            accounts: [.init(platform: "example.com", username: "user")])
        let second = first.duplicated(name: "Same")
        var other = first.duplicated(name: "Same")
        other.groupID = nil
        let lines = try ProfileImportWorkbook.pasted("""
        name,group,platform,username,password
        Same,,example.com,user,fixture-ambiguous
        Same,First,example.com,other,fixture-other
        Missing,,example.com,user,fixture-name
        Same,Missing,example.com,user,fixture-group
        Same,First,example.com,user,fixture-repeated
        Same,First,example.com,user,fixture-conflict
        Same,未分组,example.com,user,fixture-match
        """)
        let rows = try ProfileImportTable.prepare(lines, proxies: [], existing: [first, other], groups: [group])
        XCTAssertTrue(rows.dropLast().allSatisfy { $0.profile == nil && $0.accountSecrets.isEmpty && $0.error != nil })
        XCTAssertEqual(rows.last?.profile?.id, other.id)
        let ambiguous = try ProfileImportTable.prepare([lines[0], lines[5]], proxies: [], existing: [first, second], groups: [group])
        XCTAssertNil(ambiguous.first?.profile)
        XCTAssertNotNil(ambiguous.first?.error)
    }

    func testFillExistingSwitchOrStalePreviewCannotWrite() async throws {
        let old = Profile(name: "One", mode: .persistent, accounts: [.init(platform: "example.com", username: "user")])
        try workspace.profiles.insert(old)
        let model = ManagerModel(workspace: workspace, credentials: credentials)
        let batch = model.bulkProfiles
        batch.method = .table
        let source = BulkProfileCreation.TableSource.text("platform,username,password\nexample.com,user,fixture-late")
        await batch.read(source, proxies: [])
        batch.fillExisting = true
        XCTAssertTrue(batch.importRows.isEmpty)
        await batch.read(source, proxies: [], profiles: model.profiles)
        let importedPassword = try XCTUnwrap(batch.importRows.first?.profile?.accounts.first?.password)
        try workspace.profiles.mutate(id: old.id) { $0.accounts[0].username = "changed" }
        await batch.importTable(using: model)
        XCTAssertEqual(batch.failures.map(\.id), [old.id])
        XCTAssertEqual(batch.created, 0)
        XCTAssertEqual(importedPassword, "fixture-late")
        XCTAssertEqual(try workspace.profiles.all().flatMap(\.accounts).map(\.username), ["changed"])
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
        let factorKey = "profile-account." + first.newTwoFactorReference.uuidString
        XCTAssertEqual(saved.accounts[0].password, "sample-first")
        XCTAssertNil(saved.accounts[0].passwordReference)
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
        XCTAssertEqual(edited.accounts[0].password, "sample-replacement")
        XCTAssertNil(edited.accounts[0].passwordReference)
        XCTAssertEqual(try credentials.password(forKey: factorKey), "sample-second")
        XCTAssertEqual(try workspace.profiles.record(id: copy.id)?.accounts, saved.accounts)
        _ = try workspace.profiles.delete(id: copy.id, credentials: credentials)
        XCTAssertNil(try credentials.password(forKey: factorKey))
        let metadata = try String(contentsOf: root.appendingPathComponent("profiles.json"), encoding: .utf8)
        for secret in ["sample-second", "sample-discarded"] {
            XCTAssertFalse(metadata.contains(secret))
        }
        XCTAssertFalse(metadata.contains("sample-first"))
        XCTAssertTrue(metadata.contains("sample-replacement"))
        editor.values.accounts[0].account.platform = "example.org/private"
        let invalid = await editor.save(using: model, selectSavedProfile: false)
        XCTAssertFalse(invalid)
        XCTAssertEqual(editor.errorSection, .accounts)
        XCTAssertEqual(try workspace.profiles.record(id: saved.id), edited)
        _ = try workspace.profiles.delete(id: saved.id, credentials: credentials)
        XCTAssertNil(try credentials.password(forKey: factorKey))
    }
}
