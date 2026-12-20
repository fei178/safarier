import Foundation
import SafarierCore

struct ProfileImportError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
    static var format: Self { Self(L10n.text("无法读取表格，请使用有效的 XLSX 或从 Excel 复制表格。")) }
    static var limit: Self { Self(L10n.text("表格过大，一次最多导入 1000 行，单个表格部件最大 32 MiB。")) }
}

struct ProfileImportLine {
    let number: Int
    let cells: [String]
}

enum ProfileImportWorkbook {
    static func read(_ url: URL) throws -> [ProfileImportLine] {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard (try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) <= maxBytes else { throw ProfileImportError.limit }
        let book = try SheetXML.parse(part("xl/workbook.xml", in: url), as: .workbook)
        guard let sheet = book.sheets.first(where: { $0.name.lowercased() == "user_list" }) ?? book.sheets.first else { throw ProfileImportError.format }
        let rels = try SheetXML.parse(part("xl/_rels/workbook.xml.rels", in: url), as: .relationships)
        guard let target = rels.relationships[sheet.id] else { throw ProfileImportError.format }
        let sheetPath = try path(target)
        var strings: [String] = []
        if let shared = rels.sharedStrings {
            strings = try SheetXML.parse(part(try path(shared), in: url), as: .strings).strings
        }
        return try SheetXML.parse(part(sheetPath, in: url), as: .rows, strings: strings).rows
    }

    static let maxBytes = 32 * 1024 * 1024

    private static func path(_ target: String) throws -> String {
        let relative = target.hasPrefix("/") ? String(target.dropFirst()) : "xl/" + target
        guard relative.hasPrefix("xl/"), !relative.contains(".."), relative.utf8.allSatisfy({
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || [45, 46, 47, 95].contains($0)
        }) else { throw ProfileImportError.format }
        return relative
    }

    // 只把所需的 XML 部件读入内存，避免把用户的表格和凭据解压到磁盘。
    private static func part(_ name: String, in url: URL) throws -> Data {
        let unzip = Process()
        let output = Pipe()
        unzip.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        unzip.arguments = ["-p", url.path, name]
        unzip.standardOutput = output
        unzip.standardError = FileHandle.nullDevice
        unzip.standardInput = FileHandle.nullDevice
        try unzip.run()
        defer { try? output.fileHandleForReading.close(); unzip.waitUntilExit() }
        var data = Data()
        while let chunk = try output.fileHandleForReading.read(upToCount: 65536), !chunk.isEmpty {
            guard data.count + chunk.count <= maxBytes else {
                unzip.terminate()
                throw ProfileImportError.limit
            }
            data.append(chunk)
        }
        unzip.waitUntilExit()
        guard unzip.terminationStatus == 0 else { throw ProfileImportError.format }
        return data
    }

    static func pasted(_ text: String) throws -> [ProfileImportLine] {
        guard text.utf8.count <= maxBytes else { throw ProfileImportError.limit }
        let input = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let separator: Character = input.prefix(while: { $0 != "\n" }).contains("\t") ? "\t" : ","
        var cells: [String] = [], rows: [ProfileImportLine] = []
        var field = "", quoted = false, afterQuote = false, line = 1, start = 1
        var iterator = input.makeIterator()
        func finishRow() throws {
            cells.append(field)
            if cells.contains(where: { !$0.isEmpty }) {
                rows.append(.init(number: start, cells: cells))
                guard rows.count <= 1001 else { throw ProfileImportError.limit }
            }
            cells = []; field = ""; afterQuote = false
        }
        while let ch = iterator.next() {
            if quoted {
                if ch == "\"" { quoted = false; afterQuote = true }
                else { field.append(ch); if ch == "\n" { line += 1 } }
            } else if ch == separator {
                cells.append(field); field = ""; afterQuote = false
                guard cells.count < 256 else { throw ProfileImportError.format }
            } else if ch == "\n" {
                try finishRow(); line += 1; start = line
            } else if ch == "\"", afterQuote {
                field.append(ch); quoted = true; afterQuote = false
            } else if ch == "\"", field.isEmpty {
                quoted = true
            } else if afterQuote { throw ProfileImportError.format }
            else { field.append(ch) }
        }
        guard !quoted else { throw ProfileImportError.format }
        try finishRow()
        return rows
    }
}

private final class SheetXML: NSObject, XMLParserDelegate {
    enum Part { case workbook, relationships, strings, rows }
    private let part: Part
    private(set) var sheets: [(name: String, id: String)] = []
    private(set) var relationships: [String: String] = [:]
    private(set) var sharedStrings: String?
    private(set) var strings: [String]
    private(set) var rows: [ProfileImportLine] = []
    private var cells: [String] = []
    private var row = 0, col = 0
    private var cellType = "", value = "", inline = ""
    private var collectingValue = false, collectingText = false, hasFormula = false
    private var phonetic = false
    private var failure: ProfileImportError?

    private init(part: Part, strings: [String]) { self.part = part; self.strings = strings }

    static func parse(_ data: Data, as part: Part, strings: [String] = []) throws -> SheetXML {
        guard let xml = String(data: data, encoding: .utf8), !xml.contains("<!DOCTYPE") else { throw ProfileImportError.format }
        let result = SheetXML(part: part, strings: strings)
        let parser = XMLParser(data: data)
        parser.delegate = result
        parser.shouldResolveExternalEntities = false
        guard parser.parse(), result.failure == nil else { throw result.failure ?? ProfileImportError.format }
        return result
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes a: [String: String]) {
        let name = name.split(separator: ":").last.map(String.init) ?? name
        switch (part, name) {
        case (.workbook, "sheet"):
            if let name = a["name"], let id = a["r:id"] { sheets.append((name, id)) }
        case (.relationships, "Relationship"):
            if let id = a["Id"], let path = a["Target"], a["TargetMode"] != "External" {
                relationships[id] = path
                if a["Type"]?.hasSuffix("/sharedStrings") == true { sharedStrings = path }
            }
        case (.strings, "si"): inline = ""
        case (.rows, "row"):
            let next: Int
            if let raw = a["r"] {
                guard let n = Int(raw) else { failure = .format; parser.abortParsing(); return }
                next = n
            } else { next = row + 1 }
            guard next > row, next <= 1_048_576 else { failure = .format; parser.abortParsing(); return }
            row = next
            cells = []
        case (.rows, "c"):
            cellType = a["t"] ?? ""; inline = ""; value = ""; hasFormula = false
            col = cells.count
            if let ref = a["r"] {
                var number = 0
                for ascii in ref.utf8.prefix(while: { (65...90).contains($0) }) {
                    number = number * 26 + Int(ascii - 64)
                    guard number <= 256 else { failure = .format; parser.abortParsing(); return }
                }
                guard number > 0 else { failure = .format; parser.abortParsing(); return }
                col = number - 1
            }
        case (.rows, "v"): collectingValue = true
        case (.rows, "f"): hasFormula = true
        case (.rows, "t"), (.strings, "t"): collectingText = !phonetic
        case (.rows, "rPh"), (.strings, "rPh"): phonetic = true
        default: break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if collectingValue { value += string }
        if collectingText { inline += string }
    }

    // Excel 用 _x005F_ 保护正文里的 _xHHHH_。只解码一遍，以免改变密码中的字面量。
    private func cellText() -> String {
        guard inline.contains("_") else { return inline }
        return inline.replacing(#/_[xX]([0-9a-fA-F]{4})_/#) { match in
            guard let code = UInt32(match.1, radix: 16), let scalar = UnicodeScalar(code) else { return String(match.0) }
            return String(scalar)
        }
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        switch (part, name.split(separator: ":").last ?? "") {
        case (_, "t"): collectingText = false
        case (_, "rPh"): phonetic = false
        case (.strings, "si"): strings.append(cellText())
        case (.rows, "v"): collectingValue = false
        case (.rows, "c"):
            if cellType == "s" {
                guard let n = Int(value), strings.indices.contains(n) else { failure = .format; parser.abortParsing(); return }
                value = strings[n]
            } else if cellType == "inlineStr" { value = cellText() }
            else if cellType == "e" || (hasFormula && value.isEmpty) {
                failure = ProfileImportError(L10n.text("第 %lld 行包含错误或未计算的公式，请在 Excel 中转为值。", row))
                parser.abortParsing(); return
            } else if (cellType.isEmpty || cellType == "n"), value.lowercased().contains("e"),
                      let decimal = Decimal(string: value, locale: Locale(identifier: "en_US_POSIX")) {
                value = NSDecimalNumber(decimal: decimal).stringValue
            }
            guard col >= cells.count, col < 256 else { failure = .format; parser.abortParsing(); return }
            cells.append(contentsOf: repeatElement("", count: col - cells.count))
            cells.append(value)
        case (.rows, "row"):
            if cells.contains(where: { !$0.isEmpty }) { rows.append(.init(number: row, cells: cells)) }
            if rows.count > 1001 { failure = .limit; parser.abortParsing() }
        default: break
        }
    }
}
