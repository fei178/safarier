import Foundation
import CoreGraphics

/// Mac 机型预设。芯片和核心数是所选配置的参考规格，不会改写 WebKit 报告的硬件信息。
/// 显示器参数和推荐视口是模拟目标，不是对宿主硬件或网页读数的测量。
public struct MacDeviceModel: Codable, Equatable, Identifiable, Sendable {
    /// 存进 `Profile.deviceModel` 的标识。
    public let id: String
    public let name: String
    public let chip: String
    public let cpuCores: Int
    public let gpuCores: Int
    /// 推荐的内容视口（点），尚未按目标工作区、宿主屏幕和窗口装饰缩小。
    public let viewportWidth: Int
    public let viewportHeight: Int
    /// 台式主机预设假定搭配的外接显示器。内建屏和未指定显示器的旧数据为 nil。
    public let externalDisplay: String?
    /// 目标显示器的逻辑分辨率（点，「看起来像」的尺寸），不是面板物理像素。
    public let screenWidth: Int
    public let screenHeight: Int
    /// 工作区假设程序坞隐藏，只扣菜单栏（点）：刘海屏 37，其它 25。
    public let menuBarHeight: Int
    /// 目标像素比，不用于推算面板的原生分辨率。
    public let scale: Int
    /// 目标显示器的色域和动态范围。
    public let displayP3: Bool
    public let displayHDR: Bool
    /// EDR 余量预设：最大值和假定亮度下的当前值；SDR 两者都为 1。
    public let maxEDRHeadroom: Double
    public let currentEDRHeadroom: Double
    /// 界面分组（MacBook Pro 16"、MacBook Air、iMac、台式主机……），只用于展示。
    public let category: String

    public init(
        id: String, name: String, chip: String, cpuCores: Int, gpuCores: Int,
        viewportWidth: Int, viewportHeight: Int, scale: Int,
        displayP3: Bool = false, displayHDR: Bool = false, maxEDRHeadroom: Double = 1, currentEDRHeadroom: Double = 1,
        category: String = "",
        screenWidth: Int? = nil, screenHeight: Int? = nil, menuBarHeight: Int = 25, externalDisplay: String? = nil
    ) {
        self.id = id
        self.name = name
        self.chip = chip
        self.cpuCores = cpuCores
        self.gpuCores = gpuCores
        self.viewportWidth = viewportWidth
        self.viewportHeight = viewportHeight
        self.externalDisplay = externalDisplay
        self.screenWidth = screenWidth ?? viewportWidth
        self.screenHeight = screenHeight ?? viewportHeight
        self.menuBarHeight = menuBarHeight
        self.scale = scale
        self.displayP3 = displayP3
        self.displayHDR = displayHDR
        self.maxEDRHeadroom = maxEDRHeadroom
        self.currentEDRHeadroom = currentEDRHeadroom
        self.category = category
    }

    /// 旧版 JSON（没有 category、屏幕几何）也能解码：屏幕退回视口尺寸，菜单栏 25。
    private enum CodingKeys: String, CodingKey {
        case id, name, chip, cpuCores, gpuCores, viewportWidth, viewportHeight, scale
        case displayP3, displayHDR, maxEDRHeadroom, currentEDRHeadroom, category
        case screenWidth, screenHeight, menuBarHeight, externalDisplay
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try c.decode(String.self, forKey: .id), name: try c.decode(String.self, forKey: .name),
            chip: try c.decode(String.self, forKey: .chip), cpuCores: try c.decode(Int.self, forKey: .cpuCores),
            gpuCores: try c.decode(Int.self, forKey: .gpuCores), viewportWidth: try c.decode(Int.self, forKey: .viewportWidth),
            viewportHeight: try c.decode(Int.self, forKey: .viewportHeight), scale: try c.decode(Int.self, forKey: .scale),
            displayP3: try c.decodeIfPresent(Bool.self, forKey: .displayP3) ?? false,
            displayHDR: try c.decodeIfPresent(Bool.self, forKey: .displayHDR) ?? false,
            maxEDRHeadroom: try c.decodeIfPresent(Double.self, forKey: .maxEDRHeadroom) ?? 1,
            currentEDRHeadroom: try c.decodeIfPresent(Double.self, forKey: .currentEDRHeadroom) ?? 1,
            category: try c.decodeIfPresent(String.self, forKey: .category) ?? "",
            screenWidth: try c.decodeIfPresent(Int.self, forKey: .screenWidth),
            screenHeight: try c.decodeIfPresent(Int.self, forKey: .screenHeight),
            menuBarHeight: try c.decodeIfPresent(Int.self, forKey: .menuBarHeight) ?? 25,
            externalDisplay: try c.decodeIfPresent(String.self, forKey: .externalDisplay)
        )
    }

    // MARK: - 机型库
    //
    // 内建屏：MacBook Pro 为 XDR（P3 + HDR），MacBook Air、iMac 为 P3 + SDR。
    // 台式主机的色域、HDR 和几何取决于所搭配的显示器，不是主机规格。
    // 笔记本用整个逻辑屏幕作为推荐视口，iMac 和台式主机则预留桌面空间。

    static let mbp16 = "MacBook Pro 16\"", mbp14 = "MacBook Pro 14\"", air = "MacBook Air", imac = "iMac 24\"", desktop = "台式主机"

    private static func pro16(_ id: String, _ chip: String, _ cpu: Int, _ gpu: Int) -> MacDeviceModel {
        MacDeviceModel(id: id, name: "MacBook Pro 16\" (\(chip))", chip: "Apple \(chip)", cpuCores: cpu, gpuCores: gpu,
                       viewportWidth: 1728, viewportHeight: 1117, scale: 2, displayP3: true, displayHDR: true,
                       maxEDRHeadroom: 16, currentEDRHeadroom: 2, category: mbp16, menuBarHeight: 37)
    }
    private static func pro14(_ id: String, _ chip: String, _ cpu: Int, _ gpu: Int) -> MacDeviceModel {
        MacDeviceModel(id: id, name: "MacBook Pro 14\" (\(chip))", chip: "Apple \(chip)", cpuCores: cpu, gpuCores: gpu,
                       viewportWidth: 1512, viewportHeight: 982, scale: 2, displayP3: true, displayHDR: true,
                       maxEDRHeadroom: 16, currentEDRHeadroom: 2, category: mbp14, menuBarHeight: 37)
    }
    /// M1 款 MacBook Air 没有刘海，菜单栏 25；M2 起是刘海屏，菜单栏 37。
    private static func macBookAir(_ id: String, _ size: String, _ chip: String, _ cpu: Int, _ gpu: Int, _ width: Int, _ height: Int, notch: Bool = true) -> MacDeviceModel {
        MacDeviceModel(id: id, name: "MacBook Air \(size)\" (\(chip))", chip: "Apple \(chip)", cpuCores: cpu, gpuCores: gpu,
                       viewportWidth: width, viewportHeight: height, scale: 2, displayP3: true, category: air,
                       menuBarHeight: notch ? 37 : 25)
    }
    /// iMac 24" 4.5K Retina：屏幕 2240×1260，推荐视口 1600×900。
    private static func iMac(_ id: String, _ chip: String, _ cpu: Int, _ gpu: Int) -> MacDeviceModel {
        MacDeviceModel(id: id, name: "iMac 24\" (\(chip))", chip: "Apple \(chip)", cpuCores: cpu, gpuCores: gpu,
                       viewportWidth: 1600, viewportHeight: 900, scale: 2, displayP3: true, category: imac,
                       screenWidth: 2240, screenHeight: 1260)
    }

    public static let macBookPro16M3Max = pro16("macbook-pro-16-m3-max", "M3 Max", 16, 40)
    public static let macBookPro14M3Pro = pro14("macbook-pro-14-m3-pro", "M3 Pro", 12, 18)
    /// Mac Studio 搭配 Studio Display（5K Retina：屏幕 2560×1440，P3，SDR），推荐视口 1600×960。
    private static func studio(_ id: String, _ chip: String, _ cpu: Int, _ gpu: Int) -> MacDeviceModel {
        MacDeviceModel(id: id, name: "Mac Studio (\(chip) · Studio Display)", chip: "Apple \(chip)", cpuCores: cpu, gpuCores: gpu,
                       viewportWidth: 1600, viewportHeight: 960, scale: 2, displayP3: true, category: desktop,
                       screenWidth: 2560, screenHeight: 1440, externalDisplay: "Studio Display 5K")
    }

    public static let macStudioM2Ultra = studio("mac-studio-m2-ultra", "M2 Ultra", 24, 76)
    public static let macBookAir13M2 = macBookAir("macbook-air-13-m2", "13", "M2", 8, 10, 1470, 956)

    /// 不含"跟随系统"：那是 `Profile.deviceModel == nil`。按界面分组排好序，每组里新机型在前。
    public static let presets: [MacDeviceModel] = [
        pro16("macbook-pro-16-m5-max", "M5 Max", 16, 40),
        pro16("macbook-pro-16-m5-pro", "M5 Pro", 14, 20),
        pro16("macbook-pro-16-m4-max", "M4 Max", 16, 40),
        pro16("macbook-pro-16-m4-pro", "M4 Pro", 14, 20),
        macBookPro16M3Max,
        pro16("macbook-pro-16-m2-max", "M2 Max", 12, 38),
        pro16("macbook-pro-16-m1-pro", "M1 Pro", 10, 16),
        pro14("macbook-pro-14-m5-max", "M5 Max", 14, 32),
        pro14("macbook-pro-14-m5-pro", "M5 Pro", 12, 16),
        pro14("macbook-pro-14-m5", "M5", 10, 10),
        pro14("macbook-pro-14-m4-max", "M4 Max", 14, 32),
        pro14("macbook-pro-14-m4-pro", "M4 Pro", 12, 16),
        pro14("macbook-pro-14-m4", "M4", 10, 10),
        macBookPro14M3Pro,
        pro14("macbook-pro-14-m2-pro", "M2 Pro", 10, 16),
        pro14("macbook-pro-14-m1-pro", "M1 Pro", 8, 14),
        macBookAir("macbook-air-15-m4", "15", "M4", 10, 10, 1710, 1107),
        macBookAir("macbook-air-15-m3", "15", "M3", 8, 10, 1710, 1107),
        macBookAir("macbook-air-15-m2", "15", "M2", 8, 10, 1710, 1107),
        macBookAir("macbook-air-13-m4", "13", "M4", 10, 10, 1470, 956),
        macBookAir("macbook-air-13-m3", "13", "M3", 8, 10, 1470, 956),
        macBookAir13M2,
        macBookAir("macbook-air-13-m1", "13", "M1", 8, 7, 1440, 900, notch: false),
        iMac("imac-24-m4", "M4", 10, 10),
        iMac("imac-24-m3", "M3", 8, 10),
        iMac("imac-24-m1", "M1", 8, 8),
        studio("mac-studio-m4-max", "M4 Max", 16, 40),
        studio("mac-studio-m3-ultra", "M3 Ultra", 28, 60),
        macStudioM2Ultra,
        studio("mac-studio-m2-max", "M2 Max", 12, 30),
        MacDeviceModel(id: "mac-mini-m4-pro", name: "Mac mini (M4 Pro · 4K Retina)", chip: "Apple M4 Pro",
                       cpuCores: 12, gpuCores: 16, viewportWidth: 1440, viewportHeight: 820, scale: 2, displayP3: true, category: desktop,
                       screenWidth: 1920, screenHeight: 1080, externalDisplay: "4K Retina"),
        MacDeviceModel(id: "mac-mini-m4", name: "Mac mini (M4 · 4K Retina)", chip: "Apple M4",
                       cpuCores: 10, gpuCores: 10, viewportWidth: 1440, viewportHeight: 820, scale: 2, displayP3: true, category: desktop,
                       screenWidth: 1920, screenHeight: 1080, externalDisplay: "4K Retina"),
        MacDeviceModel(id: "mac-mini-m2", name: "Mac mini (M2 · 4K SDR)", chip: "Apple M2",
                       cpuCores: 8, gpuCores: 10, viewportWidth: 1440, viewportHeight: 810, scale: 2, category: desktop,
                       screenWidth: 1920, screenHeight: 1080, externalDisplay: "4K SDR"),
        MacDeviceModel(id: "mac-pro-m2-ultra", name: "Mac Pro (M2 Ultra · Pro Display XDR)", chip: "Apple M2 Ultra",
                       cpuCores: 24, gpuCores: 76, viewportWidth: 1680, viewportHeight: 1000, scale: 2, displayP3: true, displayHDR: true,
                       maxEDRHeadroom: 16, currentEDRHeadroom: 2, category: desktop,
                       screenWidth: 3008, screenHeight: 1692, externalDisplay: "Pro Display XDR 6K"),
    ]

    /// 界面分组的顺序。
    public static let categories: [String] = [mbp16, mbp14, air, imac, desktop]

    public static func preset(_ id: String) -> MacDeviceModel? {
        presets.first { $0.id == id }
    }

    /// Pick one stable preset for a newly created profile.
    public static func randomPreset() -> MacDeviceModel {
        presets.randomElement()!
    }

    /// 按已知 WebKit 规则和宿主核数估算 navigator.hardwareConcurrency，不是网页实测。
    public static func webVisibleCPUCores(hostCores: Int = ProcessInfo.processInfo.processorCount) -> Int {
        hostCores < 8 ? 4 : 8
    }

    /// WebKit 常见的 WebGL 渲染器名称，不代表所选机型的 GPU 已被模拟。
    public static let webVisibleGPU = "Apple GPU"

    package var displayName: String { externalDisplay ?? "builtIn" }
    public var viewportSize: CGSize { CGSize(width: viewportWidth, height: viewportHeight) }
    public var screenSize: CGSize { CGSize(width: screenWidth, height: screenHeight) }
    public var availWidth: Int { screenWidth }
    public var availHeight: Int { max(0, screenHeight - menuBarHeight) }
    /// 目标工作区（点），已扣菜单栏，未扣窗口装饰。
    public var availableSize: CGSize { CGSize(width: availWidth, height: availHeight) }
    /// 推荐视口按目标像素比换算的像素尺寸。
    public var pixelWidth: Int { viewportWidth * scale }
    public var pixelHeight: Int { viewportHeight * scale }

    /// 机型库的联合约束。只检查内置预设，不改变旧档案的解码规则。
    var hasConsistentDisplay: Bool {
        guard viewportWidth > 0, viewportHeight > 0, viewportWidth <= screenWidth, viewportHeight <= screenHeight,
              menuBarHeight >= 0, availHeight > 0, scale > 0,
              (category == Self.desktop) == (externalDisplay?.isEmpty == false) else { return false }
        if displayHDR {
            return displayP3 && maxEDRHeadroom.isFinite && maxEDRHeadroom > 1
                && currentEDRHeadroom >= 1 && currentEDRHeadroom <= maxEDRHeadroom
        }
        return maxEDRHeadroom == 1 && currentEDRHeadroom == 1
    }

    /// 在 `available`（屏幕可用区域减去窗口自己的工具栏）里放得下的最大视口：
    /// 放得下就用推荐尺寸，放不下就按原纵横比等比缩小。
    public func viewport(fitting available: CGSize) -> CGSize {
        let size = viewportSize
        guard available.width > 0, available.height > 0,
              available.width < size.width || available.height < size.height else { return size }
        // 限制轴直接取可用尺寸，避免除后再乘的舍入误差让整点少一格。
        if available.width * size.height <= available.height * size.width {
            return CGSize(width: available.width.rounded(.down), height: (available.width * size.height / size.width).rounded(.down))
        }
        return CGSize(width: (available.height * size.width / size.height).rounded(.down), height: available.height.rounded(.down))
    }
}

/// 独立于档案和机型规格。显示缩放与工作区从系统设置核对，不能用可能已被隐私保护收敛的网页读数代替。
package struct SafariDisplaySample: Decodable, Sendable {
    package let source: String
    package let reviewed: Bool
    package let model: String
    package let display: String
    package let logicalSize: [Int]
    package let workspace: [Int]
    package let macOS: String
    package let macOSBuild: String
    package let safariVersion: String
    package let webKitBuild: String
    package let webKitEvidence: String
    package let mode: ProfileMode?
    package let advancedPrivacy: Bool?
    package let fullScreen: Bool?
    package let toolbarVisible: Bool?
    package let viewport: [Int]

    package let screen: [Int]?
    package let available: [Int]?
    package let outer: [Int]?
    package let dpr: Double?
    package let colorDepth: Int?
    package let pixelDepth: Int?
    package let p3: Bool?
    package let hdr: Bool?
    // EDR 不是 CSS dynamic-range 的读数，需要另附原生实测。
    package let maxEDR: Double?
    package let currentEDR: Double?

    package var isReviewedReference: Bool {
        reviewed && source == "targetSafari" && webKitEvidence == "safariProcess"
            && !safariVersion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}
