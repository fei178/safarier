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
}
