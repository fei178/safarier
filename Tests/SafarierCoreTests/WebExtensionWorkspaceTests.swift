import XCTest
@testable import SafarierCore

final class WebExtensionWorkspaceTests: XCTestCase {
    private func makeUnpackedExtension() throws -> (SafarierWorkspace, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("extension-workspace-\(UUID().uuidString)", isDirectory: true)
        let source = root.appendingPathComponent("source", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try Data(#"{"manifest_version":3,"name":"Example Tools","version":"1.2.3","content_scripts":[{"matches":["https://example.com/*"],"js":["content.js"]}]}"#.utf8)
            .write(to: source.appendingPathComponent("manifest.json"))
        try Data("console.log('example');".utf8).write(to: source.appendingPathComponent("content.js"))
        return (SafarierWorkspace(root: root.appendingPathComponent("store", isDirectory: true)), source)
    }

    func testImportEnableDisableAndRemoveUnpackedExtension() throws {
        let (workspace, source) = try makeUnpackedExtension()
        let record = try workspace.importExtension(from: source)
        XCTAssertEqual(record.name, "Example Tools")
        XCTAssertEqual(record.version, "1.2.3")
        XCTAssertEqual(record.manifestVersion, 3)
        XCTAssertTrue(FileManager.default.fileExists(atPath: workspace.extensionResourceURL(for: record).appendingPathComponent("manifest.json").path))
        XCTAssertTrue(try workspace.enabledExtensions().isEmpty)

        let other = SafarierWorkspace(root: workspace.root)
        try workspace.setExtensionEnabled(true, for: record)
        XCTAssertEqual(try other.enabledExtensions().map(\.id), [record.id])
        try other.setExtensionEnabled(false, for: record)
        XCTAssertTrue(try workspace.enabledExtensions().isEmpty)
        XCTAssertEqual(try workspace.removeExtension(name: "example tools"), record)
        XCTAssertTrue(try workspace.extensionRecords().isEmpty)
    }

    private func zip(in directory: URL, paths: [String]) throws -> URL {
        let url = directory.deletingLastPathComponent().appendingPathComponent("\(UUID()).ZIP")
        let zip = Process()
        zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        zip.currentDirectoryURL = directory
        zip.arguments = ["-qry", url.path] + paths
        try zip.run()
        zip.waitUntilExit()
        XCTAssertEqual(zip.terminationStatus, 0)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testZipImportsOnlyExtensionResourcesAtRootOrInsideFolder() throws {
        let (workspace, source) = try makeUnpackedExtension()
        let flat = try zip(in: source, paths: ["."])
        let first = try workspace.importExtension(from: flat)
        XCTAssertEqual(first.name, "Example Tools")
        XCTAssertFalse(first.isEnabled)
        try workspace.removeExtension(name: first.name)

        let parent = source.deletingLastPathComponent()
        let wrapped = parent.appendingPathComponent("示例 Tools")
        try FileManager.default.moveItem(at: source, to: wrapped)
        try FileManager.default.copyItem(at: wrapped, to: parent.appendingPathComponent("__MACOSX"))
        let archive = try zip(in: parent, paths: [wrapped.lastPathComponent, "__MACOSX"])
        let record = try workspace.importExtension(from: archive)
        let files = try FileManager.default.contentsOfDirectory(atPath: workspace.extensionsDirectory.appendingPathComponent(record.id.uuidString).path)
        XCTAssertEqual(Set(files), ["manifest.json", "content.js"])
        XCTAssertThrowsError(try workspace.importExtension(from: flat)) { error in
            XCTAssertEqual(error as? WorkspaceError, .extensionAlreadyInstalled(record.name))
        }
        XCTAssertEqual(try workspace.extensionRecords(), [record])
    }

    func testZipRejectsAmbiguousPackagesLinksAndTraversalWithoutInstalling() throws {
        let (workspace, source) = try makeUnpackedExtension()
        let parent = source.deletingLastPathComponent()
        let fm = FileManager.default
        try fm.copyItem(at: source, to: parent.appendingPathComponent("other"))
        let multiple = try zip(in: parent, paths: ["source", "other"])
        XCTAssertThrowsError(try workspace.importExtension(from: multiple)) { error in
            XCTAssertEqual(error as? WorkspaceError, .multipleExtensionManifests)
        }
        let traversal = try zip(in: source, paths: ["manifest.json", "../other/content.js"])
        try fm.createSymbolicLink(atPath: source.appendingPathComponent("link").path, withDestinationPath: "../other")
        let link = try zip(in: source, paths: ["."])
        for archive in [traversal, link] {
            XCTAssertThrowsError(try workspace.importExtension(from: archive)) { error in
                XCTAssertEqual(error as? WorkspaceError, .invalidExtensionArchive)
            }
        }
        XCTAssertTrue(try workspace.extensionRecords().isEmpty)
        XCTAssertFalse(fm.fileExists(atPath: workspace.extensionsDirectory.path))
    }

    func testLegacySelectionsDoNotGrantAccessToAllProfiles() throws {
        let (workspace, _) = try makeUnpackedExtension()
        let first = UUID(), second = UUID()
        try FileManager.default.createDirectory(at: workspace.root, withIntermediateDirectories: true)
        try Data("""
        {"version":1,"records":[{"id":"\(first)","name":"Example Tools","version":"1.0",
        "manifestVersion":2,"enabledProfileIDs":["\(UUID())"]},
        {"id":"\(second)","name":"Example Tools","version":"1.1","manifestVersion":2,"enabledProfileIDs":[]}]}
        """.utf8).write(to: workspace.extensionsStoreURL)
        let records = try workspace.extensionRecords()
        XCTAssertEqual(records.map(\.packageID), [first, second])
        XCTAssertEqual(records.map(\.needsGlobalConfirmation), [true, false])
        XCTAssertTrue(try workspace.enabledExtensions().isEmpty)
        XCTAssertThrowsError(try workspace.removeExtension(name: "Example Tools"))
        try workspace.removeExtension(records[1])
        XCTAssertEqual(try workspace.extensionRecords(), [records[0]])
        try workspace.setExtensionEnabled(true, for: records[0])
        let enabled = try XCTUnwrap(workspace.enabledExtensions().first)
        XCTAssertEqual(enabled.id, first)
        XCTAssertFalse(enabled.needsGlobalConfirmation)
    }

    func testConcurrentWorkspacesKeepOtherGlobalSwitches() throws {
        let (workspace, _) = try makeUnpackedExtension()
        let records = (0..<16).map { SafarierExtensionRecord(name: "Example \($0)", version: "1", manifestVersion: 3) }
        try JSONDocumentStore<SafarierExtensionRecord>(fileURL: workspace.extensionsStoreURL).save(records)
        DispatchQueue.concurrentPerform(iterations: records.count) { index in
            let other = SafarierWorkspace(root: workspace.root)
            do { try other.setExtensionEnabled(true, for: records[index]) }
            catch { XCTFail("并发修改扩展失败：\(error)") }
        }
        XCTAssertEqual(try workspace.enabledExtensions().map(\.id), records.map(\.id))
    }

    func testUpdateReplacesOnlyCurrentPackageEvenWhileRunning() throws {
        let (workspace, source) = try makeUnpackedExtension()
        let original = try workspace.importExtension(from: source)
        let lock = try ProfileLock.acquire(profileID: UUID(), in: workspace.locksDirectory)
        defer { lock.release() }
        let fm = FileManager.default
        let manifest = source.appendingPathComponent("manifest.json")
        try Data(#"{"manifest_version":3,"name":"Other","version":"1"}"#.utf8).write(to: manifest)
        let other = try workspace.importExtension(from: source)
        try fm.removeItem(at: source.appendingPathComponent("content.js"))
        let json = #"{"manifest_version":3,"name":"Example Tools","version":"1.10","permissions":["storage"],"host_permissions":["https://example.com/*"]}"#
        try Data(json.utf8).write(to: source.appendingPathComponent("manifest.json"))
        let archive = try zip(in: source, paths: ["."])
        let package = try workspace.prepareExtension(from: archive, replacing: original)
        XCTAssertEqual(package.manifest.permissions, ["storage"])
        XCTAssertEqual(package.manifest.sites, ["https://example.com/*"])
        // 确认前源文件已变，另一个进程也改了开关。安装应使用预览过的包和最新的开关。
        try Data().write(to: archive)
        try workspace.setExtensionEnabled(true, for: original)
        let updated = try workspace.installExtension(package)
        XCTAssertEqual(updated.id, original.id)
        XCTAssertNotEqual(updated.packageID, original.packageID)
        XCTAssertTrue(updated.isEnabled)
        XCTAssertEqual(try workspace.enabledExtensions(), [updated])
        XCTAssertThrowsError(try workspace.installExtension(package))
        XCTAssertThrowsError(try workspace.removeExtension(original))
        XCTAssertThrowsError(try workspace.setExtensionEnabled(false, for: original))
        XCTAssertThrowsError(try workspace.extensionManifest(for: original))
        XCTAssertFalse(fm.fileExists(atPath: workspace.extensionResourceURL(for: original).path))
        XCTAssertEqual(try workspace.extensionManifest(for: updated).version, "1.10")
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: workspace.extensionResourceURL(for: updated).path), ["manifest.json"])

        try Data(#"{"manifest_version":3,"name":"Example Tools","version":"2"}"#.utf8).write(to: manifest)
        let latest = try workspace.installExtension(workspace.prepareExtension(from: source, replacing: updated))
        XCTAssertEqual(latest.id, original.id)
        XCTAssertTrue(latest.isEnabled)
        XCTAssertEqual(try workspace.extensionRecords(), [latest, other])
        XCTAssertEqual(Set(try fm.contentsOfDirectory(atPath: workspace.extensionsDirectory.path)),
                       [latest.packageID.uuidString, other.packageID.uuidString])
        XCTAssertEqual(try workspace.extensionManifest(for: other).name, other.name)
        try workspace.removeExtension(latest)
        try workspace.cleanUpUnusedExtensionPackages()
        XCTAssertEqual(try workspace.extensionRecords(), [other])
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: workspace.extensionsDirectory.path), [other.packageID.uuidString])
    }

    func testRejectedUpdateAndWriteFailureKeepCurrentPackage() throws {
        let (workspace, source) = try makeUnpackedExtension()
        let record = try workspace.importExtension(from: source)
        XCTAssertThrowsError(try workspace.prepareExtension(from: source, replacing: record)) { error in
            XCTAssertEqual(error as? WorkspaceError, .extensionVersionNotNewer)
        }
        let manifest = source.appendingPathComponent("manifest.json")
        try Data(#"{"manifest_version":3,"name":"Other","version":"2"}"#.utf8).write(to: manifest)
        XCTAssertThrowsError(try workspace.prepareExtension(from: source, replacing: record)) { error in
            XCTAssertEqual(error as? WorkspaceError, .extensionMismatch)
        }
        try Data(#"{"manifest_version":3,"name":"Example Tools","version":"2"}"#.utf8).write(to: manifest)
        let package = try workspace.prepareExtension(from: source, replacing: record)
        let path = workspace.extensionsStoreURL.path
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: path)
        defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: path) }
        XCTAssertThrowsError(try workspace.installExtension(package))
        XCTAssertEqual(try workspace.extensionRecords(), [record])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: workspace.extensionsDirectory.path), [record.id.uuidString])
        XCTAssertEqual(try workspace.extensionManifest(for: record).version, record.version)
    }

    func testManifestReadsLocalizedDisplayValuesAndOnlyPackageIcons() throws {
        let (workspace, source) = try makeUnpackedExtension()
        let locale = source.appendingPathComponent("_locales/en")
        try FileManager.default.createDirectory(at: locale, withIntermediateDirectories: true)
        try Data(#"{"title":{"message":"Tools"},"summary":{"message":"Test extension"}}"#.utf8)
            .write(to: locale.appendingPathComponent("messages.json"))
        let json = #"{"manifest_version":2,"default_locale":"en","name":"__MSG_title__","description":"__MSG_summary__","version":"1","icons":{"64":"../outside.png"},"permissions":["cookies","<all_urls>"]}"#
        try Data(json.utf8).write(to: source.appendingPathComponent("manifest.json"))
        let package = try workspace.prepareExtension(from: source)
        XCTAssertEqual(package.manifest.name, "Tools")
        XCTAssertEqual(package.manifest.summary, "Test extension")
        XCTAssertNil(package.manifest.iconURL)
        XCTAssertEqual(package.manifest.permissions, ["cookies"])
        XCTAssertEqual(package.manifest.sites, ["<all_urls>"])

        for (icon, expected) in [(#""toolbar.png""#, "toolbar.png"), (#"{"16":"small.png","32":"large.png"}"#, "large.png"), (#""../outside.png""#, nil)] {
            let action = #"{"manifest_version":3,"name":"Tools","version":"1","action":{"default_icon":\#(icon)}}"#
            try Data(action.utf8).write(to: source.appendingPathComponent("manifest.json"))
            XCTAssertEqual(try workspace.prepareExtension(from: source).manifest.iconURL?.lastPathComponent, expected)
        }

        let installed = try workspace.installExtension(package)
        try Data(#"{"title":{"message":"Other"}}"#.utf8).write(to: locale.appendingPathComponent("messages.json"))
        let next = json.replacingOccurrences(of: #""version":"1""#, with: #""version":"2""#)
        try Data(next.utf8).write(to: source.appendingPathComponent("manifest.json"))
        XCTAssertThrowsError(try workspace.prepareExtension(from: source, replacing: installed)) { error in
            XCTAssertEqual(error as? WorkspaceError, .extensionMismatch)
        }
    }

    func testConcurrentDuplicateImportsKeepOneResourceDirectory() throws {
        let (workspace, source) = try makeUnpackedExtension()
        DispatchQueue.concurrentPerform(iterations: 8) { _ in
            do { try SafarierWorkspace(root: workspace.root).importExtension(from: source) }
            catch WorkspaceError.extensionAlreadyInstalled("Example Tools") { return }
            catch { XCTFail("并发导入扩展失败：\(error)") }
        }
        let records = try workspace.extensionRecords()
        XCTAssertEqual(records.count, 1)
        let record = try XCTUnwrap(records.first)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: workspace.extensionsDirectory.path), [record.id.uuidString])
    }

    func testFailedMetadataWriteRemovesCopiedResources() throws {
        let (workspace, source) = try makeUnpackedExtension()
        try JSONDocumentStore<SafarierExtensionRecord>(fileURL: workspace.extensionsStoreURL).save([])
        let path = workspace.extensionsStoreURL.path
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: path)
        defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: path) }

        XCTAssertThrowsError(try workspace.importExtension(from: source))
        XCTAssertTrue(try workspace.extensionRecords().isEmpty)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: workspace.extensionsDirectory.path).isEmpty)
    }

    func testImportAppexResourcesAndRejectUnsupportedManifest() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("extension-appex-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let resources = root.appendingPathComponent("Demo.appex/Contents/Resources", isDirectory: true)
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        try Data(#"{"manifest_version":2,"name":"App Extension","version":"1"}"#.utf8).write(to: resources.appendingPathComponent("manifest.json"))
        let workspace = SafarierWorkspace(root: root.appendingPathComponent("store", isDirectory: true))
        let record = try workspace.importExtension(from: root.appendingPathComponent("Demo.appex"))
        XCTAssertEqual(record.manifestVersion, 2)

        let bad = root.appendingPathComponent("bad", isDirectory: true)
        try FileManager.default.createDirectory(at: bad, withIntermediateDirectories: true)
        try Data(#"{"manifest_version":1,"name":"Old","version":"1"}"#.utf8).write(to: bad.appendingPathComponent("manifest.json"))
        XCTAssertThrowsError(try workspace.importExtension(from: bad)) { error in
            guard case WorkspaceError.unsupportedExtensionManifestVersion(1) = error else {
                return XCTFail("unexpected error: \(error)")
            }
        }
    }
}
