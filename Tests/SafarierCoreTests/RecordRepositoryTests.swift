import XCTest
@testable import SafarierCore

final class RecordRepositoryTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
        directory = nil
    }

    func testInsertAllRecordUpdateDelete() throws {
        let repository = ProfileRepository.profiles(in: directory)
        let first = Profile(name: "First", mode: .persistent)
        let second = Profile(name: "Second", mode: .ephemeral)

        try repository.insert(first)
        try repository.insert(second)

        XCTAssertEqual(try repository.all().map(\.id), [first.id, second.id])
        XCTAssertEqual(try repository.record(id: first.id), first)
        XCTAssertNil(try repository.record(id: UUID()))

        var renamed = first
        renamed.name = "Renamed"
        try repository.update(renamed)
        XCTAssertEqual(try repository.record(id: first.id)?.name, "Renamed")

        let removed = try repository.delete(id: first.id)
        XCTAssertEqual(removed, renamed)
        XCTAssertEqual(try repository.all(), [second])
    }

    func testLastIPSurvivesEditsAndDoesNotFollowCopiesOrDeletedProfiles() throws {
        let repo = ProfileRepository.profiles(in: directory)
        let original = Profile(name: "Original", mode: .persistent)
        try JSONDocumentStore<Profile>.encode([original]).write(to: directory.appendingPathComponent("profiles.json"))
        XCTAssertTrue(try repo.profileListSnapshot().lastIPs.isEmpty)
        try repo.recordLastIP("192.0.2.7", for: original.id)
        try repo.recordLastIP("2001:db8::5", for: original.id)
        XCTAssertThrowsError(try repo.recordLastIP("192.0.2.1\0suffix", for: original.id))
        XCTAssertThrowsError(try repo.recordLastIP("192.0.2.1", for: UUID()))
        var edited = original
        edited.name = "Edited"
        try repo.saveProfiles([edited], replacing: original, creating: .init())
        try repo.insert(edited.duplicated(name: "Copy"))
        XCTAssertEqual(try repo.profileListSnapshot().lastIPs, [original.id.uuidString: "2001:db8::5"])
        try repo.delete(id: original.id)
        XCTAssertTrue(try repo.profileListSnapshot().lastIPs.isEmpty)
    }

    func testDuplicateInsertThrows() throws {
        let repository = ProfileRepository.profiles(in: directory)
        let profile = Profile(name: "Dup", mode: .persistent)
        try repository.insert(profile)

        XCTAssertThrowsError(try repository.insert(profile)) { error in
            XCTAssertEqual(error as? RepositoryError, .duplicateID(profile.id))
        }
    }

    func testBulkInsertRejectsEntireChunkOnDuplicateOrInvalidRecord() throws {
        let repository = ProfileRepository.profiles(in: directory)
        let first = Profile(name: "First", mode: .ephemeral)
        let next = Profile(name: "Next", mode: .ephemeral)
        try repository.insert(first)
        for chunk in [[next, first], [next, next], [next, Profile(name: "", mode: .ephemeral)]] {
            XCTAssertThrowsError(try repository.insert(contentsOf: chunk))
            XCTAssertEqual(try repository.all(), [first])
        }
        try repository.insert(contentsOf: [next])
        XCTAssertEqual(try repository.all(), [first, next])
    }

    func testGroupMergeRemovalAndTagEditsPreserveProfilesAndNumbers() throws {
        let repo = ProfileRepository.profiles(in: directory)
        let original = Profile(name: "Legacy", mode: .persistent)
        try JSONDocumentStore<Profile>.encode([original]).write(to: directory.appendingPathComponent("profiles.json"))
        let a = ProfileGroup(name: "A")
        let b = ProfileGroup(name: "B", notes: "Destination")
        let tag = ProfileTag(name: "QA", color: .purple)
        try repo.saveGroup(a, replacing: nil)
        try repo.saveGroup(b, replacing: nil)
        XCTAssertThrowsError(try repo.saveGroup(ProfileGroup(name: "a"), replacing: nil))
        try repo.changeMembership(of: [original], to: .move(a.id))
        try repo.changeMembership(of: [original], to: .addTags([tag.id]), creating: .init(tags: [tag]))
        try repo.removeGroups([a], movingMembersTo: b.id)
        var renamed = tag
        renamed.name = "Review"
        try repo.saveTag(renamed, replacing: tag)
        var snapshot = try repo.organizedProfiles()
        XCTAssertEqual(snapshot.profiles.first?.tagIDs, [tag.id])
        XCTAssertEqual(snapshot.profiles.first?.groupID, b.id)
        XCTAssertEqual(snapshot.organization.tags, [renamed])
        XCTAssertThrowsError(try repo.removeTag(tag))
        let empty = ProfileGroup(name: "Empty")
        try repo.saveGroup(empty, replacing: nil)
        XCTAssertThrowsError(try repo.removeGroups([a, empty]))
        XCTAssertTrue(try repo.organizedProfiles().organization.groups.contains(empty))
        try repo.removeGroups([b, empty])
        try repo.removeTag(renamed)
        snapshot = try ProfileRepository.profiles(in: directory).organizedProfiles()
        XCTAssertEqual(snapshot.profiles, [original])
        XCTAssertEqual(snapshot.numbers[original.id], 0)
        XCTAssertEqual(snapshot.organization, .init())
    }

    func testBulkMembershipConflictRollsBackNewOptionsAndEveryRow() throws {
        let repo = ProfileRepository.profiles(in: directory)
        let profiles = ["One", "Two"].map { Profile(name: $0, mode: .ephemeral) }
        try repo.insert(contentsOf: profiles)
        let first = ProfileGroup(name: "A")
        let later = ProfileGroup(name: "B")
        try repo.changeMembership(of: [profiles[1]], to: .move(first.id), creating: .init(groups: [first]))
        XCTAssertThrowsError(try repo.changeMembership(of: profiles, to: .move(later.id), creating: .init(groups: [later])))
        let snapshot = try repo.organizedProfiles()
        XCTAssertEqual(snapshot.profiles.map(\.groupID), [nil, first.id])
        XCTAssertEqual(snapshot.organization.groups, [first])
        XCTAssertThrowsError(try repo.changeMembership(of: [profiles[0]], to: .addTags([UUID()])))
    }

    func testUpdateMissingThrowsNotFound() throws {
        let repository = ProfileRepository.profiles(in: directory)
        let profile = Profile(name: "Ghost", mode: .persistent)

        XCTAssertThrowsError(try repository.update(profile)) { error in
            XCTAssertEqual(error as? RepositoryError, .notFound(profile.id))
        }
    }

    func testDeleteMissingThrowsNotFound() throws {
        let repository = ProfileRepository.profiles(in: directory)
        let id = UUID()

        XCTAssertThrowsError(try repository.delete(id: id)) { error in
            XCTAssertEqual(error as? RepositoryError, .notFound(id))
        }
    }

    func testInvalidRecordInsertThrowsAndLeavesFileUnchanged() throws {
        let repository = ProfileRepository.profiles(in: directory)
        try repository.insert(Profile(name: "Valid", mode: .persistent))
        let fileURL = directory.appendingPathComponent("profiles.json")
        let before = try Data(contentsOf: fileURL)

        let invalid = Profile(name: "", mode: .persistent)
        XCTAssertThrowsError(try repository.insert(invalid)) { error in
            XCTAssertEqual(error as? ProfileValidationError, .emptyName)
        }

        XCTAssertEqual(try Data(contentsOf: fileURL), before)
    }

    func testNewInstanceReadsPersistedData() throws {
        let profile = Profile(name: "Persisted", mode: .persistent, languages: ["en-US"])
        try ProfileRepository.profiles(in: directory).insert(profile)

        let reloaded = ProfileRepository.profiles(in: directory)
        XCTAssertEqual(try reloaded.all(), [profile])
    }

    func testLegacyNumbersSurviveRenameDeletionAndReopeningAnEmptyWorkspace() throws {
        let file = directory.appendingPathComponent("profiles.json")
        let date = Date(timeIntervalSince1970: 1000)
        let first = Profile(name: "Old", mode: .persistent, createdAt: date)
        let second = Profile(name: "Same time", mode: .ephemeral, createdAt: date)
        let third = Profile(name: "Later", mode: .persistent, createdAt: date.addingTimeInterval(1))
        try JSONDocumentStore<Profile>.encode([third, first, second]).write(to: file)
        let repository = ProfileRepository.profiles(in: directory)
        let initial = try repository.numberedProfiles()
        XCTAssertEqual([first, second, third].map { initial.numbers[$0.id] }, [0, 1, 2])
        try repository.delete(id: third.id)
        try repository.mutate(id: first.id) { $0.name = "Renamed" }
        let copy = first.duplicated(name: "Copy")
        try repository.insert(copy)
        let numbered = try ProfileRepository.profiles(in: directory).numberedProfiles()
        XCTAssertEqual(numbered.numbers[first.id], 0)
        XCTAssertEqual(numbered.numbers[copy.id], 3)
        XCTAssertNil(numbered.numbers[third.id])
        for profile in numbered.profiles { try repository.delete(id: profile.id) }
        let after = Profile(name: "After deleting all", mode: .ephemeral)
        let reopened = ProfileRepository.profiles(in: directory)
        try reopened.insert(after)
        XCTAssertEqual(try reopened.numberedProfiles().numbers[after.id], 4)
    }

    func testProxyRepositoryUsesProxiesFile() throws {
        let repository = ProxyRepository.proxies(in: directory)
        let proxy = ProxySettings(name: "Proxy", kind: .httpConnect, host: "10.0.0.1", port: 3128)
        try repository.insert(proxy)

        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("proxies.json").path))
        XCTAssertEqual(try ProxyRepository.proxies(in: directory).all(), [proxy])
    }

    func testConcurrentRepositoriesPreserveEveryMutation() throws {
        let root = try XCTUnwrap(directory)
        let profiles = (0..<80).map { Profile(name: "Profile \($0)", mode: .ephemeral) }
        DispatchQueue.concurrentPerform(iterations: profiles.count) { index in
            do { try ProfileRepository.profiles(in: root).insert(profiles[index]) }
            catch { XCTFail("并发插入失败：\(error)") }
        }
        XCTAssertEqual(Set(try ProfileRepository.profiles(in: root).all().map(\.id)), Set(profiles.map(\.id)))
        let numbered = try ProfileRepository.profiles(in: root).numberedProfiles()
        XCTAssertEqual(Set(profiles.compactMap { numbered.numbers[$0.id] }), Set(0..<profiles.count))

        DispatchQueue.concurrentPerform(iterations: profiles.count) { index in
            var profile = profiles[index]
            profile.name = "Updated \(index)"
            do { try ProfileRepository.profiles(in: root).update(profile) }
            catch { XCTFail("并发更新失败：\(error)") }
        }
        XCTAssertEqual(Set(try ProfileRepository.profiles(in: root).all().map(\.name)), Set((0..<80).map { "Updated \($0)" }))

        DispatchQueue.concurrentPerform(iterations: profiles.count) { index in
            do { try ProfileRepository.profiles(in: root).delete(id: profiles[index].id) }
            catch { XCTFail("并发删除失败：\(error)") }
        }
        XCTAssertTrue(try ProfileRepository.profiles(in: root).all().isEmpty)
    }

    func testFailedMutationReleasesFileLock() throws {
        XCTAssertThrowsError(try ProfileRepository.profiles(in: directory).delete(id: UUID()))
        let profile = Profile(name: "After failure", mode: .ephemeral)
        try ProfileRepository.profiles(in: directory).insert(profile)
        XCTAssertEqual(try ProfileRepository.profiles(in: directory).all(), [profile])
    }

    func testCustomOutboundPersistsPrivatelyAndRejectsConflictingBindings() throws {
        var profile = Profile(name: "Custom", mode: .ephemeral, customOutboundJSON: #"{"type":"http","server":"proxy.example","server_port":8080,"password":"test"}"#)
        try ProfileRepository.profiles(in: directory).insert(profile)
        XCTAssertEqual(try ProfileRepository.profiles(in: directory).record(id: profile.id), profile)
        let url = directory.appendingPathComponent("profiles.json")
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        profile.proxyID = UUID()
        XCTAssertThrowsError(try profile.validate())
        profile.proxyID = nil
        profile.subscriptionID = UUID()
        profile.nodeName = "node"
        XCTAssertThrowsError(try profile.validate())
    }

    func testMutateByIDPreservesConcurrentExternalEdits() throws {
        let repository = ProfileRepository.profiles(in: directory)
        let original = Profile(name: "Work", mode: .persistent, notes: "初始备注")
        try repository.insert(original)

        // 模拟管理器在外部先修改并保存了备注与代理 ID。
        var managerCopy = original
        let proxyID = UUID()
        managerCopy.proxyID = proxyID
        managerCopy.notes = "管理器新备注"
        try repository.update(managerCopy)

        // 模拟浏览器只通过 mutate(id:) 追加启动页签，不应覆盖管理器新保存的字段。
        let added = StartupTab(url: URL(string: "https://example.com")!)
        let updatedTabs = try repository.mutate(id: original.id) { profile -> [StartupTab] in
            profile.startupTabs.append(added)
            return profile.startupTabs
        }

        XCTAssertEqual(updatedTabs, [added])
        let persisted = try XCTUnwrap(repository.record(id: original.id))
        XCTAssertEqual(persisted.proxyID, proxyID)
        XCTAssertEqual(persisted.notes, "管理器新备注")
        XCTAssertEqual(persisted.startupTabs, [added])
    }

    func testMutateByIDThrowsNotFoundAndLeavesFileUnchangedOnValidationFailure() throws {
        let repository = ProfileRepository.profiles(in: directory)
        let missingID = UUID()
        XCTAssertThrowsError(try repository.mutate(id: missingID) { $0.notes = "x" }) { error in
            XCTAssertEqual(error as? RepositoryError, .notFound(missingID))
        }

        let profile = Profile(name: "Valid", mode: .persistent)
        try repository.insert(profile)
        let fileURL = directory.appendingPathComponent("profiles.json")
        let before = try Data(contentsOf: fileURL)

        XCTAssertThrowsError(try repository.mutate(id: profile.id) { $0.name = "   " }) { error in
            XCTAssertEqual(error as? ProfileValidationError, .emptyName)
        }
        XCTAssertEqual(try Data(contentsOf: fileURL), before)
    }
}
