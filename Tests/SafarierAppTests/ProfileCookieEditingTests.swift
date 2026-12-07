import XCTest
import SafarierCore
import SafarierWebKit
@testable import Safarier

@MainActor
final class ProfileCookieEditingTests: XCTestCase {
    private var root: URL!
    private var model: ManagerModel!
    private var storeIDs = [UUID]()

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("cookie-edit-\(UUID())")
        model = ManagerModel(workspace: SafarierWorkspace(root: root), credentials: InMemoryCredentialStore())
    }

    override func tearDown() async throws {
        let stores = DataStoreManager()
        let existing = Set(await stores.persistentIdentifiers())
        for id in storeIDs where existing.contains(id) { try await stores.removePersistentData(for: id) }
        storeIDs.removeAll()
        try? FileManager.default.removeItem(at: root)
    }

    private func profile(_ mode: ProfileMode) throws -> Profile {
        let item = Profile(name: "Example", mode: mode)
        try model.workspace.profiles.insert(item)
        model.reload()
        if mode == .persistent { storeIDs.append(item.id) }
        return item
    }

    private func cookie(_ name: String, value: String, path: String = "/") throws -> ProfileCookie {
        let props: [HTTPCookiePropertyKey: Any] = [.name: name, .value: value, .path: path, .domain: ".example.com",
            .expires: Date(timeIntervalSince1970: 2_000_000_000), .secure: "TRUE", HTTPCookiePropertyKey("HttpOnly"): "TRUE",
            .sameSitePolicy: HTTPCookieStringPolicy.sameSiteStrict]
        return ProfileCookie(cookie: try XCTUnwrap(HTTPCookie(properties: props)))
    }

    func testPersistentEditsPreserveAttributesAndRemoveBothSources() async throws {
        let item = try profile(.persistent)
        let keep = try cookie("flag", value: "initial", path: "/account")
        let remove = try cookie("flag", value: "remove")
        let extra = try cookie("other", value: "outside")
        _ = try await DataStoreManager().applyCookies(removing: [], setting: [keep.cookie, remove.cookie], for: item.id)
        let both = try remove.replacingValue("pending")
        try model.workspace.pendingCookieImports.stage(try XCTUnwrap(ProfileCookieSnapshot(pending: [both.id: both]).encodedPending()), for: item.id)
        let initial = try await model.loadCookies(for: item)
        XCTAssertEqual(initial.effective[remove.id]?.cookie.value, "pending")
        let editor = model.editor(for: item)
        let baseline = try XCTUnwrap(initial.stored[keep.id])
        let changed = try baseline.replacingValue("edited")
        editor.cookieDraft = ProfileCookieDraft(initial)
        editor.cookieDraft?.entries[keep.id] = changed
        editor.cookieDraft?.entries[remove.id] = nil
        editor.values.notes = "Saved together"
        _ = try await DataStoreManager().applyCookies(removing: [], setting: [extra.cookie], for: item.id)

        let saved = await editor.save(using: model, selectSavedProfile: false)
        XCTAssertTrue(saved, editor.errorText ?? "")
        let current = try await model.loadCookies(for: item)
        let readback = try XCTUnwrap(current.stored[keep.id]?.cookie)
        XCTAssertEqual(readback.value, "edited")
        XCTAssertTrue(readback.isHTTPOnly)
        XCTAssertTrue(readback.isSecure)
        XCTAssertEqual(readback.path, "/account")
        XCTAssertEqual(readback.expiresDate, baseline.cookie.expiresDate)
        XCTAssertEqual(readback.sameSitePolicy, baseline.cookie.sameSitePolicy)
        XCTAssertNil(current.effective[remove.id])
        XCTAssertEqual(current.stored[extra.id]?.cookie.value, "outside")
        XCTAssertNil(current.pendingFile)
        XCTAssertEqual(try model.workspace.profiles.record(id: item.id)?.notes, "Saved together")
    }

    func testConflictAndMetadataFailureLeaveExistingCookiesAndDraftIntact() async throws {
        let item = try profile(.persistent)
        let old = try cookie("token", value: "old")
        _ = try await DataStoreManager().applyCookies(removing: [], setting: [old.cookie], for: item.id)
        let editor = model.editor(for: item)
        let before = try await model.loadCookies(for: item)
        editor.cookieDraft = ProfileCookieDraft(before)
        editor.cookieDraft?.entries[old.id] = try old.replacingValue("draft")
        var external = item
        external.notes = "External"
        try model.workspace.profiles.update(external)
        let rejected = await editor.save(using: model, selectSavedProfile: false)
        XCTAssertFalse(rejected)
        let rolledBack = try await model.loadCookies(for: item)
        XCTAssertEqual(rolledBack.stored[old.id]?.cookie.value, "old")
        XCTAssertEqual(editor.cookieDraft?.entries[old.id]?.cookie.value, "draft")

        editor.reset(to: external)
        editor.cookieDraft = ProfileCookieDraft(rolledBack)
        editor.cookieDraft?.entries[old.id] = nil
        _ = try await DataStoreManager().applyCookies(removing: [], setting: [try old.replacingValue("newer").cookie], for: item.id)
        let conflicting = await editor.save(using: model, selectSavedProfile: false)
        XCTAssertFalse(conflicting)
        XCTAssertEqual(editor.errorText, ProfileCookieError.conflict.localizedDescription)
        let preserved = try await model.loadCookies(for: item)
        XCTAssertEqual(preserved.stored[old.id]?.cookie.value, "newer")
        XCTAssertTrue(editor.hasChanges)
        editor.reset(to: external)
        XCTAssertFalse(editor.hasChanges)
    }

    func testEphemeralEditUsesOnlyPendingFileAndRefusesLockedProfile() async throws {
        let item = try profile(.ephemeral)
        let imports = model.workspace.pendingCookieImports
        try imports.stage(.init(raw: "one=1; two=2", targetDomain: "example.com"), for: item.id)
        let editor = model.editor(for: item)
        editor.cookieDraft = try await ProfileCookieDraft(model.loadCookies(for: item))
        let first = try XCTUnwrap(editor.cookieDraft?.entries.values.first { $0.id.name == "one" })
        editor.cookieDraft?.entries[first.id] = nil
        editor.values.cookieText = "three=3"
        editor.values.cookieDomain = "example.com"
        let lock = try ProfileLock.acquire(profileID: item.id, in: model.workspace.locksDirectory)
        let busy = await editor.save(using: model, selectSavedProfile: false)
        lock.release()
        XCTAssertFalse(busy)
        XCTAssertEqual(try imports.load(for: item.id)?.raw, "one=1; two=2")
        let saved = await editor.save(using: model, selectSavedProfile: false)
        XCTAssertTrue(saved, editor.errorText ?? "")
        let current = try await model.loadCookies(for: item)
        XCTAssertEqual(Set(current.pending.keys.map(\.name)), ["two", "three"])
        XCTAssertTrue(current.stored.isEmpty)
        let persistentIDs = await DataStoreManager().persistentIdentifiers()
        XCTAssertFalse(persistentIDs.contains(item.id))
    }

    func testPersistentSessionCookieSurvivesClosingManagerUntilNextLaunch() async throws {
        let item = try profile(.persistent)
        let workspace = model.workspace
        let editor = model.editor(for: item)
        editor.cookieDraft = try await ProfileCookieDraft(model.loadCookies(for: item))
        editor.values.cookieText = "session=first"
        editor.values.cookieDomain = "example.com"
        let saved = await editor.save(using: model, selectSavedProfile: false)
        XCTAssertTrue(saved, editor.errorText ?? "")
        model = nil

        let reopened = ManagerModel(workspace: workspace, credentials: InMemoryCredentialStore())
        let snapshot = try await reopened.loadCookies(for: item)
        XCTAssertTrue(snapshot.stored.isEmpty)
        let cookie = try XCTUnwrap(snapshot.pending.values.first?.cookie)
        XCTAssertTrue(cookie.isSessionOnly)
        XCTAssertEqual(cookie.name, "session")
        XCTAssertEqual(cookie.value, "first")
    }
}
