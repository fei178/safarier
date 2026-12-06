import CryptoKit
import XCTest
@testable import SafarierCore

final class MachineLicenseTests: XCTestCase {
    func testActivationPersistsAndVerifiesPermanentDeviceLicense() throws {
        let issuer = try signingKey(seed: 0x31)
        let store = InMemoryCredentialStore()
        let license = MachineLicense(credentials: store, issuerPublicKey: issuer.publicKey.rawRepresentation)

        let request = try license.deviceRequestCode()
        XCTAssertEqual(request, try license.deviceRequestCode())
        XCTAssertTrue(request.hasPrefix("\(MachineLicense.requestPrefix)."))
        XCTAssertFalse(try license.isAuthorized())

        try license.activate(with: issuedLicense(for: request, signingKey: issuer))

        XCTAssertTrue(try license.isAuthorized())
        let nextLaunch = MachineLicense(credentials: store, issuerPublicKey: issuer.publicKey.rawRepresentation)
        XCTAssertEqual(try nextLaunch.deviceRequestCode(), request)
        XCTAssertTrue(try nextLaunch.isAuthorized())
    }

    func testFileCredentialStorePreservesDeviceLicenseWithoutKeychain() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let issuer = try signingKey(seed: 0x56)
        let store = FileCredentialStore(fileURL: directory.appendingPathComponent("license/credentials.json"))
        let license = MachineLicense(credentials: store, issuerPublicKey: issuer.publicKey.rawRepresentation)
        let request = try license.deviceRequestCode()
        try license.activate(with: issuedLicense(for: request, signingKey: issuer))

        let nextLaunch = MachineLicense(credentials: FileCredentialStore(
            fileURL: directory.appendingPathComponent("license/credentials.json")
        ),
                                        issuerPublicKey: issuer.publicKey.rawRepresentation)
        XCTAssertEqual(try nextLaunch.deviceRequestCode(), request)
        XCTAssertTrue(try nextLaunch.isAuthorized())
    }

    func testLicenseCannotBeMovedToAnotherDevice() throws {
        let issuer = try signingKey(seed: 0x72)
        let original = MachineLicense(credentials: InMemoryCredentialStore(), issuerPublicKey: issuer.publicKey.rawRepresentation)
        let otherDevice = MachineLicense(credentials: InMemoryCredentialStore(), issuerPublicKey: issuer.publicKey.rawRepresentation)
        let code = try issuedLicense(for: original.deviceRequestCode(), signingKey: issuer)

        XCTAssertThrowsError(try otherDevice.activate(with: code)) {
            XCTAssertEqual($0 as? MachineLicenseError, .invalidLicense)
        }
        XCTAssertFalse(try otherDevice.isAuthorized())
    }

    func testTamperedAndMalformedCodesAreRejected() throws {
        let issuer = try signingKey(seed: 0x19)
        let license = MachineLicense(credentials: InMemoryCredentialStore(), issuerPublicKey: issuer.publicKey.rawRepresentation)
        let validCode = try issuedLicense(for: license.deviceRequestCode(), signingKey: issuer)
        let tamperedCode = String(validCode.dropLast()) + (validCode.last == "A" ? "B" : "A")

        XCTAssertThrowsError(try license.activate(with: tamperedCode))
        XCTAssertThrowsError(try license.activate(with: "SAFARIER-LICENSE-1.invalid.invalid"))
        XCTAssertFalse(try license.isAuthorized())
    }

    private func signingKey(seed: UInt8) throws -> Curve25519.Signing.PrivateKey {
        try Curve25519.Signing.PrivateKey(rawRepresentation: Data(repeating: seed, count: 32))
    }

    private func issuedLicense(for requestCode: String, signingKey: Curve25519.Signing.PrivateKey) throws -> String {
        let publicKey = String(try XCTUnwrap(requestCode.split(separator: ".").last))
        let message = Data("SafarierLicense\nv1\nsh.safarier.app\n\(publicKey)".utf8)
        let signature = try signingKey.signature(for: message)
        return "\(MachineLicense.licensePrefix).\(publicKey).\(base64URL(signature))"
    }

    private func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
