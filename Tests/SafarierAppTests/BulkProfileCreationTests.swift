import XCTest
import SafarierCore
@testable import Safarier

@MainActor
final class BulkProfileCreationTests: XCTestCase {
    private var root: URL!
    private var workspace: SafarierWorkspace!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        workspace = SafarierWorkspace(root: root)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testQuickCreateAtLimitUsesIndependentProfilesAndTabs() async throws {
        let model = ManagerModel(workspace: workspace, credentials: InMemoryCredentialStore())
        let batch = model.bulkProfiles
        batch.editor.values.outboundKind = .direct
        batch.numbering = BulkProfileNumbering(prefix: " QA ", first: "0", count: "1000")
        let group = ProfileGroup(name: "Batch")
        let tag = ProfileTag(name: "QA", color: .purple)
        batch.editor.values.newOptions = ProfileOrganization(groups: [group], tags: [tag])
        batch.editor.values.groupID = group.id
        batch.editor.values.tagIDs = [tag.id]
        batch.editor.values.mode = .ephemeral
        batch.editor.values.startupTabs = [StartupTabDraft(url: "https://example.com", isEnabled: false)]
        await batch.create(using: model)

        let profiles = try workspace.profiles.all()
        XCTAssertNil(batch.error)
        XCTAssertTrue(batch.failures.isEmpty)
        XCTAssertEqual(model.organization, ProfileOrganization(groups: [group], tags: [tag]))
        XCTAssertTrue(profiles.allSatisfy { $0.groupID == group.id && $0.tagIDs == [tag.id] })
        XCTAssertEqual(batch.created, 1000)
        XCTAssertEqual(profiles.compactMap { model.profileNumbers[$0.id] }, Array(0..<1000))
        XCTAssertEqual(Set(profiles.map(\.id)).count, 1000)
        XCTAssertEqual(profiles.map(\.name), (0..<1000).map { "QA-\($0)" })
        XCTAssertTrue(profiles.allSatisfy { $0.mode == .ephemeral && $0.startupTabs.first?.isEnabled == false })
        XCTAssertEqual(Set(profiles.compactMap { $0.startupTabs.first?.id }).count, 1000)
        await batch.create(using: model)
        XCTAssertEqual(try workspace.profiles.all().count, 1000)
        let editor = batch.editor
        batch.reset()
        XCTAssertTrue(editor.values.startupTabs.isEmpty)
        XCTAssertEqual(batch.created, 0)
    }

    func testInvalidNumberingNameAndTabsLeaveNoProfiles() async throws {
        let model = ManagerModel(workspace: workspace, credentials: InMemoryCredentialStore())
        let batch = model.bulkProfiles
        for (first, count) in [("1", "0"), ("1", "1001"), ("-1", "1"), (String(Int.max), "2")] {
            batch.numbering = BulkProfileNumbering(prefix: "New", first: first, count: count)
            await batch.create(using: model)
            XCTAssertNotNil(batch.error)
            XCTAssertEqual(batch.total, 0)
        }
        batch.numbering = BulkProfileNumbering(prefix: String(repeating: "A", count: 62), first: "9", count: "2")
        await batch.create(using: model)
        XCTAssertNotNil(batch.error)
        batch.numbering.prefix = "New"
        batch.editor.values.startupTabs = [StartupTabDraft(url: "")]
        await batch.create(using: model)
        XCTAssertNotNil(batch.error)
        XCTAssertTrue(try workspace.profiles.all().isEmpty)
    }

    func testCredentialFailureRetriesOnlyFailedID() async throws {
        let credentials = FailSecondCredentialWrite()
        let model = ManagerModel(workspace: workspace, credentials: credentials)
        let batch = model.bulkProfiles
        batch.numbering = BulkProfileNumbering(prefix: "QA", first: "8", count: "3")
        batch.editor.values.outboundKind = .proxy
        batch.editor.values.proxyHost = "192.0.2.1"
        batch.editor.values.proxyUsername = "sample"
        batch.editor.values.proxyPassword = "fixture-only"
        await batch.create(using: model)
        let first = try workspace.profiles.all()
        XCTAssertEqual(first.map(\.name), ["QA-8", "QA-10"])
        XCTAssertEqual(batch.created, 2)
        XCTAssertEqual(batch.failures.map(\.profile.name), ["QA-9"])
        let failedID = try XCTUnwrap(batch.failures.first?.id)
        await batch.retry(using: model)

        let all = try workspace.profiles.all()
        XCTAssertEqual(all.map(\.id), first.map(\.id) + [failedID])
        XCTAssertTrue(batch.failures.isEmpty)
        XCTAssertEqual(batch.created, 3)
        for profile in all {
            XCTAssertTrue(profile.followProxyLanguages && profile.followProxyTimeZone)
            XCTAssertEqual(try credentials.password(forKey: ProfileProxy.credentialKey(for: profile.id)), "fixture-only")
        }
        XCTAssertFalse(try String(contentsOf: root.appendingPathComponent("profiles.json"), encoding: .utf8).contains("fixture-only"))
    }

    func testRetryChecksThatSharedProxyStillExists() async throws {
        let model = ManagerModel(workspace: workspace, credentials: InMemoryCredentialStore())
        let proxy = ProxySettings(name: "QA", kind: .socks5, host: "192.0.2.1", port: 1080)
        try workspace.insertProxy(proxy)
        let batch = model.bulkProfiles
        batch.editor.values.outboundKind = .proxy
        batch.editor.values.proxySource = .saved
        batch.editor.values.proxyID = proxy.id
        let lockFile = root.appendingPathComponent("profiles.json.lock")
        try FileManager.default.createDirectory(at: lockFile, withIntermediateDirectories: true)
        await batch.create(using: model)
        let id = try XCTUnwrap(batch.failures.first?.id)
        try FileManager.default.removeItem(at: lockFile)
        _ = try workspace.proxies.delete(id: proxy.id)
        await batch.retry(using: model)
        XCTAssertEqual(batch.failures.map(\.id), [id])
        XCTAssertTrue(try workspace.profiles.all().isEmpty)
        try workspace.insertProxy(proxy)
        await batch.retry(using: model)
        XCTAssertEqual(try workspace.profiles.record(id: id)?.proxyID, proxy.id)
        XCTAssertTrue(batch.failures.isEmpty)
    }
}

private final class FailSecondCredentialWrite: CredentialStore, @unchecked Sendable {
    private let lock = NSLock()
    private var writes = 0
    private let storage = InMemoryCredentialStore()

    func password(forKey key: String) throws -> String? { try storage.password(forKey: key) }
    func removePassword(forKey key: String) throws { try storage.removePassword(forKey: key) }

    func setPassword(_ password: String, forKey key: String) throws {
        try lock.withLock {
            writes += 1
            if writes == 2 { throw CredentialStoreError.keychain(-1) }
            try storage.setPassword(password, forKey: key)
        }
    }
}
