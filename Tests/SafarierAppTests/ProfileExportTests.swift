import Foundation
import XCTest
import SafarierCore
@testable import Safarier

final class ProfileExportTests: XCTestCase {
    func testSelectedRowsAndFieldsInBothFormats() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let name = "=2+3 & A<B"
        let notes = "one\t\"two\"\nthree"
        var row = ProfileListRow(profile: Profile(name: name, mode: .persistent, notes: notes),
                                 number: 7, state: .stopped, outbound: "unselected-proxy")
        row.tags = [ProfileTag(name: "Blue"), ProfileTag(name: "Red")]
        let target = ProfileExportTarget(rows: [row])
        let fields: [ProfileExportField] = [.column(.number), .column(.name), .column(.notes), .column(.tags)]
        let textFile = dir.appendingPathComponent("export.txt")
        try target.write(fields: fields, format: .txt, to: textFile)
        let text = try String(contentsOf: textFile, encoding: .utf8)
        let header = fields.map(\.title).joined(separator: "\t")
        XCTAssertEqual(text, header + "\r\n7\t" + name + "\t\"one\t\"\"two\"\"\nthree\"\tBlue, Red\r\n")

        let workbook = dir.appendingPathComponent("export.xlsx")
        try target.write(fields: fields, format: .xlsx, to: workbook)
        let xml = try part("xl/worksheets/sheet1.xml", in: workbook)
        let cells = try xml.nodes(forXPath: "//*[local-name()='t']").compactMap(\.stringValue)
        XCTAssertEqual(cells, fields.map(\.title) + ["7", name, notes, "Blue, Red"])
        XCTAssertTrue(try xml.nodes(forXPath: "//*[local-name()='f']").isEmpty)
        XCTAssertTrue(try xml.nodes(forXPath: "//*[local-name()='col']").isEmpty)
    }

    func testImportTemplateUsesTextFormatForNewAccountCells() throws {
        let workbook = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".xlsx")
        defer { try? FileManager.default.removeItem(at: workbook) }
        let headers = ProfileImportTable.headers
        try ProfileExportTarget.writeWorkbook([headers], sheetName: "user_list", textColumns: true, to: workbook)
        XCTAssertEqual(try ProfileImportWorkbook.read(workbook).map(\.cells), [headers])
        let sheet = try part("xl/worksheets/sheet1.xml", in: workbook)
        let columns = try sheet.nodes(forXPath: "//*[local-name()='col'][@min='1' and @max='\(headers.count)']/@style")
        let style = try XCTUnwrap(columns.first?.stringValue.flatMap(Int.init))
        let styles = try part("xl/styles.xml", in: workbook)
        let formats = try styles.nodes(forXPath: "//*[local-name()='cellXfs']/*[\(style + 1)]/@numFmtId")
        XCTAssertEqual(formats.first?.stringValue, "49")
    }

    private func part(_ path: String, in workbook: URL) throws -> XMLDocument {
        let unzip = Process()
        unzip.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        unzip.arguments = ["-p", workbook.path, path]
        let output = Pipe()
        unzip.standardOutput = output
        try unzip.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        unzip.waitUntilExit()
        XCTAssertEqual(unzip.terminationStatus, 0)
        return try XMLDocument(data: data)
    }
}
