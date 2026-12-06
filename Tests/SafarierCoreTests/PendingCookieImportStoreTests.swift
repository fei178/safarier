import XCTest
@testable import SafarierCore

final class PendingCookieImportStoreTests: XCTestCase {
    func testStagesLoadsAndRemovesPrivateFile() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pending-cookies-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = PendingCookieImportStore(directory: root.appendingPathComponent("pending-cookies"))
        let profileID = UUID()
        let pending = PendingCookieImport(raw: "session=abc", targetDomain: ".example.com")

        try store.stage(pending, for: profileID)

        XCTAssertEqual(try store.load(for: profileID), pending)
        let file = store.directory.appendingPathComponent("\(profileID.uuidString).json")
        let filePermissions = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        XCTAssertEqual(filePermissions, 0o600)
        let directoryPermissions = try FileManager.default.attributesOfItem(atPath: store.directory.path)[.posixPermissions] as? Int
        XCTAssertEqual(directoryPermissions, 0o700)

        try store.remove(for: profileID)
        XCTAssertNil(try store.load(for: profileID))
    }
}
