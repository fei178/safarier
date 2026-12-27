import XCTest
@testable import SafarierCore

final class MacDeviceModelTests: XCTestCase {
    func testPresetsMatchSpec() throws {
        // 所有预设 ID 都可能已写入 Profile，不能只核对总数。
        let ids: Set<String> = [
            "macbook-pro-16-m5-max", "macbook-pro-16-m5-pro", "macbook-pro-16-m4-max", "macbook-pro-16-m4-pro",
            "macbook-pro-16-m3-max", "macbook-pro-16-m2-max", "macbook-pro-16-m1-pro",
            "macbook-pro-14-m5-max", "macbook-pro-14-m5-pro", "macbook-pro-14-m5",
            "macbook-pro-14-m4-max", "macbook-pro-14-m4-pro", "macbook-pro-14-m4",
            "macbook-pro-14-m3-pro", "macbook-pro-14-m2-pro", "macbook-pro-14-m1-pro",
            "macbook-air-15-m4", "macbook-air-15-m3", "macbook-air-15-m2",
            "macbook-air-13-m4", "macbook-air-13-m3", "macbook-air-13-m2", "macbook-air-13-m1",
            "imac-24-m4", "imac-24-m3", "imac-24-m1",
            "mac-studio-m4-max", "mac-studio-m3-ultra", "mac-studio-m2-ultra", "mac-studio-m2-max",
            "mac-mini-m4-pro", "mac-mini-m4", "mac-mini-m2", "mac-pro-m2-ultra",
        ]
        XCTAssertEqual(MacDeviceModel.presets.count, ids.count)
        XCTAssertEqual(Set(MacDeviceModel.presets.map(\.id)), ids)

        let mbp16 = try XCTUnwrap(MacDeviceModel.preset("macbook-pro-16-m3-max"))
        XCTAssertEqual(mbp16.name, "MacBook Pro 16\" (M3 Max)")
        XCTAssertEqual(mbp16.chip, "Apple M3 Max")
        XCTAssertEqual([mbp16.cpuCores, mbp16.gpuCores], [16, 40])
        XCTAssertEqual([mbp16.viewportWidth, mbp16.viewportHeight, mbp16.pixelWidth, mbp16.pixelHeight], [1728, 1117, 3456, 2234])

        XCTAssertEqual(MacDeviceModel.preset("macbook-pro-14-m3-pro")?.viewportSize, CGSize(width: 1512, height: 982))
        XCTAssertEqual(MacDeviceModel.preset("mac-studio-m2-ultra")?.cpuCores, 24)
        XCTAssertEqual(MacDeviceModel.preset("mac-studio-m2-ultra")?.gpuCores, 76)
        XCTAssertEqual(MacDeviceModel.preset("macbook-air-13-m2")?.viewportSize, CGSize(width: 1470, height: 956))
        XCTAssertNil(MacDeviceModel.preset("iphone"))
    }

    /// MacBook Pro 是 XDR（P3 + HDR）；MacBook Air、iMac 是 P3 + SDR；Mac Studio 按接 Studio Display（5K Retina，P3，SDR）算。
    func testPresetDisplayTraits() throws {
        for model in MacDeviceModel.presets where model.id.hasPrefix("macbook-pro") {
            XCTAssertTrue(model.displayP3 && model.displayHDR, model.name)
            XCTAssertGreaterThan(model.maxEDRHeadroom, 1)
            XCTAssertEqual(model.scale, 2, model.name)
        }
        for model in MacDeviceModel.presets where model.id.hasPrefix("macbook-air") || model.id.hasPrefix("imac") {
            XCTAssertTrue(model.displayP3 && !model.displayHDR, model.name)
            XCTAssertEqual(model.scale, 2, model.name)
        }
        let studio = MacDeviceModel.macStudioM2Ultra
        XCTAssertEqual([studio.screenWidth, studio.screenHeight, studio.scale], [2560, 1440, 2], "Studio Display 5K 默认「看起来像」2560×1440")
        XCTAssertEqual([studio.viewportWidth, studio.viewportHeight], [1600, 960])
        XCTAssertTrue(studio.displayP3)
        XCTAssertFalse(studio.displayHDR)
        XCTAssertEqual([studio.cpuCores, studio.gpuCores], [24, 76])

        let mini = try XCTUnwrap(MacDeviceModel.preset("mac-mini-m2"))
        XCTAssertEqual(mini.scale, 2)
        XCTAssertFalse(mini.displayP3 || mini.displayHDR)
        let macPro = try XCTUnwrap(MacDeviceModel.preset("mac-pro-m2-ultra"))
        XCTAssertTrue(macPro.displayP3 && macPro.displayHDR)
    }

    /// M4 / M5 世代：MacBook Pro 是 XDR，MacBook Air 是 P3 + SDR，Mac Studio 按 Studio Display（2560×1440 @2x，P3，SDR，推荐视口 1600×960）。
    func testLatestGenerationPresets() throws {
        let expected: [(id: String, name: String, chip: String, cpu: Int, gpu: Int, size: CGSize)] = [
            ("macbook-pro-16-m5-max", "MacBook Pro 16\" (M5 Max)", "Apple M5 Max", 16, 40, CGSize(width: 1728, height: 1117)),
            ("macbook-pro-16-m5-pro", "MacBook Pro 16\" (M5 Pro)", "Apple M5 Pro", 14, 20, CGSize(width: 1728, height: 1117)),
            ("macbook-pro-14-m5-max", "MacBook Pro 14\" (M5 Max)", "Apple M5 Max", 14, 32, CGSize(width: 1512, height: 982)),
            ("macbook-pro-14-m5-pro", "MacBook Pro 14\" (M5 Pro)", "Apple M5 Pro", 12, 16, CGSize(width: 1512, height: 982)),
            ("macbook-pro-14-m5", "MacBook Pro 14\" (M5)", "Apple M5", 10, 10, CGSize(width: 1512, height: 982)),
            ("macbook-air-15-m4", "MacBook Air 15\" (M4)", "Apple M4", 10, 10, CGSize(width: 1710, height: 1107)),
            ("macbook-air-13-m4", "MacBook Air 13\" (M4)", "Apple M4", 10, 10, CGSize(width: 1470, height: 956)),
            ("mac-studio-m3-ultra", "Mac Studio (M3 Ultra · Studio Display)", "Apple M3 Ultra", 28, 60, CGSize(width: 1600, height: 960)),
            ("mac-studio-m4-max", "Mac Studio (M4 Max · Studio Display)", "Apple M4 Max", 16, 40, CGSize(width: 1600, height: 960)),
        ]
        for item in expected {
            let model = try XCTUnwrap(MacDeviceModel.preset(item.id), item.id)
            XCTAssertEqual(model.name, item.name)
            XCTAssertEqual(model.chip, item.chip)
            XCTAssertEqual([model.cpuCores, model.gpuCores], [item.cpu, item.gpu], item.id)
            XCTAssertEqual(model.viewportSize, item.size, item.id)
            XCTAssertEqual(model.scale, 2, item.id)
            XCTAssertTrue(model.displayP3, item.id)
            XCTAssertEqual(model.displayHDR, item.id.hasPrefix("macbook-pro"), item.id)
        }
        // 每组里新机型排在前面。
        XCTAssertEqual(MacDeviceModel.presets.first?.id, "macbook-pro-16-m5-max")
        XCTAssertEqual(MacDeviceModel.presets.first { $0.category == "MacBook Air" }?.id, "macbook-air-15-m4")
        XCTAssertEqual(MacDeviceModel.presets.first { $0.id.hasPrefix("mac-studio") }?.id, "mac-studio-m4-max")
    }

    func testEveryPresetHasAKnownCategory() {
        for model in MacDeviceModel.presets {
            XCTAssertTrue(MacDeviceModel.categories.contains(model.category), "\(model.id): \(model.category)")
        }
        XCTAssertEqual(MacDeviceModel.preset("macbook-air-15-m3")?.viewportSize, CGSize(width: 1710, height: 1107))
        XCTAssertEqual(MacDeviceModel.preset("imac-24-m4")?.viewportSize, CGSize(width: 1600, height: 900))
    }

    // MARK: - 显示器几何

    func testPresetGeometryAndDisplayConstraints() {
        for model in MacDeviceModel.presets {
            XCTAssertTrue(model.cpuCores > 0 && model.gpuCores > 0, model.id)
            XCTAssertTrue(model.hasConsistentDisplay, model.id)
            XCTAssertEqual(model.availableSize, CGSize(width: model.screenWidth, height: model.screenHeight - model.menuBarHeight), model.id)
            XCTAssertEqual(model.scale, 2, model.id)
            XCTAssertEqual(model.pixelWidth, model.viewportWidth * model.scale, model.id)
            XCTAssertEqual(model.pixelHeight, model.viewportHeight * model.scale, model.id)
        }
    }

    func testInconsistentDisplaySpecifications() {
        func valid(height: Int = 900, menu: Int = 25, scale: Int = 2, p3: Bool = true, hdr: Bool = false,
                   maxEDR: Double = 1, currentEDR: Double = 1) -> Bool {
            MacDeviceModel(id: "test", name: "Test", chip: "Test", cpuCores: 1, gpuCores: 1,
                           viewportWidth: 1440, viewportHeight: 900, scale: scale, displayP3: p3, displayHDR: hdr,
                           maxEDRHeadroom: maxEDR, currentEDRHeadroom: currentEDR, screenHeight: height,
                           menuBarHeight: menu).hasConsistentDisplay
        }
        XCTAssertTrue(valid())
        XCTAssertFalse(valid(height: 899))
        XCTAssertFalse(valid(menu: 900))
        XCTAssertFalse(valid(scale: 0))
        XCTAssertFalse(valid(p3: false, hdr: true, maxEDR: 2))
        XCTAssertFalse(valid(hdr: true, maxEDR: 2, currentEDR: 3))
        XCTAssertFalse(valid(maxEDR: 2))
    }

    func testLaptopScreenGeometry() {
        let laptops = MacDeviceModel.presets.filter { $0.id.hasPrefix("macbook") }
        XCTAssertEqual(laptops.count, 23)
        for model in laptops {
            XCTAssertEqual(model.screenSize, model.viewportSize, model.id)
            XCTAssertEqual(model.menuBarHeight, model.id == "macbook-air-13-m1" ? 25 : 37, model.id)
            XCTAssertEqual(model.availWidth, model.screenWidth, model.id)
            XCTAssertEqual(model.availHeight, model.screenHeight - model.menuBarHeight, model.id)
        }
        let mbp16 = MacDeviceModel.macBookPro16M3Max
        XCTAssertEqual([mbp16.screenWidth, mbp16.screenHeight, mbp16.availWidth, mbp16.availHeight], [1728, 1117, 1728, 1080])
        let air = MacDeviceModel.macBookAir13M2
        XCTAssertEqual([air.screenWidth, air.screenHeight, air.availHeight], [1470, 956, 919])
    }

    /// 台式机和 iMac：屏幕是搭配的显示器的「看起来像」分辨率，推荐视口比屏幕小，菜单栏 25。
    func testDesktopScreenGeometry() throws {
        let expected: [(prefix: String, display: String?, screen: [Int], viewport: [Int], p3: Bool, hdr: Bool)] = [
            ("mac-mini-m4", "4K Retina", [1920, 1080], [1440, 820], true, false),
            ("mac-mini-m4-pro", "4K Retina", [1920, 1080], [1440, 820], true, false),
            ("mac-mini-m2", "4K SDR", [1920, 1080], [1440, 810], false, false),
            ("mac-studio-", "Studio Display 5K", [2560, 1440], [1600, 960], true, false),
            ("mac-pro-m2-ultra", "Pro Display XDR 6K", [3008, 1692], [1680, 1000], true, true),
            ("imac-24-", nil, [2240, 1260], [1600, 900], true, false),
        ]
        var covered = Set<String>()
        for item in expected {
            let models = MacDeviceModel.presets.filter { item.prefix.hasSuffix("-") ? $0.id.hasPrefix(item.prefix) : $0.id == item.prefix }
            XCTAssertFalse(models.isEmpty, item.prefix)
            for model in models {
                covered.insert(model.id)
                XCTAssertEqual(model.externalDisplay, item.display, model.id)
                XCTAssertEqual([model.displayP3, model.displayHDR], [item.p3, item.hdr], model.id)
                XCTAssertEqual([model.screenWidth, model.screenHeight], item.screen, model.id)
                XCTAssertEqual([model.viewportWidth, model.viewportHeight], item.viewport, model.id)
                XCTAssertEqual(model.menuBarHeight, 25, model.id)
                XCTAssertEqual(model.availHeight, model.screenHeight - 25, model.id)
                // 预设留有容纳 52pt 工具栏的空间，不代表网页实测的 outer 尺寸。
                XCTAssertLessThanOrEqual(model.viewportWidth, model.availWidth, model.id)
                XCTAssertLessThanOrEqual(model.viewportHeight + 52, model.availHeight, model.id)
            }
        }
        let desktops = MacDeviceModel.presets.filter { $0.category == "台式主机" || $0.category == "iMac 24\"" }
        XCTAssertEqual(Set(desktops.map(\.id)), covered, "每台台式机 / iMac 都有显示器几何")
        XCTAssertEqual(try XCTUnwrap(MacDeviceModel.preset("mac-studio-m4-max")).screenSize, CGSize(width: 2560, height: 1440))
    }

    /// 旧 JSON 没有屏幕几何：屏幕退回视口尺寸，菜单栏 25；新字段能原样读回。
    func testDecodesModelWithoutScreenGeometry() throws {
        let json = #"{"id":"x","name":"X","chip":"Apple M1","cpuCores":8,"gpuCores":8,"viewportWidth":1440,"viewportHeight":900,"scale":2}"#
        let model = try JSONDecoder().decode(MacDeviceModel.self, from: Data(json.utf8))
        XCTAssertEqual([model.screenWidth, model.screenHeight, model.menuBarHeight], [1440, 900, 25])
        XCTAssertEqual(model.availableSize, CGSize(width: 1440, height: 875))
        XCTAssertNil(model.externalDisplay)

        let studio = try XCTUnwrap(MacDeviceModel.preset("mac-studio-m3-ultra"))
        let decoded = try JSONDecoder().decode(MacDeviceModel.self, from: JSONEncoder().encode(studio))
        XCTAssertEqual(decoded, studio)
        XCTAssertEqual(decoded.externalDisplay, "Studio Display 5K")
        XCTAssertEqual([decoded.screenWidth, decoded.screenHeight, decoded.menuBarHeight], [2560, 1440, 25])
        XCTAssertEqual(MacDeviceModel(id: "y", name: "Y", chip: "c", cpuCores: 1, gpuCores: 1, viewportWidth: 10, viewportHeight: 10, scale: 1,
                                      menuBarHeight: 40).availHeight, 0, "不会是负数")
    }

    func testDecodesModelWithoutCategory() throws {
        let json = #"{"id":"x","name":"X","chip":"Apple M1","cpuCores":8,"gpuCores":8,"viewportWidth":1440,"viewportHeight":900,"scale":2}"#
        let model = try JSONDecoder().decode(MacDeviceModel.self, from: Data(json.utf8))
        XCTAssertEqual(model.category, "")
        XCTAssertFalse(model.displayP3)
    }

    func testCodableRoundTrip() throws {
        let data = try JSONEncoder().encode(MacDeviceModel.presets)
        XCTAssertEqual(try JSONDecoder().decode([MacDeviceModel].self, from: data), MacDeviceModel.presets)
    }

    func testViewportKeepsRecommendedSizeWhenItFits() {
        let model = MacDeviceModel.macBookPro14M3Pro
        XCTAssertEqual(model.viewport(fitting: CGSize(width: 2560, height: 1400)), CGSize(width: 1512, height: 982))
    }

    func testViewportScalesDownPreservingAspectRatio() {
        let model = MacDeviceModel.macBookPro16M3Max
        let fitted = model.viewport(fitting: CGSize(width: 1920, height: 960))
        XCTAssertEqual(fitted.height, 960, accuracy: 1)
        XCTAssertLessThanOrEqual(fitted.width, 1920)
        XCTAssertEqual(fitted.width / fitted.height, 1728.0 / 1117.0, accuracy: 0.002)
    }

    func testViewportPreservesLimitingAxisAndRoundsOnlyAfterScaling() {
        let model = MacDeviceModel.macBookPro16M3Max
        XCTAssertEqual(model.viewport(fitting: CGSize(width: 1366, height: 691)), CGSize(width: 1068, height: 691))
        XCTAssertEqual(model.viewport(fitting: CGSize(width: 868, height: 691)), CGSize(width: 868, height: 561))
        XCTAssertEqual(model.viewport(fitting: CGSize(width: 1366, height: 691.5)), CGSize(width: 1069, height: 691))
        let exact = CGSize(width: 820, height: 492)
        XCTAssertEqual(MacDeviceModel.macStudioM2Ultra.viewport(fitting: exact), exact)
    }

    func testViewportUsesWidthLimitAndKeepsRecommendationWithoutSpace() {
        let model = MacDeviceModel.macBookPro16M3Max
        let halfWidth = CGSize(width: 864, height: model.availableSize.height)
        XCTAssertEqual(model.viewport(fitting: halfWidth), CGSize(width: 864, height: 558))
        XCTAssertEqual(model.viewport(fitting: .zero), model.viewportSize)
        XCTAssertEqual(model.viewport(fitting: CGSize(width: 868, height: -1)), model.viewportSize)
    }

    func testProfileStoresDeviceAndNodeBindingAndOldJSONStillDecodes() throws {
        let subscriptionID = UUID()
        let profile = Profile(
            name: "p", mode: .persistent, subscriptionID: subscriptionID,
            nodeName: "lan-20001 edge-v6 20001", deviceModel: MacDeviceModel.macBookAir13M2.id
        )
        XCTAssertNoThrow(try profile.validate())
        let data = try JSONDocumentStore<Profile>.encode([profile])
        XCTAssertEqual(try JSONDocumentStore<Profile>.decode(data), [profile])

        let old = """
        {"version":1,"records":[{"id":"\(UUID().uuidString)","name":"old","mode":"ephemeral","createdAt":0}]}
        """
        let decoded = try XCTUnwrap(JSONDocumentStore<Profile>.decode(Data(old.utf8)).first)
        XCTAssertNil(decoded.deviceModel)
        XCTAssertNil(decoded.subscriptionID)
        XCTAssertNil(decoded.nodeName)
    }

    func testProfileValidationOfDeviceAndOutbound() {
        XCTAssertThrowsError(try Profile(name: "p", mode: .ephemeral, deviceModel: "iphone-15").validate()) {
            XCTAssertEqual($0 as? ProfileValidationError, .unknownDeviceModel("iphone-15"))
        }
        XCTAssertThrowsError(try Profile(name: "p", mode: .ephemeral, proxyID: UUID(), subscriptionID: UUID(), nodeName: "n").validate()) {
            XCTAssertEqual($0 as? ProfileValidationError, .conflictingOutbound)
        }
        XCTAssertThrowsError(try Profile(name: "p", mode: .ephemeral, subscriptionID: UUID()).validate()) {
            XCTAssertEqual($0 as? ProfileValidationError, .missingNodeName)
        }
        XCTAssertThrowsError(try Profile(name: "p", mode: .ephemeral, nodeName: "n").validate()) {
            XCTAssertEqual($0 as? ProfileValidationError, .missingNodeName)
        }
    }

    func testWorkspaceResolvesBoundNodeByName() throws {
        let workspace = SafarierWorkspace(root: FileManager.default.temporaryDirectory.appendingPathComponent("ws-\(UUID().uuidString)"))
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        let node = SubscriptionNode(name: "lan-20002 edge-v6 20002", type: .socks, server: "192.0.2.6", serverPort: 20002)
        let subscription = Subscription(name: "lan", url: URL(string: "https://sub.example/s")!, nodes: [node])
        try workspace.subscriptions.insert(subscription)

        XCTAssertNil(try workspace.boundNode(for: Profile(name: "direct", mode: .ephemeral)))
        let bound = try XCTUnwrap(workspace.boundNode(for: Profile(name: "p", mode: .ephemeral, subscriptionID: subscription.id, nodeName: node.name)))
        XCTAssertEqual(bound.node, node)

        XCTAssertThrowsError(try workspace.boundNode(for: Profile(name: "p", mode: .ephemeral, subscriptionID: subscription.id, nodeName: "gone"))) {
            XCTAssertEqual($0 as? WorkspaceError, .nodeNotFound(subscription: "lan", node: "gone"))
        }
        let missing = UUID()
        XCTAssertThrowsError(try workspace.boundNode(for: Profile(name: "p", mode: .ephemeral, subscriptionID: missing, nodeName: "x"))) {
            XCTAssertEqual($0 as? WorkspaceError, .subscriptionNotFound(missing))
        }
    }
}
