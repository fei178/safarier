import XCTest
import AppKit
import UniformTypeIdentifiers
import SafarierCore
@testable import Safarier

@MainActor
final class ExtensionManagementTests: XCTestCase {
    private var workspace: SafarierWorkspace!
    private var source: URL!
    private var model: ManagerModel!

    override func setUp() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("extension-manager-\(UUID())", isDirectory: true)
        workspace = SafarierWorkspace(root: root)
        source = root.appendingPathComponent("Example", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try Data(#"{"manifest_version":3,"name":"Example","version":"1.0","description":"Local tools"}"#.utf8)
            .write(to: source.appendingPathComponent("manifest.json"))
        model = ManagerModel(workspace: workspace)
        model.selection = .extensions
    }

    override func tearDown() async throws {
        model = nil
        try? FileManager.default.removeItem(at: workspace.root)
    }

    func testImportPanelAndCancelPreview() async throws {
        let panel = ExtensionManagementView.importPanel()
        XCTAssertTrue(panel.canChooseDirectories && panel.canChooseFiles)
        XCTAssertFalse(panel.allowsMultipleSelection)
        XCTAssertFalse(panel.treatsFilePackagesAsDirectories)
        XCTAssertEqual(Set(panel.allowedContentTypes), [.folder, .applicationExtension, .zip])
        await model.prepareExtension(from: source)
        guard case .installExtension(let package) = model.sheet else { return XCTFail("未显示添加确认") }
        XCTAssertEqual(package.manifest.summary, "Local tools")
        XCTAssertNil(package.replacing)
        model.sheet = nil
        XCTAssertTrue(try workspace.extensionRecords().isEmpty)
        XCTAssertFalse(model.processingExtension)
    }

    func testGlobalSwitchAndUpdateSurviveReload() async throws {
        await model.prepareExtension(from: source)
        guard case .installExtension(let package) = model.sheet else { return XCTFail("未显示添加确认") }
        await model.installExtension(package)
        XCTAssertNil(model.sheet)
        let record = try XCTUnwrap(model.extensions.first)
        XCTAssertFalse(record.isEnabled)
        model.setExtensionEnabled(true, for: record)
        let profile = Profile(name: "New", mode: .ephemeral)
        try workspace.profiles.insert(profile)
        model.reload()
        XCTAssertTrue(try XCTUnwrap(model.extensions.first).isEnabled)
        XCTAssertEqual(try workspace.enabledExtensions(), model.extensions)

        try Data(#"{"manifest_version":3,"name":"Example","version":"1.1","permissions":["storage"]}"#.utf8)
            .write(to: source.appendingPathComponent("manifest.json"))
        await model.prepareExtension(from: source, replacing: model.extensions[0])
        guard case .installExtension(let update) = model.sheet else { return XCTFail("未显示更新确认") }
        XCTAssertEqual(update.previousManifest?.version, "1.0")
        XCTAssertEqual(update.manifest.permissions, ["storage"])
        await model.installExtension(update)
        XCTAssertEqual(model.extensions.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: workspace.extensionResourceURL(for: record).path))
        let updated = try XCTUnwrap(model.extensions.first)
        XCTAssertEqual(updated.id, record.id)
        XCTAssertEqual(updated.version, "1.1")
        XCTAssertTrue(updated.isEnabled)
        XCTAssertNil(model.message)
        model.setExtensionEnabled(false, for: updated)
        XCTAssertTrue(try workspace.enabledExtensions().isEmpty)
        XCTAssertFalse(try XCTUnwrap(model.extensions.first).isEnabled)
        model.delete(updated)
        XCTAssertTrue(model.extensions.isEmpty)
        XCTAssertTrue(try workspace.extensionRecords().isEmpty)
    }

    func testCleanupFailureReportsCommittedVersionWithoutRollingItBack() async throws {
        let original = try workspace.importExtension(from: source)
        let oldPackage = workspace.extensionResourceURL(for: original)
        try Data(#"{"manifest_version":3,"name":"Example","version":"2.0"}"#.utf8)
            .write(to: source.appendingPathComponent("manifest.json"))
        let update = try workspace.prepareExtension(from: source, replacing: original)
        let fm = FileManager.default
        try fm.setAttributes([.immutable: true], ofItemAtPath: oldPackage.path)
        defer { try? fm.setAttributes([.immutable: false], ofItemAtPath: oldPackage.path) }
        await model.installExtension(update)
        XCTAssertEqual(model.message?.title, L10n.text("清理旧扩展文件失败"))
        let current = try XCTUnwrap(model.extensions.first)
        XCTAssertEqual(try workspace.extensionRecords(), [current])
        XCTAssertEqual(try workspace.extensionManifest(for: current).version, "2.0")
        try fm.setAttributes([.immutable: false], ofItemAtPath: oldPackage.path)
        try workspace.cleanUpUnusedExtensionPackages()
        XCTAssertFalse(fm.fileExists(atPath: oldPackage.path))
    }

    func testFailedUpdateAndStaleSwitchDoNotOverwriteDisk() async throws {
        let record = try workspace.importExtension(from: source)
        model.reload()
        await model.prepareExtension(from: source, replacing: record)
        XCTAssertNil(model.sheet)
        XCTAssertNotNil(model.message)
        XCTAssertEqual(model.extensions, [record])
        model.message = nil
        try workspace.removeExtension(record)
        model.setExtensionEnabled(true, for: record)
        XCTAssertNotNil(model.message)
        XCTAssertTrue(model.extensions.isEmpty)
        XCTAssertTrue(try workspace.extensionRecords().isEmpty)
    }
}
