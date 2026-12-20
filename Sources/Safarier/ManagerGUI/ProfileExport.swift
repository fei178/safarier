import Foundation
import SafarierCore

enum ProfileExportFormat: String, CaseIterable {
    case xlsx, txt

    var title: String {
        self == .xlsx ? L10n.text("Excel 文件 (*.xlsx)") : L10n.text("文本文件 (*.txt)")
    }
}

enum ProfileExportField: Hashable, CaseIterable {
    case column(ProfileListColumn), tabs, proxy, channel, device, language, timeZone

    static let allCases: [Self] = [.column(.number), .column(.id), .column(.group), .column(.name),
                                   .column(.notes), .column(.tags), .column(.platform), .tabs, .column(.outbound), .proxy,
                                   .column(.created), .column(.mode), .channel, .device, .language, .timeZone]

    enum Section: CaseIterable {
        case browser, network, fingerprint
        var title: String {
            switch self {
            case .browser: return L10n.text("浏览器信息")
            case .network: return L10n.text("代理配置")
            case .fingerprint: return L10n.text("指纹信息")
            }
        }
    }

    var section: Section {
        switch self {
        case .proxy, .channel: return .network
        case .device, .language, .timeZone: return .fingerprint
        case .column, .tabs: return .browser
        }
    }

    var title: String {
        switch self {
        case .column(let column): return column.title
        case .tabs: return L10n.text("启动页签")
        case .proxy: return L10n.text("代理配置")
        case .channel: return L10n.text("IP 查询渠道")
        case .device: return L10n.text("机型")
        case .language: return L10n.text("语言")
        case .timeZone: return L10n.text("时区")
        }
    }

    func value(for row: ProfileListRow) -> String {
        switch self {
        case .column(let column): return row.text(for: column)
        case .tabs: return row.profile.startupTabs.map { $0.url.absoluteString }.joined(separator: "\n")
        case .channel: return row.profile.ipLookupService.rawValue
        case .device: return row.profile.deviceModel.flatMap(MacDeviceModel.preset)?.name ?? L10n.text("跟随系统")
        case .language: return DisplayText.languages(of: row.profile)
        case .timeZone: return DisplayText.timeZone(of: row.profile)
        case .proxy: return [row.outbound, row.outboundDetail].filter { !$0.isEmpty }.joined(separator: " · ")
        }
    }
}

struct ProfileExportTarget: Identifiable {
    let id = UUID()
    let rows: [ProfileListRow]

    func write(fields: [ProfileExportField], format: ProfileExportFormat, to url: URL) throws {
        let table = [fields.map(\.title)] + rows.map { row in fields.map { $0.value(for: row) } }
        switch format {
        case .txt:
            let lines = table.map { row in
                row.map { field in
                    guard field.contains(where: { $0 == "\"" || $0 == "\t" || $0.isNewline }) else { return field }
                    return "\"" + field.replacingOccurrences(of: "\"", with: "\"\"") + "\""
                }.joined(separator: "\t")
            }
            try Data((lines.joined(separator: "\r\n") + "\r\n").utf8).write(to: url, options: .atomic)
        case .xlsx:
            try Self.writeWorkbook(table, to: url)
        }
    }

    static func writeWorkbook(_ table: [[String]], sheetName: String = "Profiles", textColumns: Bool = false, to url: URL) throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: dir) }
        let namespace = "http://schemas.openxmlformats.org"
        let spreadsheet = namespace + "/spreadsheetml/2006/main"
        let rels = namespace + "/package/2006/relationships"
        let office = namespace + "/officeDocument/2006/relationships"
        let types = "application/vnd.openxmlformats-officedocument.spreadsheetml"
        let files = [
            "[Content_Types].xml": """
            <Types xmlns="\(namespace)/package/2006/content-types">
              <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>
              <Override PartName="/xl/workbook.xml" ContentType="\(types).sheet.main+xml"/>
              <Override PartName="/xl/worksheets/sheet1.xml" ContentType="\(types).worksheet+xml"/>
              <Override PartName="/xl/styles.xml" ContentType="\(types).styles+xml"/>
            </Types>
            """,
            "_rels/.rels": """
            <Relationships xmlns="\(rels)"><Relationship Id="r1" Type="\(office)/officeDocument" Target="xl/workbook.xml"/></Relationships>
            """,
            "xl/workbook.xml": """
            <workbook xmlns="\(spreadsheet)" xmlns:r="\(office)"><sheets><sheet name="\(spreadsheetText(sheetName))" sheetId="1" r:id="r1"/></sheets></workbook>
            """,
            "xl/_rels/workbook.xml.rels": """
            <Relationships xmlns="\(rels)">
              <Relationship Id="r1" Type="\(office)/worksheet" Target="worksheets/sheet1.xml"/>
              <Relationship Id="r2" Type="\(office)/styles" Target="styles.xml"/>
            </Relationships>
            """,
            "xl/styles.xml": """
            <styleSheet xmlns="\(spreadsheet)">
              <fonts count="1"><font><sz val="11"/><name val="Calibri"/></font></fonts>
              <fills count="2"><fill><patternFill patternType="none"/></fill><fill><patternFill patternType="gray125"/></fill></fills>
              <borders count="1"><border/></borders>
              <cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs>
              <cellXfs count="2">
                <xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0"/>
                <xf numFmtId="49" fontId="0" fillId="0" borderId="0" xfId="0" applyNumberFormat="1"/>
              </cellXfs>
              <cellStyles count="1"><cellStyle name="Normal" xfId="0" builtinId="0"/></cellStyles>
            </styleSheet>
            """
        ]
        for (path, xml) in files {
            let file = dir.appendingPathComponent(path)
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(xml.utf8).write(to: file)
        }
        let sheetPath = "xl/worksheets/sheet1.xml"
        let sheet = dir.appendingPathComponent(sheetPath)
        try fm.createDirectory(at: sheet.deletingLastPathComponent(), withIntermediateDirectories: true)
        var contents = "<worksheet xmlns=\"\(spreadsheet)\">"
        if textColumns, let headers = table.first, !headers.isEmpty {
            // 模板的空白列也用 Excel 文本格式，防止输入账号、密码时丢掉前导零或转成公式。
            contents += "<cols><col min=\"1\" max=\"\(headers.count)\" width=\"18\" customWidth=\"1\" style=\"1\"/></cols>"
        }
        contents += "<sheetData>"
        for row in table {
            contents += "<row>"
            for value in row {
                guard value.utf16.count <= 32767 else { throw ExportError.cellTooLong }
                let escaped = spreadsheetText(value)
                contents += "<c t=\"inlineStr\"><is><t xml:space=\"preserve\">\(escaped)</t></is></c>"
            }
            contents += "</row>"
        }
        contents += "</sheetData></worksheet>"
        try Data(contents.utf8).write(to: sheet)
        let archive = dir.appendingPathComponent("export.xlsx")
        let zip = Process()
        zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        zip.currentDirectoryURL = dir
        zip.arguments = ["-q", "-X", archive.lastPathComponent] + files.keys.sorted() + [sheetPath]
        zip.standardOutput = FileHandle.nullDevice
        zip.standardError = FileHandle.nullDevice
        try zip.run()
        zip.waitUntilExit()
        guard zip.terminationStatus == 0 else { throw CocoaError(.fileWriteUnknown) }
        try Data(contentsOf: archive, options: .mappedIfSafe).write(to: url, options: .atomic)
    }

    private static func spreadsheetText(_ value: String) -> String {
        // Excel 解码 _xHHHH_ 转义，先保护正文中的字面量，再编码 XML 不接受的控制字符。
        var result = ""
        let protected = value.replacingOccurrences(of: "_(?=[xX][0-9a-fA-F]{4}_)", with: "_x005F_", options: .regularExpression)
        for scalar in protected.unicodeScalars {
            switch scalar {
            case "&": result += "&amp;"
            case "<": result += "&lt;"
            case ">": result += "&gt;"
            case "\r": result += "&#13;"
            default:
                if (scalar.value < 32 && scalar != "\t" && scalar != "\n") || scalar.value == 0xFFFE || scalar.value == 0xFFFF {
                    result += String(format: "_x%04X_", scalar.value)
                } else { result.unicodeScalars.append(scalar) }
            }
        }
        return result
    }

    private enum ExportError: LocalizedError {
        case cellTooLong
        var errorDescription: String? { L10n.text("单元格超过 Excel 长度限制，请使用文本文件导出。") }
    }
}
