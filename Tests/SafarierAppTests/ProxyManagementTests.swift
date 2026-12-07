import XCTest
import SafarierCore
import SafarierNetwork
import SafarierWebKit
@testable import Safarier

@MainActor
final class ProxyManagementTests: XCTestCase {
    private var root: URL!
    private var workspace: SafarierWorkspace!
    private var credentials: InMemoryCredentialStore!
    private var model: ManagerModel!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        workspace = SafarierWorkspace(root: root)
        credentials = InMemoryCredentialStore()
        model = ManagerModel(workspace: workspace, credentials: credentials)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testAuthenticatedProxyIsReusableAndUsesExistingWebKitPath() throws {
        let proxy = ProxySettings(name: "Shared", kind: .httpConnect, host: "127.0.0.1", port: 8080, username: "user")
        try model.saveProxy(proxy, password: "secret-password", isNew: true)
        XCTAssertEqual(try credentials.password(forKey: proxy.credentialKey), "secret-password")
        XCTAssertFalse(try String(contentsOf: root.appendingPathComponent("proxies.json"), encoding: .utf8).contains("secret-password"))
        for name in ["One", "Two"] {
            let profile = Profile(name: name, mode: .ephemeral, proxyID: proxy.id)
            try model.save(profile, isNew: true)
            let output = try WebViewConfigurationFactory(credentials: credentials).make(profile: profile, proxy: proxy)
            XCTAssertEqual(output.configuration.websiteDataStore.proxyConfigurations.count, 1)
            XCTAssertNil(profile.customOutboundJSON)
        }
        XCTAssertEqual(model.profiles(using: proxy).count, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: workspace.singboxDirectory.path))
        var edited = proxy
        edited.kind = .socks5
        edited.host = "proxy.example"
        try model.saveProxy(edited, password: nil, isNew: false)
        XCTAssertEqual(try workspace.proxies.record(id: proxy.id), edited)
        XCTAssertEqual(try credentials.password(forKey: proxy.credentialKey), "secret-password")
        XCTAssertEqual(try workspace.profiles.all().map(\.proxyID), [proxy.id, proxy.id])
    }

    func testQuickProxyEditCopiesCredentialOnlyToSameEndpointAndPreservesLatestMetadata() async throws {
        let source = ProxySettings(name: "Shared", kind: .httpConnect, host: "192.0.2.20", port: 8080, username: "sample")
        try model.saveProxy(source, password: "sample-private-key", isNew: true)
        let profile = Profile(name: "Environment", mode: .ephemeral, proxyID: source.id)
        try workspace.profiles.insert(profile)
        var draft = ProfileEditorValues(original: profile)
        draft.copyProxyParameters(from: source)
        draft.ipLookupService = .ipFoxy
        XCTAssertTrue(draft.proxyPassword.isEmpty)
        XCTAssertEqual(try draft.outbound(), .privateProxy(source.privateProxy))
        try workspace.profiles.mutate(id: profile.id) { $0.notes = "Another window" }
        try await model.updateProfileProxy(for: profile, values: draft)
        let saved = try XCTUnwrap(workspace.profiles.record(id: profile.id))
        XCTAssertEqual(saved.notes, "Another window")
        XCTAssertEqual(ProfileEditorValues(original: saved).ipLookupService, .ipFoxy)
        XCTAssertEqual(saved.outbound, .privateProxy(source.privateProxy))
        let key = ProfileProxy.credentialKey(for: profile.id)
        XCTAssertEqual(try credentials.password(forKey: key), "sample-private-key")
        XCTAssertEqual(try credentials.password(forKey: source.credentialKey), "sample-private-key")
        XCTAssertFalse(try String(contentsOf: root.appendingPathComponent("profiles.json"), encoding: .utf8).contains("sample-private-key"))
        draft.proxyHost = "192.0.2.31"
        XCTAssertNil(try model.profileProxyPassword(for: draft))
        do {
            try await model.updateProfileProxy(for: saved, values: draft)
            XCTFail("Changing endpoint must require a new credential")
        } catch ProxyManagementError.missingPassword {}
        XCTAssertEqual(try workspace.profiles.record(id: profile.id), saved)
        XCTAssertEqual(try credentials.password(forKey: key), "sample-private-key")
    }

    func testLookupServicePersistsThroughCreateAndCopyAndConflictingQuickEdits() async throws {
        var draft = ProfileEditorValues(original: nil)
        XCTAssertEqual(draft.ipLookupService, .ip2Location)
        XCTAssertEqual(draft.outboundKind, .proxy)
        XCTAssertEqual(draft.proxyKind, .socks5)
        draft.proxyHost = "192.0.2.1"
        draft.name = "Example"
        draft.ipLookupService = .ipAPI
        let original = try draft.profile(original: nil)
        try workspace.profiles.insert(original)
        let stored = try XCTUnwrap(workspace.profiles.record(id: original.id))
        XCTAssertEqual(stored.ipLookupService, .ipAPI)
        XCTAssertEqual(stored.duplicated(name: "Copy").ipLookupService, .ipAPI)
        var quickDraft = ProfileEditorValues(original: stored)
        quickDraft.ipLookupService = .ip2Location
        try workspace.profiles.mutate(id: stored.id) { $0.ipLookupService = .ipFoxy }
        do {
            try await model.updateProfileProxy(for: stored, values: quickDraft)
            XCTFail("不能覆盖另一个窗口选择的渠道")
        } catch ProfileQuickEditError.fieldChanged {}
        XCTAssertEqual(try workspace.profiles.record(id: stored.id)?.ipLookupService, .ipFoxy)
        let legacy = #"{"id":"00000000-0000-0000-0000-000000000001","name":"Legacy","mode":"persistent","createdAt":0}"#
        XCTAssertEqual(try JSONDecoder().decode(Profile.self, from: Data(legacy.utf8)).ipLookupService, .ip2Location)
    }

    func testQuickProxyEditKeepsChainedBindingAndRejectsAnExternallyChangedOutbound() async throws {
        let entry = ProxySettings(name: "Entry", kind: .socks5, host: "192.0.2.1", port: 1080)
        let exit = ProxySettings(name: "Exit", kind: .httpConnect, host: "192.0.2.2", port: 8080, upstream: .proxy(entry.id))
        try workspace.insertProxy(entry)
        try workspace.insertProxy(exit)
        let profile = Profile(name: "Environment", mode: .ephemeral, proxyID: exit.id)
        try workspace.profiles.insert(profile)
        var draft = ProfileEditorValues(original: profile)
        draft.copyProxyParameters(from: exit)
        XCTAssertEqual(try draft.outbound(), .proxy(exit.id))
        draft.outboundKind = .direct
        try workspace.profiles.mutate(id: profile.id) { $0.setOutbound(.proxy(entry.id)) }
        do {
            try await model.updateProfileProxy(for: profile, values: draft)
            XCTFail("Changed outbound must be preserved")
        } catch ProfileQuickEditError.fieldChanged {}
        XCTAssertEqual(try workspace.profiles.record(id: profile.id)?.outbound, .proxy(entry.id))
    }

    func testCreationReportsMissingSavedChainOrSubscriptionAtItsControl() async throws {
        let exit = ProxySettings(name: "Unresolved", kind: .socks5, host: "192.0.2.2", port: 1080, upstream: .proxy(UUID()))
        try workspace.proxies.insert(exit)
        let editor = model.newProfileEditor
        editor.values.name = "Example"
        editor.values.outboundKind = .proxy
        editor.values.proxySource = .saved
        editor.values.proxyID = exit.id
        let savedChain = await editor.save(using: model, selectSavedProfile: false)
        XCTAssertFalse(savedChain)
        XCTAssertEqual(editor.errorField, .proxy)
        editor.values.outboundKind = .node
        editor.values.subscriptionID = UUID()
        editor.values.nodeName = "Missing"
        let savedNode = await editor.save(using: model, selectSavedProfile: false)
        XCTAssertFalse(savedNode)
        XCTAssertEqual(editor.errorField, .subscription)
        XCTAssertTrue(try workspace.profiles.all().isEmpty)
    }

    func testQuickProxyEditRedirectsPendingDraftToNetworkSection() async throws {
        let original = Profile(name: "Environment", mode: .ephemeral)
        try workspace.profiles.insert(original)
        model.reload()
        model.editor(for: original).values.notes = "Pending changes"
        var draft = ProfileEditorValues(original: original)
        draft.outboundKind = .proxy
        draft.proxyHost = "192.0.2.1"
        do {
            try await model.updateProfileProxy(for: original, values: draft)
            XCTFail("Profile with pending fields must return to its editor")
        } catch ProfileQuickEditError.fieldChanged {}
        XCTAssertEqual(model.profileEditorFocus, .outbound)
        XCTAssertEqual(model.selection, .profile(original.id))
        XCTAssertEqual(try workspace.profiles.record(id: original.id), original)
    }

    func testPasswordReplacementAuthenticationRemovalAndDelete() throws {
        var proxy = ProxySettings(name: "Auth", kind: .socks5, host: "127.0.0.1", port: 1080, username: "user")
        XCTAssertThrowsError(try model.saveProxy(proxy, password: nil, isNew: true))
        XCTAssertTrue(try workspace.proxies.all().isEmpty)
        try model.saveProxy(proxy, password: "old", isNew: true)
        try model.saveProxy(proxy, password: "new", isNew: false)
        XCTAssertEqual(try credentials.password(forKey: proxy.credentialKey), "new")
        proxy.username = nil
        try model.saveProxy(proxy, password: nil, isNew: false)
        XCTAssertNil(try credentials.password(forKey: proxy.credentialKey))
        proxy.username = "user"
        try model.saveProxy(proxy, password: "again", isNew: false)
        try model.deleteProxy(proxy)
        XCTAssertTrue(model.proxies.isEmpty)
        XCTAssertNil(try credentials.password(forKey: proxy.credentialKey))
        XCTAssertNil(model.selection)
    }

    func testDeleteChecksLatestProfileReferencesAndKeepsCredentials() throws {
        let proxy = ProxySettings(name: "Used", kind: .socks5, host: "127.0.0.1", port: 1080, username: "user")
        try model.saveProxy(proxy, password: "secret", isNew: true)
        // 模拟 CLI 在管理器刷新前添加引用。
        let profile = Profile(name: "CLI profile", mode: .ephemeral, proxyID: proxy.id)
        try workspace.profiles.insert(profile)
        XCTAssertTrue(model.profiles.isEmpty)
        XCTAssertThrowsError(try model.deleteProxy(proxy))
        XCTAssertNotNil(try workspace.proxies.record(id: proxy.id))
        XCTAssertEqual(try credentials.password(forKey: proxy.credentialKey), "secret")
    }

    func testMetadataWriteFailureRestoresOriginalPassword() throws {
        let proxy = ProxySettings(name: "Before", kind: .socks5, host: "127.0.0.1", port: 1080, username: "user")
        try model.saveProxy(proxy, password: "old", isNew: true)
        let lock = root.appendingPathComponent("proxies.json.lock")
        try FileManager.default.removeItem(at: lock)
        try FileManager.default.createDirectory(at: lock, withIntermediateDirectories: true)
        var edited = proxy
        edited.name = "After"
        XCTAssertThrowsError(try model.saveProxy(edited, password: "new", isNew: false))
        XCTAssertEqual(try workspace.proxies.record(id: proxy.id), proxy)
        XCTAssertEqual(try credentials.password(forKey: proxy.credentialKey), "old")
    }

    func testCredentialFailureDoesNotSaveMetadata() throws {
        struct UnavailableCredentials: CredentialStore {
            func password(forKey key: String) throws -> String? { nil }
            func setPassword(_ password: String, forKey key: String) throws { throw CredentialStoreError.keychain(-1) }
            func removePassword(forKey key: String) throws {}
        }
        let model = ManagerModel(workspace: workspace, credentials: UnavailableCredentials())
        let proxy = ProxySettings(name: "Auth", kind: .socks5, host: "127.0.0.1", port: 1080, username: "user")
        XCTAssertThrowsError(try model.saveProxy(proxy, password: "secret", isNew: true))
        XCTAssertTrue(try workspace.proxies.all().isEmpty)
    }

    func testLegacyCustomOutboundIsPreservedWhenChoosingAnotherProxy() throws {
        let json = #"{"type":"http","server":"proxy.example","server_port":8080,"username":"user","password":"secret"}"#
        let old = Profile(name: "Previous manual config", mode: .ephemeral, customOutboundJSON: json)
        try workspace.profiles.insert(old)
        model.reload()
        XCTAssertEqual(model.profile(old.id)?.customOutboundJSON, json)
        XCTAssertEqual(model.duplicate(old)?.customOutboundJSON, json)
        let proxy = ProxySettings(name: "Shared", kind: .httpConnect, host: "proxy.example", port: 8080)
        try model.saveProxy(proxy, password: nil, isNew: true)
        var switched = old
        switched.customOutboundJSON = nil
        switched.proxyID = proxy.id
        try model.save(switched, isNew: false)
        XCTAssertEqual(try workspace.profiles.record(id: old.id)?.proxyID, proxy.id)
        XCTAssertNil(try workspace.profiles.record(id: old.id)?.customOutboundJSON)
    }

    func testUpstreamReferencesProtectUnusedProxiesAndSubscriptions() throws {
        var entry = ProxySettings(name: "Entry", kind: .socks5, host: "192.0.2.1", port: 1080)
        try model.saveProxy(entry, password: nil, isNew: true)
        var exit = ProxySettings(name: "Exit", kind: .httpConnect, host: "192.0.2.2", port: 8080, upstream: .proxy(entry.id))
        try model.saveProxy(exit, password: nil, isNew: true)
        XCTAssertThrowsError(try model.deleteProxy(entry))
        XCTAssertEqual(model.proxies(using: entry).map(\.id), [exit.id])
        entry.upstream = .custom(#"{"type":"socks","server":"192.0.2.3","server_port":1080}"#)
        XCTAssertThrowsError(try model.saveProxy(entry, password: nil, isNew: false))
        let subscription = Subscription(name: "Entry nodes", url: URL(string: "https://example.com/sub")!, nodes: [
            SubscriptionNode(name: "Node", type: .socks, server: "192.0.2.3", serverPort: 1080),
        ])
        try workspace.subscriptions.insert(subscription)
        exit.upstream = .node(subscriptionID: subscription.id, name: "Node")
        try model.saveProxy(exit, password: nil, isNew: false)
        model.delete(subscription)
        XCTAssertNotNil(try workspace.subscriptions.record(id: subscription.id))
        XCTAssertNotNil(model.message)
        try model.deleteProxy(entry)
        exit.upstream = nil
        try model.saveProxy(exit, password: nil, isNew: false)
        model.delete(subscription)
        XCTAssertNil(try workspace.subscriptions.record(id: subscription.id))
    }

    func testChainedProxyCannotBeAppliedDirectlyToWebKit() throws {
        let proxy = ProxySettings(name: "Chain", kind: .socks5, host: "192.0.2.1", port: 1080, upstream: .proxy(UUID()))
        XCTAssertThrowsError(try ProxyConfigurationBuilder.makeConfiguration(for: proxy, password: nil)) {
            XCTAssertEqual($0 as? ProxyConfigurationError, .unresolvedChain)
        }
        for kind in ProxyKind.allCases {
            let single = ProxySettings(name: "Single", kind: kind, host: "192.0.2.1", port: 1080)
            XCTAssertFalse(try ProxyConfigurationBuilder.makeConfiguration(for: single, password: nil).allowFailover)
        }
    }

    func testInvalidCustomUpstreamDoesNotReplaceSavedConfigOrPassword() async throws {
        guard SingboxProcessManager.locateExecutable() != nil else { throw XCTSkip("本机没有 sing-box") }
        let proxy = ProxySettings(name: "Original", kind: .socks5, host: "192.0.2.1", port: 1080, username: "user")
        try model.saveProxy(proxy, password: "old-password", isNew: true)
        var draft = proxy
        draft.upstream = .custom(#"{"type":"socks","server":"192.0.2.2","server_port":1080,"invalid_option":true}"#)
        do {
            try await model.saveProxyValidated(draft, password: "new-password", isNew: false)
            XCTFail("无效自定义前置不能覆盖旧配置")
        } catch { }
        XCTAssertEqual(try workspace.proxies.record(id: proxy.id), proxy)
        XCTAssertEqual(try credentials.password(forKey: proxy.credentialKey), "old-password")
        draft.upstream = .custom(#"{"type":"socks","server":"192.0.2.2","server_port":1080}"#)
        try await model.saveProxyValidated(draft, password: nil, isNew: false)
        XCTAssertNotNil(try workspace.proxies.record(id: proxy.id)?.upstream)
        XCTAssertEqual(try credentials.password(forKey: proxy.credentialKey), "old-password")
    }
}
