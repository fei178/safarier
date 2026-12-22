import Foundation
import XCTest
@testable import Safarier

final class NativeMessagingBridgeTests: XCTestCase {
    func testNativeMessageResponseDecodesLengthPrefixedReply() throws {
        let body = #"{"ok":true,"deviceId":"shared-id"}"#
        let length = UInt32(body.utf8.count).littleEndian
        let frame = withUnsafeBytes(of: length) { Array($0) } + Array(body.utf8)
        let format = frame.map { String(format: "\\%03o", $0) }.joined()

        let response = try nativeMessageResponse(
            hostURL: URL(fileURLWithPath: "/usr/bin/printf"),
            arguments: [format],
            requestBody: #"{"type":"getDeviceId"}"#,
            errorDomain: "TaxHelperNativeMessaging",
            missingHostMessage: "host missing"
        )

        XCTAssertEqual(response["ok"] as? Bool, true)
        XCTAssertEqual(response["deviceId"] as? String, "shared-id")
    }

    func testNativeMessageResponseExplainsMissingHost() throws {
        let hostURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        XCTAssertThrowsError(try nativeMessageResponse(
            hostURL: hostURL,
            requestBody: #"{"type":"getDeviceId"}"#,
            errorDomain: "TaxHelperNativeMessaging",
            missingHostMessage: "Install the TaxHelper host"
        )) { error in
            XCTAssertEqual((error as NSError).localizedDescription, "Install the TaxHelper host")
        }
    }
}
