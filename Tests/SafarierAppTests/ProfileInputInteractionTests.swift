import XCTest
import SafarierCore
@testable import Safarier

@MainActor
final class ProfileInputInteractionTests: XCTestCase {
    func testCookiePreviewTracksFormatDomainAndSkippedRows() async {
        let blank = await CookieDraftPreview.read(text: "   ", domain: "")
        XCTAssertNil(blank)

        let json = #"[{"name":"test","value":"sample","domain":"example.com"},{}]"#
        let jsonPreview = await CookieDraftPreview.read(text: json, domain: "")
        XCTAssertEqual(jsonPreview, .parsed(format: "JSON", count: 1, skipped: 1))

        let pairs = "a=1; b=2; incomplete"
        let missingDomain = await CookieDraftPreview.read(text: pairs, domain: "")
        XCTAssertEqual(missingDomain, .failed(CookieImportError.missingDomain.localizedDescription))
        let pairsPreview = await CookieDraftPreview.read(text: pairs, domain: "example.com")
        XCTAssertEqual(pairsPreview, .parsed(format: "Name=Value", count: 2, skipped: 1))

        let netscape = "# Netscape HTTP Cookie File\n.example.com\tTRUE\t/\tFALSE\t0\tx\t1"
        let netscapePreview = await CookieDraftPreview.read(text: netscape, domain: "")
        XCTAssertEqual(netscapePreview, .parsed(format: "Netscape", count: 1, skipped: 0))
    }

    func testBulkStartupTabsValidateSourceLineAndAppendInOrder() throws {
        let pasted = "  example.com  \r\n\r\nhttps://example.com/next\r\nfile:///tmp/test\r\nexample.com"
        let invalid = StartupTabPasteSheet.parse(pasted)
        XCTAssertTrue(invalid.urls.isEmpty)
        XCTAssertEqual(invalid.invalidLine, 4)

        let corrected = StartupTabPasteSheet.parse(pasted.replacingOccurrences(of: "file:///tmp/test", with: "\t"))
        XCTAssertNil(corrected.invalidLine)
        XCTAssertEqual(corrected.urls, ["example.com", "https://example.com/next", "example.com"])

        var values = ProfileEditorValues(original: nil)
        values.name = "Example"
        values.proxyHost = "192.0.2.1"
        let existing = StartupTabDraft(url: "example.com/original", isEnabled: false)
        values.startupTabs = [existing]
        values.startupTabs.append(contentsOf: corrected.urls.map { StartupTabDraft(url: $0) })
        let profile = try values.profile(original: nil)
        XCTAssertEqual(profile.startupTabs.map(\.url.absoluteString), [
            "https://example.com/original", "https://example.com", "https://example.com/next", "https://example.com"
        ])
        XCTAssertFalse(profile.startupTabs[0].isEnabled)
        XCTAssertEqual(profile.startupTabs[0].id, existing.id)
        XCTAssertEqual(Set(profile.startupTabs.map(\.id)).count, 4)
        XCTAssertEqual(profile.startupTabs.dropFirst().map(\.isEnabled), [true, true, true])
    }
}
