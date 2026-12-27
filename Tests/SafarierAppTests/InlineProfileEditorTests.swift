import AppKit
import SwiftUI
import XCTest
import SafarierCore
import SafarierNetwork
@testable import Safarier

@MainActor
final class InlineProfileEditorTests: XCTestCase {
    private var root: URL!
    private var workspace: SafarierWorkspace!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("inline-editor-\(UUID())")
        workspace = SafarierWorkspace(root: root)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func insert(_ name: String) throws -> Profile {
        let profile = Profile(name: name, mode: .persistent)
        try workspace.profiles.insert(profile)
        return profile
    }

    func testNewProfileDraftDefaultsToRandomPresetAndExistingSystemChoiceStaysNil() throws {
        let model = ManagerModel(workspace: workspace)
        let selected = try XCTUnwrap(model.newProfileEditor.values.deviceModel)
        XCTAssertNotNil(MacDeviceModel.preset(selected))

        let existing = Profile(name: "Follow System", mode: .persistent)
        XCTAssertNil(model.editor(for: existing).values.deviceModel)
    }

    func testSelectingNewProfileRerollsDeviceModelWithoutDroppingDraft() throws {
        let model = ManagerModel(workspace: workspace)
        let editor = model.newProfileEditor
        let first = try XCTUnwrap(editor.values.deviceModel)
        editor.values.name = "Draft"

        model.startNewProfile()
        let second = try XCTUnwrap(editor.values.deviceModel)
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(editor.values.name, "Draft")
        XCTAssertEqual(model.selection, .newProfile)

        model.startNewProfile()
        let third = try XCTUnwrap(editor.values.deviceModel)
        XCTAssertNotEqual(second, third)
        XCTAssertEqual(editor.values.name, "Draft")
    }

    func testOrganizationDraftCancelSaveAndDuplicate() async throws {
        let profile = try insert("Sample")
        let model = ManagerModel(workspace: workspace)
        let editor = model.editor(for: profile)
        let group = ProfileGroup(name: "Work")
        let tag = ProfileTag(name: "Review", color: .orange)
        editor.values.newOptions = ProfileOrganization(groups: [group], tags: [tag])
        editor.values.groupID = group.id
        editor.values.tagIDs = [tag.id]
        let draft = editor.values
        editor.reset(to: profile)
        XCTAssertNil(editor.values.groupID)
        XCTAssertEqual(editor.values.newOptions, .init())
        XCTAssertEqual(try workspace.profiles.organizedProfiles().organization, .init())

        editor.values = draft
        let saved = await editor.save(using: model, selectSavedProfile: false)
        XCTAssertTrue(saved)
        let edited = try XCTUnwrap(model.profile(profile.id))
        XCTAssertEqual(edited.tagIDs, [tag.id])
        let copy = try XCTUnwrap(model.duplicate(edited))
        XCTAssertNotEqual(copy.id, edited.id)
        XCTAssertEqual(copy.groupID, group.id)
        XCTAssertEqual(copy.tagIDs, [tag.id])
        let reopened = ManagerModel(workspace: workspace)
        XCTAssertEqual(reopened.organization, draft.newOptions)
        XCTAssertEqual(reopened.editor(for: edited).values.groupID, group.id)
    }

    func testFilterByGroupAndIndividualTagName() {
        let group = ProfileGroup(name: "Design")
        let tags = [ProfileTag(name: "First"), ProfileTag(name: "Second")]
        let profile = Profile(name: "A", mode: .persistent, groupID: group.id, tagIDs: tags.map(\.id))
        var row = ProfileListRow(profile: profile, state: .stopped, outbound: "")
        row.tags = tags
        row.groupName = group.name
        var state = ProfileListState()
        state.groupFilter = .group(group.id)
        state.conditions = [ProfileFilterCondition(field: .tags, comparison: .equals, text: "second")]
        XCTAssertEqual(state.visibleRows([row]).map(\.id), [profile.id])
        state.groupFilter = .ungrouped
        XCTAssertTrue(state.visibleRows([row]).isEmpty)
        state.clearFilters()
        state.search = "design"
        XCTAssertEqual(state.visibleRows([row]).map(\.id), [profile.id])
    }

    func testDraftSurvivesSelectionAndSavesOnlyItsProfile() async throws {
        let first = try insert("First")
        let second = try insert("Second")
        let model = ManagerModel(workspace: workspace)
        let editor = model.editor(for: first)
        editor.values.name = "Renamed"
        editor.values.languageSource = .custom
        editor.values.languages = "en-US, en"
        editor.values.startupTabs = [StartupTabDraft(url: "example.com")]
        editor.values.notes = "A note"
        model.selection = .profile(second.id)
        XCTAssertTrue(model.editor(for: first) === editor)
        XCTAssertTrue(editor.hasChanges)
        XCTAssertEqual(try workspace.profiles.record(id: first.id), first, "草稿不自动写盘")
        let saved = await editor.save(using: model, selectSavedProfile: false)
        XCTAssertTrue(saved)
        let record = try XCTUnwrap(workspace.profiles.record(id: first.id))
        XCTAssertEqual(record.name, "Renamed")
        XCTAssertEqual(record.languages, ["en-US", "en"])
        XCTAssertEqual(record.startURL?.absoluteString, "https://example.com")
        XCTAssertEqual(record.notes, "A note")
        XCTAssertEqual(record.id, first.id)
        XCTAssertEqual(record.mode, first.mode)
        XCTAssertEqual(record.createdAt, first.createdAt)
        XCTAssertEqual(model.selection, .profile(second.id), "保存不把用户拉回原来的环境")
        XCTAssertEqual(try workspace.profiles.record(id: second.id), second)
        XCTAssertFalse(editor.hasChanges)
        XCTAssertFalse(editor.isSaving)
    }

    func testEditPageSurvivesNavigationAndCancelDiscardsOnlyThatDraft() async throws {
        let original = try insert("Original")
        let other = try insert("Other")
        let model = ManagerModel(workspace: workspace)
        XCTAssertNil(model.selection)
        model.selection = .profile(original.id)
        let editor = model.editor(for: original)
        editor.values.notes = "In progress"
        model.newProfileEditor.values.name = "New draft"
        model.selection = .proxies
        model.selection = .profile(original.id)
        XCTAssertTrue(model.editor(for: original) === editor)
        XCTAssertEqual(editor.values.notes, "In progress")
        editor.reset(to: original)
        model.showProfileList()
        XCTAssertFalse(editor.hasChanges)
        XCTAssertEqual(try workspace.profiles.record(id: original.id), original)
        XCTAssertEqual(model.newProfileEditor.values.name, "New draft")

        editor.values.notes = "Saved"
        let saved = await editor.save(using: model, selectSavedProfile: false)
        XCTAssertTrue(saved)
        model.profileList.search = "Original"
        model.profileList.checked = [other.id]
        model.showProfileList(focusing: original.id)
        XCTAssertEqual(model.profileList.search, "Original")
        XCTAssertEqual(model.profileListRevealID, original.id)
        XCTAssertNil(model.profileListScrollRequest)
        XCTAssertEqual(model.selectedProfile?.id, other.id)
        XCTAssertNil(model.selection)
        model.profileList.checked.insert(original.id)
        XCTAssertNil(model.selectedProfile)
        model.finishNewProfile()
        XCTAssertEqual(model.newProfileEditor.values.name, "")
    }

    func testQuickEditUpdatesOnlyItsFieldAndDetectsConflictingEdits() throws {
        let original = try insert("Work")
        let model = ManagerModel(workspace: workspace)
        try workspace.profiles.mutate(id: original.id) { $0.name = "Updated elsewhere" }
        try model.updateProfileField(.notes, for: original, value: "  two\nlines  ")
        let saved = try XCTUnwrap(workspace.profiles.record(id: original.id))
        XCTAssertEqual(saved.name, "Updated elsewhere")
        XCTAssertEqual(saved.notes, "two\nlines")
        XCTAssertThrowsError(try model.updateProfileField(.name, for: original, value: "Old draft")) {
            XCTAssertTrue($0 is ProfileQuickEditError)
        }
        XCTAssertThrowsError(try model.updateProfileField(.name, for: saved, value: "  "))
        XCTAssertEqual(try workspace.profiles.record(id: original.id), saved)
    }

    func testQuickEditReopensPendingDraftAtRequestedField() throws {
        let original = try insert("Work")
        let model = ManagerModel(workspace: workspace)
        let editor = model.editor(for: original)
        editor.values.name = "Unsaved"
        try model.updateProfileField(.notes, for: original, value: "List edit")
        XCTAssertEqual(model.selection, .profile(original.id))
        XCTAssertEqual(model.profileEditorFocus, .notes)
        XCTAssertEqual(editor.values.name, "Unsaved")
        XCTAssertEqual(try workspace.profiles.record(id: original.id), original)
    }

    func testSensitiveCopyExpiresWithoutClearingLaterClipboardContents() async throws {
        let board = NSPasteboard(name: NSPasteboard.Name("safarier.test.\(UUID())"))
        defer { board.releaseGlobally() }
        let marker = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
        XCTAssertTrue(AccountCopyButton.copy("test-value", sensitive: true, to: board, expiresAfter: 0))
        XCTAssertEqual(board.string(forType: .string), "test-value")
        XCTAssertTrue(board.types?.contains(marker) == true)
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertNil(board.string(forType: .string))
        XCTAssertTrue(AccountCopyButton.copy("test-value", sensitive: true, to: board, expiresAfter: 0))
        XCTAssertTrue(AccountCopyButton.copy("newer", sensitive: false, to: board))
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(board.string(forType: .string), "newer")
        XCTAssertFalse(board.types?.contains(marker) == true)
    }

    func testPlatformCellPrefersNamedAccountAndRespectsSelection() {
        let empty = ProfilePlatformAccount(platform: "example.org")
        let filled = ProfilePlatformAccount(platform: "amazon.com", username: "sample@example.org")
        let accounts = [empty, filled]
        XCTAssertEqual(ProfileAccountCell.displayedAccount(in: accounts, selected: nil), filled)
        XCTAssertEqual(ProfileAccountCell.displayedAccount(in: accounts, selected: empty.id), empty)
        XCTAssertEqual(ProfileAccountCell.displayedAccount(in: [filled], selected: empty.id), filled)
        XCTAssertNil(ProfileAccountCell.displayedAccount(in: [], selected: filled.id))
    }

    func testPlatformCellUsesPlainPasswordAndDoesNotTreat2FAAsPassword() {
        let empty = ProfilePlatformAccount(platform: "example.org")
        var account = ProfilePlatformAccount(platform: "example.net")
        for password in [false, true] {
            for factor in [false, true] {
                account.password = password ? "fixture-password" : nil
                account.passwordReference = nil
                account.twoFactorReference = factor ? UUID() : nil
                XCTAssertEqual(account.hasPassword, password)
                XCTAssertEqual(ProfileAccountCell.displayedAccount(in: [empty, account], selected: nil),
                               password || factor ? account : empty)
            }
        }
    }

    func testLegacyPasswordsMigrateInBatchWithoutChanging2FA() async throws {
        let credentials = InMemoryCredentialStore()
        let password = UUID(), secondPassword = UUID(), factor = UUID()
        var account = ProfilePlatformAccount(platform: "example.org", username: "sample")
        account.passwordReference = password
        account.twoFactorReference = factor
        let profile = Profile(name: "Legacy", mode: .persistent, accounts: [account])
        var secondAccount = ProfilePlatformAccount(platform: "example.net", username: "sample-two")
        secondAccount.passwordReference = secondPassword
        let secondProfile = Profile(name: "Legacy two", mode: .persistent, accounts: [secondAccount])
        try workspace.profiles.saveProfiles([profile, secondProfile], creating: .init(),
                                            accountSecrets: [password: "fixture-password", secondPassword: "fixture-password-two", factor: "fixture-factor"],
                                            credentials: credentials)
        let model = ManagerModel(workspace: workspace, credentials: credentials)
        await model.migrateLegacyAccountPasswords()
        let migrated = try XCTUnwrap(workspace.profiles.record(id: profile.id)?.accounts.first)
        XCTAssertEqual(migrated.password, "fixture-password")
        XCTAssertNil(migrated.passwordReference)
        XCTAssertEqual(migrated.twoFactorReference, factor)
        let migratedSecond = try XCTUnwrap(workspace.profiles.record(id: secondProfile.id)?.accounts.first)
        XCTAssertEqual(migratedSecond.password, "fixture-password-two")
        XCTAssertNil(migratedSecond.passwordReference)
        XCTAssertNil(try credentials.password(forKey: ProfilePlatformAccount.credentialKey(for: password)))
        XCTAssertNil(try credentials.password(forKey: ProfilePlatformAccount.credentialKey(for: secondPassword)))
        XCTAssertEqual(try credentials.password(forKey: ProfilePlatformAccount.credentialKey(for: factor)), "fixture-factor")
        let json = try String(contentsOf: root.appendingPathComponent("profiles.json"), encoding: .utf8)
        XCTAssertTrue(json.contains("fixture-password"))
        XCTAssertTrue(json.contains("fixture-password-two"))
        XCTAssertFalse(json.contains("fixture-factor"))
    }

    func testFailedPreviewPreservesBothReferencesWhenEditingUsername() async throws {
        struct Blocked: CredentialStore {
            func password(forKey key: String) throws -> String? { throw CredentialStoreError.keychain(-25308) }
            func setPassword(_ password: String, forKey key: String) throws { XCTFail("Unexpected replacement") }
            func removePassword(forKey key: String) throws { XCTFail("Unexpected removal") }
        }
        let credentials = InMemoryCredentialStore()
        let password = UUID(), factor = UUID()
        var account = ProfilePlatformAccount(platform: "example.org")
        account.passwordReference = password
        account.twoFactorReference = factor
        let original = Profile(name: "Preview", mode: .ephemeral, accounts: [account])
        try workspace.profiles.saveProfiles([original], creating: .init(), accountSecrets: [password: "fixture-password", factor: "fixture-factor"], credentials: credentials)
        let model = ManagerModel(workspace: workspace, credentials: Blocked())
        let key = ProfilePlatformAccount.credentialKey(for: password)
        do {
            _ = try await model.credentialPreview(for: key)
            XCTFail("Blocked preview must not look like an empty value")
        } catch CredentialStoreError.keychain(-25308) {}
        var draft = ProfileEditorValues(original: original)
        draft.accounts[0].account.username = "name@example.org"
        try model.updateProfileAccounts(for: original, values: draft)
        let saved = try XCTUnwrap(try workspace.profiles.record(id: original.id)?.accounts.first)
        XCTAssertEqual(saved.username, "name@example.org")
        XCTAssertEqual(saved.passwordReference, password)
        XCTAssertEqual(saved.twoFactorReference, factor)
        XCTAssertEqual(try credentials.password(forKey: key), "fixture-password")
    }

    func testAccountQuickEditPreservesExistingReferencesAndRejectsStaleDrafts() async throws {
        let credentials = InMemoryCredentialStore()
        let password = UUID(), factor = UUID()
        var first = ProfilePlatformAccount(platform: "amazon.com", username: "sample@example.org")
        first.passwordReference = password
        first.twoFactorReference = factor
        let second = ProfilePlatformAccount(platform: "example.org", username: " second ")
        let initial = Profile(name: "Original", mode: .persistent, privateProxy: .init(kind: .socks5, host: "192.0.2.1", port: 1080),
                              accounts: [first, second])
        let copy = initial.duplicated(name: "Copy")
        try workspace.profiles.saveProfiles([initial, copy], creating: .init(), accountSecrets: [password: "sample-password", factor: "sample-factor"], credentials: credentials)
        let model = ManagerModel(workspace: workspace, credentials: credentials)
        await model.migrateLegacyAccountPasswords()
        let original = try XCTUnwrap(workspace.profiles.record(id: initial.id))
        let migratedCopy = try XCTUnwrap(workspace.profiles.record(id: copy.id))
        XCTAssertEqual(original.accounts[0].password, "sample-password")
        XCTAssertNil(original.accounts[0].passwordReference)
        XCTAssertEqual(migratedCopy.accounts[0].password, "sample-password")
        XCTAssertNil(migratedCopy.accounts[0].passwordReference)
        let full = model.editor(for: original)
        XCTAssertFalse(full.hasChanges)
        let quick = ProfileEditorState(original: original)
        let preview = try await model.credentialPreview(for: ProfilePlatformAccount.credentialKey(for: factor))
        XCTAssertEqual(preview, "sample-factor")
        XCTAssertTrue(quick.values.accountSecrets.isEmpty)
        quick.values.accounts.removeAll()
        quick.reset(to: original)
        XCTAssertEqual(try workspace.profiles.record(id: original.id), original)
        XCTAssertEqual(quick.values.accounts.map(\.account), original.accounts)
        XCTAssertTrue(quick.values.accountSecrets.isEmpty)
        quick.values.startupTabs[0].isEnabled = false
        try workspace.profiles.mutate(id: original.id) { $0.notes = "Concurrent notes" }
        try model.updateProfileAccounts(for: original, values: quick.values)
        let paused = try XCTUnwrap(model.profile(original.id))
        XCTAssertEqual(paused.accounts, original.accounts)
        XCTAssertEqual(paused.notes, "Concurrent notes")
        XCTAssertEqual(paused.privateProxy, original.privateProxy)
        XCTAssertEqual(full.original, paused)
        XCTAssertFalse(full.hasChanges)
        XCTAssertTrue(paused.startupURLs.isEmpty)
        let originalPassword = try await model.credentialPreview(for: ProfilePlatformAccount.credentialKey(for: password))
        XCTAssertNil(originalPassword)
        quick.values.accounts[0].password = "sample-new"
        quick.values.accounts[0].account.username = "new@example.org"
        XCTAssertThrowsError(try model.updateProfileAccounts(for: original, values: quick.values))
        try model.updateProfileAccounts(for: paused, values: quick.values)
        let saved = try XCTUnwrap(workspace.profiles.record(id: original.id))
        XCTAssertEqual(saved.accounts[0].twoFactorReference, factor)
        XCTAssertEqual(saved.accounts[0].password, "sample-new")
        XCTAssertNil(saved.accounts[0].passwordReference)
        XCTAssertEqual(saved.accounts[1], second)
        let sharedPassword = try await model.credentialPreview(for: ProfilePlatformAccount.credentialKey(for: password))
        XCTAssertEqual(sharedPassword, originalPassword)
        XCTAssertEqual(try workspace.profiles.record(id: copy.id), migratedCopy)
        XCTAssertEqual(try credentials.password(forKey: ProfilePlatformAccount.credentialKey(for: factor)), "sample-factor")
        let json = try String(contentsOf: root.appendingPathComponent("profiles.json"), encoding: .utf8)
        XCTAssertTrue(json.contains("sample-new"))
        XCTAssertTrue(json.contains("sample-password"))
        XCTAssertFalse(json.contains("sample-factor"))
        var stale = ProfileEditorValues(original: paused)
        stale.accounts.removeAll()
        XCTAssertThrowsError(try model.updateProfileAccounts(for: paused, values: stale))
        XCTAssertEqual(try workspace.profiles.record(id: saved.id), saved)
    }

    func testManagerOrderTabIsEditableWithoutAddingAnAccountOrRewritingNotes() throws {
        var profile = try insert("Sample")
        profile.notes = "Notes only"
        try workspace.profiles.mutate(id: profile.id) { $0.notes = profile.notes }
        let model = ManagerModel(workspace: workspace, credentials: InMemoryCredentialStore())
        let editor = model.editor(for: profile)
        let orders = try XCTUnwrap(ProfilePlatformAccount(platform: "amazon.com").defaultTab?.url)
        XCTAssertFalse(editor.hasChanges)
        XCTAssertEqual(editor.values.startupTabs.map(\.webURL), [orders])
        XCTAssertEqual(ProfileEditorValues(original: nil).startupTabs.map(\.webURL), [orders])
        var draft = editor.values
        draft.startupTabs.removeAll()
        XCTAssertEqual(try workspace.profiles.record(id: profile.id), profile)
        try model.updateProfileAccounts(for: profile, values: draft)
        let saved = try XCTUnwrap(workspace.profiles.record(id: profile.id))
        XCTAssertTrue(ProfileEditorValues(original: saved).startupTabs.isEmpty)
        XCTAssertTrue(saved.accounts.isEmpty)
        XCTAssertEqual(saved.notes, profile.notes)
        draft.startupTabs = [.init(url: "https://example.org/")]
        XCTAssertThrowsError(try model.updateProfileAccounts(for: profile, values: draft))
    }

    func testAccountDraftStoresNewPasswordInlineAndPreservesMissingLegacyPassword() async throws {
        let credentials = InMemoryCredentialStore()
        let legacyPasswordReference = UUID()
        var legacyAccount = ProfilePlatformAccount(platform: "example.net", username: "legacy@example.org")
        legacyAccount.passwordReference = legacyPasswordReference
        let profile = Profile(name: "Sample", mode: .persistent, accounts: [legacyAccount])
        try workspace.profiles.saveProfiles([profile], creating: .init(),
                                            accountSecrets: [legacyPasswordReference: "fixture-legacy"], credentials: credentials)
        try credentials.removePassword(forKey: ProfilePlatformAccount.credentialKey(for: legacyPasswordReference))
        let model = ManagerModel(workspace: workspace, credentials: credentials)
        await model.migrateLegacyAccountPasswords()
        var values = ProfileEditorValues(original: profile)
        values.accounts.append(.init(account: .init(platform: "amazon.com")))
        XCTAssertEqual(values.startupTabs.count, 1)
        values.accounts[1].account.platform = "example.org"
        XCTAssertTrue(values.startupTabs.isEmpty)
        values.startupTabs = [.init(url: "https://example.org/", isEnabled: false)]
        values.accounts[1].account.platform = "amazon.com"
        values.accounts[0].account.username = "updated@example.org"
        values.accounts[1].password = "fixture-only"
        try model.updateProfileAccounts(for: profile, values: values)
        let saved = try XCTUnwrap(model.profile(profile.id))
        XCTAssertEqual(saved.startupTabs.map(StartupTabDraft.init), values.startupTabs)
        XCTAssertEqual(saved.accounts[0].username, "updated@example.org")
        XCTAssertEqual(saved.accounts[0].passwordReference, legacyPasswordReference)
        XCTAssertNil(saved.accounts[0].password)
        XCTAssertEqual(saved.accounts[1].password, "fixture-only")
        XCTAssertNil(saved.accounts[1].passwordReference)
        let resolvedPassword = try await saved.accounts[1].resolvedPassword(in: credentials)
        XCTAssertEqual(resolvedPassword, "fixture-only")
        do {
            _ = try await ProfilePlatformAccount.secret(for: legacyPasswordReference, in: credentials)
            XCTFail("Missing legacy credential unexpectedly read")
        } catch ProfileAccountError.missingSecret {}
    }

    func testDuplicatingWhileFilteredRequestsRevealWithoutClearingTheFilter() throws {
        let original = try insert("Work")
        let model = ManagerModel(workspace: workspace)
        model.profileList.search = original.id.uuidString
        model.profileList.checked = [original.id]
        let copy = try XCTUnwrap(model.duplicate(original))
        XCTAssertEqual(model.profileList.search, original.id.uuidString)
        XCTAssertEqual(model.profileList.checked, [original.id])
        XCTAssertEqual(model.profileListRevealID, copy.id)
        XCTAssertEqual(model.profileListScrollRequest, copy.id)
    }

    func testListFilteringSortingAndSelectAllUseVisibleProfiles() {
        let first = Profile(name: "Work 2", mode: .persistent, notes: "North")
        let second = Profile(name: "Work 10", mode: .ephemeral)
        let rows = [
            ProfileListRow(profile: second, state: .running, outbound: "Office"),
            ProfileListRow(profile: first, state: .stopped, outbound: "Direct")
        ]
        var list = ProfileListState()
        list.sort(by: .name)
        XCTAssertEqual(list.visibleRows(rows).map(\.id), [first.id, second.id])
        list.sort(by: .name)
        XCTAssertEqual(list.visibleRows(rows).map(\.id), [second.id, first.id])
        for query in ["office", second.id.uuidString.lowercased(), "work 10"] {
            list.search = query
            XCTAssertEqual(list.visibleRows(rows).map(\.id), [second.id])
        }
        list.search = "north"
        list.selectAll(list.visibleRows(rows), checked: true)
        XCTAssertEqual(list.checked, [first.id])
        list.search = ""
        list.mode = .ephemeral
        list.state = .running
        list.selectAll(list.visibleRows(rows), checked: true)
        XCTAssertEqual(list.checked, [second.id])
        list.state = .starting
        XCTAssertTrue(list.visibleRows(rows).isEmpty)
        list.selectAll(rows, checked: false)
        XCTAssertTrue(list.checked.isEmpty)
    }

    func testColumnOrderKeepsNewColumnsWhenReadingOlderPreferences() {
        XCTAssertEqual(ProfileListColumn.ordered(by: ""), ProfileListColumn.allCases)
        let columns = ProfileListColumn.ordered(by: "notes,obsolete,name,notes")
        XCTAssertEqual(Array(columns.prefix(3)), [.number, .notes, .name])
        XCTAssertTrue(columns.contains(.id))
        XCTAssertEqual(columns.count, ProfileListColumn.allCases.count)
    }

    func testColumnDragUsesDisplayedWidthWithoutMovingOtherColumns() {
        let columns: [ProfileListColumn] = [.number, .name, .notes]
        let scaled = columns.map { $0.defaultWidth * 2 }
        let available = scaled.reduce(0, +)
        var widths = ProfileListColumnWidths()
        XCTAssertEqual(widths.layout(columns, availableWidth: available).map(\.width), scaled)

        let preview = widths.layout(columns, availableWidth: available, drag: (.name, 180))
        XCTAssertEqual(preview.map(\.width), [scaled[0], scaled[1] + 180, scaled[2]])
        widths.resize(preview[1], by: 180)
        XCTAssertEqual(widths.layout(columns, availableWidth: available).map(\.width), preview.map(\.width))

        let narrow = widths.layout(columns, availableWidth: 0, drag: (.notes, -500))
        XCTAssertEqual(narrow.map(\.width), [columns[0].defaultWidth, scaled[1] + 180, columns[2].minimumWidth])
    }

    func testColumnWidthsFollowColumnsAcrossHidingReorderingAndReset() {
        var widths = ProfileListColumnWidths()
        let columns: [ProfileListColumn] = [.name, .notes]
        let initial = widths.layout(columns, availableWidth: 0)
        widths.resize(initial[0], by: 210)
        widths.resize(initial[1], by: -30)

        let restored = ProfileListColumnWidths(rawValue: widths.rawValue)
        let name = initial[0].width + 210
        let notes = initial[1].width - 30
        XCTAssertEqual(restored.layout([.name], availableWidth: 800).map(\.width), [name])
        XCTAssertEqual(restored.layout([.notes, .name], availableWidth: 800).map(\.width), [notes, name])
        widths = ProfileListColumnWidths()
        XCTAssertEqual(widths.layout(columns, availableWidth: 0).map(\.width), columns.map(\.defaultWidth))
    }

    func testNumberColumnSortsNumericallyAndFiltersByNumber() {
        let rows = [10, 2, 0].map {
            ProfileListRow(profile: Profile(name: "Sample", mode: .ephemeral), number: $0, state: .stopped, outbound: "")
        }
        var list = ProfileListState()
        list.sort(by: .number)
        XCTAssertEqual(list.visibleRows(rows).compactMap(\.number), [0, 2, 10])
        list.conditions = [ProfileFilterCondition(field: .number, comparison: .equals, text: "10")]
        XCTAssertEqual(list.visibleRows(rows).compactMap(\.number), [10])
    }

    func testOutboundColumnShowsAddressAndProtocolWithoutProxyAuthentication() {
        var profile = Profile(name: "Private", mode: .persistent)
        let proxy = ProfileProxy(kind: .socks5, host: "2001:db8::10", port: 1080, username: "fixture-user")
        profile.setOutbound(.privateProxy(proxy))
        let row = ProfileListRow(profile: profile, state: .stopped, binding: .proxy(proxy.settings(for: profile.id)))
        XCTAssertEqual(row.outbound, "SOCKS5")
        XCTAssertEqual(row.outboundDetail, "[2001:db8::10]:1080")
        XCTAssertFalse(row.text(for: .outbound).contains("fixture-user"))

        let saved = ProxySettings(name: "Office", kind: .httpConnect, host: "192.0.2.4", port: 8080)
        profile.setOutbound(.proxy(saved.id))
        let savedRow = ProfileListRow(profile: profile, state: .stopped, binding: .proxy(saved))
        XCTAssertEqual(savedRow.outbound, "Office")
        XCTAssertEqual(savedRow.outboundDetail, "HTTP CONNECT · 192.0.2.4:8080")
        var list = ProfileListState()
        list.search = "192.0.2.4:8080"
        XCTAssertEqual(list.visibleRows([savedRow, row]).map(\.id), [profile.id])
    }

    func testRangeSelectionUsesFilteredSortOrderAndModifierKeys() {
        let ids = (0..<5).map { _ in UUID() }
        let visible = [ids[3], ids[0], ids[2], ids[1]]
        var list = ProfileListState()
        list.select(ids[2], among: visible, extending: false, toggling: false)
        list.select(ids[3], among: visible, extending: true, toggling: false)
        XCTAssertEqual(list.checked, [ids[2], ids[0], ids[3]])
        list.select(ids[0], among: visible, extending: false, toggling: true)
        XCTAssertEqual(list.checked, [ids[2], ids[3]])
        list.select(ids[1], among: [ids[1], ids[3]], extending: true, toggling: false)
        XCTAssertEqual(list.checked, [ids[1]], "筛掉选择起点后，下次 Shift 点击从新行开始")
    }

    func testCompoundFiltersCombineWithSearchAndClearTogether() {
        var local = ProfileListRow(profile: Profile(name: "Work", mode: .persistent, notes: "West"),
                                   state: .running, outbound: "Office")
        local.lastIP = "2001:db8::7"
        let other = ProfileListRow(profile: Profile(name: "Homework", mode: .persistent, notes: "West"),
                                   state: .running, outbound: "Office")
        var list = ProfileListState()
        list.search = "wes"
        list.conditions = [
            ProfileFilterCondition(field: .name, comparison: .equals, text: "work"),
            ProfileFilterCondition(field: .outbound, text: "db8"),
            ProfileFilterCondition(field: .state, state: .running)
        ]
        XCTAssertEqual(list.visibleRows([local, other]).map(\.id), [local.id])
        list.mode = .ephemeral
        XCTAssertTrue(list.visibleRows([local, other]).isEmpty)
        list.clearFilters()
        XCTAssertEqual(list.visibleRows([local, other]).count, 2)
    }

    func testBatchEligibilityAndPerProfileLaunchFailure() async throws {
        let first = try insert("First")
        let second = try insert("Second")
        let draft = try insert("Unsaved")
        // A directory in place of each log file makes process setup fail before spawning a Runner.
        for profile in [first, second] {
            try FileManager.default.createDirectory(at: workspace.runnerLogURL(for: profile.id), withIntermediateDirectories: true)
        }
        let model = ManagerModel(workspace: workspace)
        model.editor(for: draft).values.notes = "Draft"
        let selected = [first, draft, second]
        XCTAssertEqual(selected.filter(model.canLaunch), [first, second])
        selected.filter(model.canLaunch).forEach(model.launch)
        XCTAssertTrue(selected.filter(model.canLaunch).isEmpty)
        model.launch(first)
        let deadline = Date().addingTimeInterval(3)
        while model.runnerFailures.count != 2, Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(Set(model.runnerFailures.keys), [first.id, second.id])
        XCTAssertEqual(model.runState(first.id), .stopped)
        XCTAssertEqual(selected.filter(model.canLaunch), [first, second])
    }

    func testInvalidInputStaysInDraftAndResetUsesLatestRecord() async throws {
        let original = try insert("Original")
        let model = ManagerModel(workspace: workspace)
        let editor = model.editor(for: original)
        editor.values.languageSource = .custom
        editor.values.languages = " , "
        let saved = await editor.save(using: model, selectSavedProfile: false)
        XCTAssertFalse(saved)
        XCTAssertNotNil(editor.errorText)
        XCTAssertEqual(editor.errorField, .languages)
        XCTAssertEqual(editor.values.languages, " , ")
        XCTAssertEqual(try workspace.profiles.record(id: original.id), original)
        XCTAssertNil(model.duplicate(original), "不复制未保存草稿背后的旧设置")

        var external = original
        external.name = "External"
        try workspace.profiles.update(external)
        model.reload()
        XCTAssertEqual(editor.values.languages, " , ", "重新读取不覆盖未完成输入")
        editor.reset(to: try XCTUnwrap(model.profile(original.id)))
        XCTAssertEqual(editor.values.name, "External")
        XCTAssertFalse(editor.hasChanges)
        XCTAssertNil(editor.errorText)
    }

    func testExternalEditDuringValidationIsNotOverwritten() async throws {
        let original = try insert("Original")
        let model = ManagerModel(workspace: workspace)
        let editor = model.editor(for: original)
        editor.values.outboundKind = .custom
        editor.values.customJSON = CustomOutbound.defaultJSON
        editor.values.name = "Draft"
        let validator = root.appendingPathComponent("validator")
        try Data("#!/bin/sh\n/bin/sleep 0.2\nexit 0\n".utf8).write(to: validator)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: validator.path)
        let saving = Task { await editor.save(using: model, selectSavedProfile: false, executableURL: validator) }
        while !editor.isSaving { await Task.yield() }
        var external = original
        external.notes = "Externally changed"
        try workspace.profiles.update(external)
        let saved = await saving.value
        XCTAssertFalse(saved)
        XCTAssertEqual(try workspace.profiles.record(id: original.id), external)
        XCTAssertEqual(editor.values.name, "Draft")
        XCTAssertEqual(model.profile(original.id), external)
        XCTAssertNotNil(editor.errorText)
        XCTAssertFalse(editor.isSaving)
    }

    func testCleanDraftTracksReloadAndDeletedProfileCannotBeResurrected() async throws {
        let original = try insert("Original")
        let model = ManagerModel(workspace: workspace)
        let editor = model.editor(for: original)
        var external = original
        external.name = "Updated"
        try workspace.profiles.update(external)
        model.reload()
        XCTAssertEqual(editor.values.name, "Updated")
        XCTAssertFalse(editor.hasChanges)
        editor.values.name = "Draft"
        try workspace.profiles.delete(id: original.id)
        let saved = await editor.save(using: model, selectSavedProfile: false)
        XCTAssertFalse(saved)
        XCTAssertNil(try workspace.profiles.record(id: original.id))
        XCTAssertNil(model.profile(original.id))
    }

    func testCreationAndProxyValidationKeepExistingContracts() async throws {
        let model = ManagerModel(workspace: workspace)
        let editor = ProfileEditorState(original: nil)
        editor.values.name = "New"
        editor.values.mode = .ephemeral
        editor.values.outboundKind = .proxy
        let rejected = await editor.save(using: model, selectSavedProfile: true)
        XCTAssertFalse(rejected)
        XCTAssertTrue(try workspace.profiles.all().isEmpty)
        editor.values.outboundKind = .direct
        editor.values.languageSource = .system
        editor.values.timeZoneSource = .system
        let saved = await editor.save(using: model, selectSavedProfile: true)
        XCTAssertTrue(saved)
        let profile = try XCTUnwrap(workspace.profiles.all().first)
        XCTAssertEqual(profile.mode, .ephemeral)
        XCTAssertEqual(model.selection, .profile(profile.id))
    }

    func testCreationStoresPrivateProxyCredentialAndStagesCookieImport() async throws {
        let credentials = InMemoryCredentialStore()
        let model = ManagerModel(workspace: workspace, credentials: credentials)
        let editor = ProfileEditorState(original: nil)
        editor.values.name = "Isolated"
        editor.values.mode = .ephemeral
        editor.values.outboundKind = .proxy
        editor.values.proxySource = .currentEnvironment
        editor.values.proxyKind = .httpConnect
        editor.values.proxyHost = "proxy.example.com"
        editor.values.proxyPort = "8443"
        editor.values.proxyUsername = "proxy-user"
        editor.values.proxyPassword = "proxy-secret"
        editor.values.cookieText = #"[{"name":"session","value":"cookie-secret","domain":"example.com"}]"#

        let saved = await editor.save(using: model, selectSavedProfile: true)

        XCTAssertTrue(saved, editor.errorText ?? "profile save failed")
        let profile = try XCTUnwrap(workspace.profiles.all().first)
        XCTAssertEqual(profile.mode, .ephemeral)
        XCTAssertEqual(profile.privateProxy, ProfileProxy(kind: .httpConnect, host: "proxy.example.com", port: 8443, username: "proxy-user"))
        XCTAssertEqual(try credentials.password(forKey: ProfileProxy.credentialKey(for: profile.id)), "proxy-secret")
        let metadata = try String(contentsOf: workspace.root.appendingPathComponent("profiles.json"), encoding: .utf8)
        XCTAssertFalse(metadata.contains("proxy-secret"))
        XCTAssertFalse(metadata.contains("cookie-secret"))
        let pending = try XCTUnwrap(workspace.pendingCookieImports.load(for: profile.id))
        XCTAssertEqual(pending.targetDomain, "")
        XCTAssertEqual(try CookieImportParser.parse(pending.raw).cookies.map(\.name), ["session"])
    }

    func testInlineEditPreservesChainedProxyAndConnectionPath() async throws {
        let entry = ProxySettings(name: "Entry", kind: .socks5, host: "192.0.2.1", port: 1080)
        let exit = ProxySettings(name: "Exit", kind: .httpConnect, host: "192.0.2.2", port: 8080, upstream: .proxy(entry.id))
        try workspace.insertProxy(entry)
        try workspace.insertProxy(exit)
        let profile = Profile(name: "Chained", mode: .ephemeral, proxyID: exit.id)
        try workspace.profiles.insert(profile)
        let model = ManagerModel(workspace: workspace, credentials: InMemoryCredentialStore())
        let editor = model.editor(for: profile)
        XCTAssertEqual(editor.values.outboundKind, .proxy)
        let selected = try XCTUnwrap(editor.values.proxyID.flatMap(model.proxy))
        XCTAssertEqual(selected.upstream, .proxy(entry.id))
        XCTAssertEqual(model.connectionPath(selected), "Entry → Exit → 网站")

        editor.values.notes = "Edited inline"
        let saved = await editor.save(using: model, selectSavedProfile: false)
        XCTAssertTrue(saved)
        let record = try XCTUnwrap(workspace.profiles.record(id: profile.id))
        XCTAssertEqual(record.proxyID, exit.id)
        XCTAssertEqual(record.notes, "Edited inline")
        XCTAssertEqual(try workspace.proxies.record(id: exit.id), exit)
        XCTAssertFalse(editor.hasChanges)
    }

    func testStartupTabsSaveOrderPauseResetAndDeletion() async throws {
        let original = try insert("Startup")
        let model = ManagerModel(workspace: workspace)
        let editor = model.editor(for: original)
        let first = StartupTabDraft(url: "example.com/first")
        let paused = StartupTabDraft(url: "example.com/paused", isEnabled: false)
        let third = StartupTabDraft(url: "example.com/third")
        editor.values.startupTabs = [third, paused, first]
        XCTAssertTrue(editor.hasChanges)
        let saved = await editor.save(using: model, selectSavedProfile: false)
        XCTAssertTrue(saved)
        let record = try XCTUnwrap(workspace.profiles.record(id: original.id))
        XCTAssertEqual(record.startupTabs.map(\.id), [third.id, paused.id, first.id])
        XCTAssertEqual(record.startupTabs.map(\.isEnabled), [true, false, true])
        XCTAssertEqual(record.startupURLs.map(\.absoluteString), ["https://example.com/third", "https://example.com/first"])
        XCTAssertFalse(editor.hasChanges)
        editor.values.startupTabs.removeAll()
        editor.reset(to: record)
        XCTAssertEqual(editor.values.startupTabs.map(\.id), [third.id, paused.id, first.id])
        for index in editor.values.startupTabs.indices { editor.values.startupTabs[index].isEnabled = false }
        let pausedSaved = await editor.save(using: model, selectSavedProfile: false)
        XCTAssertTrue(pausedSaved)
        XCTAssertNil(try workspace.profiles.record(id: original.id)?.startURL)
        editor.values.startupTabs.removeAll()
        let cleared = await editor.save(using: model, selectSavedProfile: false)
        XCTAssertTrue(cleared)
        XCTAssertEqual(try workspace.profiles.record(id: original.id)?.startupTabs, [])
    }

    func testInvalidPausedStartupTabKeepsDraftAndReportsRow() async throws {
        let original = try insert("Invalid startup")
        let model = ManagerModel(workspace: workspace)
        let editor = model.editor(for: original)
        editor.values.startupTabs = [StartupTabDraft(url: "example.com"), StartupTabDraft(url: "not a URL", isEnabled: false)]
        let saved = await editor.save(using: model, selectSavedProfile: false)
        XCTAssertFalse(saved)
        XCTAssertTrue(editor.errorText?.contains("2") == true)
        XCTAssertEqual(editor.errorField, .startupTab(editor.values.startupTabs[1].id))
        XCTAssertEqual(editor.errorSection, .tabs)
        XCTAssertEqual(editor.values.startupTabs[1].url, "not a URL")
        XCTAssertEqual(try workspace.profiles.record(id: original.id), original)
        editor.values.startupTabs[1].url = ""
        let emptySaved = await editor.save(using: model, selectSavedProfile: false)
        XCTAssertFalse(emptySaved, "新增的空行应提示填写或删除，不能静默丢弃")
    }

    func testStartupTabsSectionOrderPromoteReorderAndInlineValidation() {
        let first = StartupTabDraft(url: "https://example.com/1", isEnabled: false)
        let second = StartupTabDraft(url: "https://example.com/2", isEnabled: true)
        let third = StartupTabDraft(url: "https://example.com/3", isEnabled: true)
        var tabs = [first, second, third]

        XCTAssertEqual(StartupTabsSection.firstEnabledID(in: tabs), second.id)
        XCTAssertNil(StartupTabsSection.enabledOrder(of: first.id, in: tabs))
        XCTAssertEqual(StartupTabsSection.enabledOrder(of: second.id, in: tabs), 1)
        XCTAssertEqual(StartupTabsSection.enabledOrder(of: third.id, in: tabs), 2)

        StartupTabsSection.move(&tabs, id: third.id, by: -1)
        XCTAssertEqual(tabs.map(\.id), [first.id, third.id, second.id])
        StartupTabsSection.move(&tabs, id: first.id, by: -1)
        XCTAssertEqual(tabs.map(\.id), [first.id, third.id, second.id], "越界上移不应改变顺序")

        StartupTabsSection.reorder(&tabs, moving: second.id, to: first.id)
        XCTAssertEqual(tabs.map(\.id), [second.id, first.id, third.id])

        StartupTabsSection.moveToTop(&tabs, id: first.id)
        XCTAssertEqual(tabs.first?.id, first.id)
        XCTAssertEqual(tabs.first?.isEnabled, true, "设为首个主页时应同时启用该页签")
        XCTAssertEqual(StartupTabsSection.firstEnabledID(in: tabs), first.id)

        let typingInvalid = StartupTabDraft(url: "https://")
        XCTAssertFalse(
            StartupTabsSection.shouldShowInlineError(tab: typingInvalid, focusedID: typingInvalid.id, touchedIDs: [typingInvalid.id], showsAll: false),
            "正在输入且未失焦时不应中途报错"
        )
        XCTAssertTrue(
            StartupTabsSection.shouldShowInlineError(tab: typingInvalid, focusedID: nil, touchedIDs: [typingInvalid.id], showsAll: false),
            "失焦后非空无效网址应显示行内提示"
        )
        let emptyPending = StartupTabDraft(url: "   ")
        XCTAssertFalse(
            StartupTabsSection.shouldShowInlineError(tab: emptyPending, focusedID: nil, touchedIDs: [emptyPending.id], pendingIDs: [emptyPending.id], showsAll: false),
            "未提交前新增空白行不主动标红"
        )
        XCTAssertTrue(
            StartupTabsSection.shouldShowInlineError(tab: emptyPending, focusedID: nil, touchedIDs: [emptyPending.id], pendingIDs: [], showsAll: false),
            "已有页签被清空后失焦应标红提示"
        )
        XCTAssertTrue(
            StartupTabsSection.shouldShowInlineError(tab: emptyPending, focusedID: emptyPending.id, touchedIDs: [], pendingIDs: [emptyPending.id], showsAll: true),
            "触发保存校验时空白行应标红提示"
        )
        XCTAssertFalse(
            StartupTabsSection.shouldShowInlineError(tab: second, focusedID: nil, touchedIDs: [second.id], showsAll: true),
            "合法网址任何时候都不应显示错误"
        )

        var pendingIDs: Set<UUID> = []
        var touchedIDs: Set<UUID> = []
        let addedID = StartupTabsSection.prepareAddTab(&tabs, pendingIDs: &pendingIDs)
        XCTAssertEqual(tabs.count, 4)
        XCTAssertEqual(
            StartupTabsSection.prepareAddTab(&tabs, pendingIDs: &pendingIDs),
            addedID,
            "已有未填写的新增空白行时应复用，不再重复堆叠空行"
        )
        XCTAssertEqual(tabs.count, 4)

        tabs[3].url = "   "
        XCTAssertTrue(
            StartupTabsSection.handleBlur(&tabs, pendingIDs: &pendingIDs, touchedIDs: &touchedIDs, blurredID: addedID),
            "未填地址的新增页签失焦时应自动撤销新增"
        )
        XCTAssertEqual(tabs.count, 3)
        XCTAssertFalse(pendingIDs.contains(addedID))

        let filledID = StartupTabsSection.prepareAddTab(&tabs, pendingIDs: &pendingIDs)
        tabs[3].url = "example.com/new"
        XCTAssertFalse(
            StartupTabsSection.handleBlur(&tabs, pendingIDs: &pendingIDs, touchedIDs: &touchedIDs, blurredID: filledID),
            "已填写地址的新增页签失焦时应保留"
        )
        XCTAssertEqual(tabs.count, 4)
        XCTAssertTrue(touchedIDs.contains(filledID))
        tabs.removeLast()

        let snapshot = StartupTabsSection.DeletedTabSnapshot(tab: third, index: 2, remainingIDs: [first.id, second.id])
        tabs.removeAll { $0.id == third.id }
        XCTAssertTrue(StartupTabsSection.restoreDeleted(&tabs, from: snapshot))
        XCTAssertEqual(tabs.map(\.id), [first.id, second.id, third.id])
        XCTAssertFalse(
            StartupTabsSection.restoreDeleted(&tabs, from: snapshot),
            "若该页签标识已存在（例如外部还原后），撤销删除不得插入重复项"
        )
        XCTAssertEqual(tabs.count, 3)

        // 回归：删除末行后，残留的 NSTextField 绑定回读或写入绝不能触发数组越界崩溃。
        let tabsBinding = Binding(get: { tabs }, set: { tabs = $0 })
        let lastTab = tabs[2]
        let safeURL = StartupTabsSection.urlBinding(for: lastTab.id, fallback: lastTab.url, in: tabsBinding)
        let safeEnabled = StartupTabsSection.enabledBinding(for: lastTab.id, fallback: lastTab.isEnabled, in: tabsBinding)
        tabs.removeLast()
        XCTAssertEqual(safeURL.wrappedValue, lastTab.url)
        safeURL.wrappedValue = "https://should-not-crash.example.com"
        XCTAssertEqual(safeEnabled.wrappedValue, lastTab.isEnabled)
        safeEnabled.wrappedValue = false
        XCTAssertEqual(tabs.count, 2, "写入已删除行的安全绑定不应改动剩余项")
    }

    @MainActor
    func testStartupTabsOutsideClickResignDecision() {
        let container = NSView()
        let activeField = NSTextField(string: "")
        activeField.isEditable = true
        let fieldEditor = NSTextView()
        fieldEditor.isEditable = true
        activeField.addSubview(fieldEditor)

        let staticLabel = NSTextField(labelWithString: "静态标签")
        let otherInput = NSTextField(string: "")
        otherInput.isEditable = true
        let emptyBackground = NSView()

        container.addSubview(activeField)
        container.addSubview(staticLabel)
        container.addSubview(otherInput)
        container.addSubview(emptyBackground)

        XCTAssertFalse(
            StartupTabsSection.shouldResignFocusOnClick(activeField: activeField, fieldEditor: fieldEditor, hitView: activeField),
            "点击当前输入框自身不应失焦"
        )
        XCTAssertFalse(
            StartupTabsSection.shouldResignFocusOnClick(activeField: activeField, fieldEditor: fieldEditor, hitView: fieldEditor),
            "点击当前字段编辑器不应失焦"
        )
        XCTAssertFalse(
            StartupTabsSection.shouldResignFocusOnClick(activeField: activeField, fieldEditor: fieldEditor, hitView: otherInput),
            "点击另一个可编辑输入框应交由 AppKit 转移焦点"
        )
        XCTAssertTrue(
            StartupTabsSection.shouldResignFocusOnClick(activeField: activeField, fieldEditor: fieldEditor, hitView: emptyBackground),
            "点击表单空白区域应主动结束编辑"
        )
        XCTAssertTrue(
            StartupTabsSection.shouldResignFocusOnClick(activeField: activeField, fieldEditor: fieldEditor, hitView: staticLabel),
            "点击非可编辑静态文本标签也应主动结束编辑"
        )
    }

    func testInlineEditorSavesBypassSystemProxyAndClearsOnProxySwitch() async throws {
        let original = try insert("LocalDirect")
        let proxy = ProxySettings(name: "SOCKS", kind: .socks5, host: "192.0.2.1", port: 1080)
        try workspace.proxies.insert(proxy)

        let model = ManagerModel(workspace: workspace)
        let editor = model.editor(for: original)
        XCTAssertFalse(editor.values.bypassSystemProxy)
        editor.values.bypassSystemProxy = true
        XCTAssertTrue(editor.hasChanges)

        let saved = await editor.save(using: model, selectSavedProfile: false)
        XCTAssertTrue(saved)
        let stored = try XCTUnwrap(workspace.profiles.record(id: original.id))
        XCTAssertTrue(stored.bypassSystemProxy)
        if case .localDirect = model.proxyBinding(for: stored) {
            XCTAssertEqual(DisplayText.proxyName(.localDirect), "本机网络")
        } else {
            XCTFail("开启绕过系统代理后应展示为 localDirect")
        }

        editor.values.outboundKind = .proxy
        editor.values.proxySource = .saved
        editor.values.proxyID = proxy.id
        let savedProxy = await editor.save(using: model, selectSavedProfile: false)
        XCTAssertTrue(savedProxy)
        let afterProxy = try XCTUnwrap(workspace.profiles.record(id: original.id))
        XCTAssertEqual(afterProxy.proxyID, proxy.id)
        XCTAssertFalse(afterProxy.bypassSystemProxy, "切换到独立代理后应自动关闭本机网络直连标志")
    }
}
