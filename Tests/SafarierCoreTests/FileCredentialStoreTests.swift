import Foundation
import XCTest
@testable import SafarierCore

final class FileCredentialStoreTests: XCTestCase {
    func testCredentialsPersistAndCanBeRemoved() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("license/credentials.json")
        let store = FileCredentialStore(fileURL: fileURL)

        XCTAssertNil(try store.password(forKey: "license-code"))
        try store.setPassword("license-value", forKey: "license-code")
        XCTAssertEqual(try FileCredentialStore(fileURL: fileURL).password(forKey: "license-code"), "license-value")

        try store.removePassword(forKey: "license-code")
        XCTAssertNil(try store.password(forKey: "license-code"))
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: fileURL.path)[.posixPermissions] as? NSNumber, 0o600)
    }

    func testWorkspaceCredentialStoreCopiesLegacyValueIntoLocalFile() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("credentials.json")
        let legacy = InMemoryCredentialStore()
        try legacy.setPassword("legacy-proxy-value", forKey: "proxy.sample")
        let store = WorkspaceCredentialStore(fileURL: fileURL, legacy: legacy)

        XCTAssertEqual(try store.password(forKey: "proxy.sample"), "legacy-proxy-value")
        try legacy.setPassword("changed-legacy-value", forKey: "proxy.sample")
        XCTAssertEqual(try store.password(forKey: "proxy.sample"), "legacy-proxy-value")
        XCTAssertTrue(try String(contentsOf: fileURL, encoding: .utf8).contains("legacy-proxy-value"))
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: directory.path)[.posixPermissions] as? NSNumber, 0o700)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: fileURL.path)[.posixPermissions] as? NSNumber, 0o600)
    }

    func testRemovedLegacyValueDoesNotReappearFromKeychainFallback() throws {
        struct RetainedLegacy: CredentialStore {
            let values: InMemoryCredentialStore
            func password(forKey key: String) throws -> String? { try values.password(forKey: key) }
            func setPassword(_ password: String, forKey key: String) throws { try values.setPassword(password, forKey: key) }
            func removePassword(forKey key: String) throws {}
        }

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let legacy = InMemoryCredentialStore()
        try legacy.setPassword("legacy-two-factor", forKey: "profile-account.sample")
        let store = WorkspaceCredentialStore(
            fileURL: directory.appendingPathComponent("credentials.json"),
            legacy: RetainedLegacy(values: legacy)
        )

        try store.removePassword(forKey: "profile-account.sample")
        XCTAssertNil(try store.password(forKey: "profile-account.sample"))
        XCTAssertEqual(try legacy.password(forKey: "profile-account.sample"), "legacy-two-factor")
    }

    func testNewWorkspaceCredentialIsStoredLocallyWithoutKeychainWrite() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let legacy = InMemoryCredentialStore()
        let store = WorkspaceCredentialStore(
            fileURL: directory.appendingPathComponent("credentials.json"),
            legacy: legacy
        )

        try store.setPassword("plain-proxy-value", forKey: "proxy.new")
        XCTAssertEqual(try store.password(forKey: "proxy.new"), "plain-proxy-value")
        XCTAssertNil(try legacy.password(forKey: "proxy.new"))
    }

    func testLegacyCacheDoesNotOverwriteEditedOrRemovedValue() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = FileCredentialStore(fileURL: directory.appendingPathComponent("credentials.json"))

        try store.setPassword("new-value", forKey: "proxy.sample")
        XCTAssertFalse(try store.cacheLegacyPasswordIfMissing("old-value", forKey: "proxy.sample"))
        XCTAssertEqual(try store.password(forKey: "proxy.sample"), "new-value")

        try store.removePassword(forKey: "proxy.sample")
        XCTAssertFalse(try store.cacheLegacyPasswordIfMissing("old-value", forKey: "proxy.sample"))
        XCTAssertNil(try store.password(forKey: "proxy.sample"))
    }
}
