# 参与贡献 Safarier

[English](CONTRIBUTING.md) · **简体中文**

感谢参与。Safarier 是基于真 macOS Safari 内核的多环境浏览器，每个改动都必须保证它和 Safari 无法区分。写代码前请先读完下面三条原则。

## 1. 核心设计原则

### 真 Safari 原生一致性：零 JS 注入

所有环境特征都来自系统 WebKit 和进程级设置，不用脚本伪造：

| 特征 | Safarier 的做法 |
|---|---|
| UA、Safari 专有接口 | `applicationNameForUserAgent`、WebKit 偏好设置 |
| 语言 | 进程级 `-AppleLanguages`（跟随代理时 Runner 会带新参数重启自己） |
| 时区 | 原生引擎桥接层的时区配置 + `TZ` |
| P3 / HDR 屏幕、devicePixelRatio | 原生引擎桥接层的屏幕能力与像素比配置 |
| 字体隔离 | 原生引擎桥接层的字体允许集合与 Safari 兼容字体策略 |
| Canvas / WebGL / Audio 加噪 | Safari 高级指纹保护 |

- 不要加 `WKUserScript`，也不要用任何方式改动网页的 DOM、原型链或 `navigator` 的值。
- 只有用户主动操作时（用 Google 搜索所选文字、存储为），才允许在独立脚本环境（`WKContentWorld.defaultClient`）里只读取值，网页看不到。
- `safarier probe` 在自己的空白页里运行一段只读的测量脚本，它是诊断工具，不参与正常浏览。

### 原生引擎桥接层：运行时方法签名与能力核验

需要运行时查找的能力统一经原生引擎桥接层（Native Engine Bridge / `SafarierObjCSupport`）实现，并满足三条：

1. **先做运行时方法签名与能力核验**：在目标 macOS / WebKit 版本上检查方法可用性、类型编码和调用约定。通过运行时签名检查记录验证结果，并附在 PR 里。
2. **只经 `SafarierObjCSupport` 调用**：它先检查 `respondsToSelector:` 和类型编码，在 `@try` 里调用，失败时返回状态而不是崩溃。写入之后要回读校验。
3. **安全降级**：不认识的 macOS / WebKit 版本必须报 `unavailable` 或 `degraded`，并保持公开 API 的行为。`fontlist` 这类和版本强相关的能力，维护一份已验证 WebKit 版本的白名单。

### 代理严格 Fail-Closed 与凭据安全

- 每个环境走自己的 `sing-box` 进程（订阅节点），或 `WKWebsiteDataStore.proxyConfigurations`（独立 SOCKS5 / HTTP CONNECT 代理）。代理断了页面就加载失败，**绝不退回直连**。
- 配置前置的独立代理也经环境自己的 `sing-box`：最终出口的 `detour` 指向前置，默认路由只指向最终出口，不生成直连或故障切换出站。前置只支持一跳，引用缺失时必须报错。保存、测试和启动都需要校验完整链路；禁止直接把带前置的 `ProxySettings` 交给 WebKit。
- 账号密码以明文保存在环境资料；2FA 密钥和代理密码单独写入 workspace 的 `credentials.json`（目录 `0700`、文件 `0600`），查看本地值时不弹钥匙串授权框。旧钥匙串项只在系统允许非交互读取时自动迁移；被系统拦住的旧项不会弹窗，无法静默恢复，需重新录入。辅助进程拿凭据只经标准输入（curl 的 `-K -`，管道设 `F_SETNOSIGPIPE`）或权限 `0600` 的配置文件，绝不出现在命令行参数、日志或错误信息里。
- 测试和文档只用 `example.com` / `.invalid` 域名和 RFC 5737 / 3849 的示例地址，不用真实节点。

## 2. 代码结构导览

| 模块 | 负责什么 |
|---|---|
| `SafarierCore` | 数据模型与存储：`Profile`、`ProxySettings`、`Subscription`、`MacDeviceModel` 机型库、SPI 开关、Runner 启动参数、环境锁、凭据文件和授权钥匙串适配。只依赖 Foundation。 |
| `SafarierNetwork` | 订阅解析（SS / SS2022、VLESS / Reality、VMess、Trojan、AnyTLS、SOCKS），`sing-box` 配置生成与进程管理，跟随代理的 GeoIP（`ProxyGeoResolver`）。 |
| `SafarierWebKit` | 组装 `WKWebViewConfiguration`：数据存储、代理、公开的隐私设置、`SPIPrivacyAdapter`、机型与屏幕模拟、字体白名单规划。 |
| `SafarierObjCSupport` | 原生引擎桥接层：负责selector 与类型检查、`@try`、方法替换、C API 桥接。 |
| `Safarier` | 应用本体。`ManagerGUI`（SwiftUI 管理器）、`ManagerCLI`（`safarier profile/proxy/sub/...`）、`Browser`（Safari 式窗口、标签、菜单、右键菜单）、`RunnerMain`（每个环境一个 Runner 进程）、`ProbeController`。 |

同一个二进制，不带参数是管理器，带子命令是命令行，`run --profile <ID>` 是 Runner。每个环境运行在独立进程里。

运行时数据在 `~/Library/Application Support/Safarier/`。测试时可以用 `SAFARIER_HOME` 换到临时目录：

| 路径 | 内容 |
|---|---|
| `profiles.json`、`proxies.json`、`subscriptions.json` | 元数据；自定义出站和订阅节点可能包含凭据，其中 `profiles.json` 与 `proxies.json` 使用 `0600` 权限。 |
| `credentials.json` | 2FA 密钥、独立代理密码（普通 JSON，文件权限 `0600`） |
| `subscriptions-inline/<ID>.txt` | 直接粘贴当作订阅的节点链接（权限 `0600`） |
| `logs/<PROFILE_ID>.log` | Runner 日志：`[capability]`、`[spi]`、`[geo]`、`[load-error]` 等行 |
| `locks/`、`sing-box/` | 每个环境的锁文件，以及运行中 `sing-box` 的配置和 pid |

常见改动该改哪里：

- **新增机型**：`MacDeviceModel.presets` 和 `MacDeviceModelTests`（视口按点、像素比、P3 / HDR、EDR 余量）。
- **新协议或新链接格式**：`SubscriptionParser` 和 `SingboxConfigBuilder`，加解析测试，并在 `testGeneratedConfigsPassSingboxCheck` 里加一例。
- **新的 WebKit 能力**：加一个 `SPIFeatures` 开关，在 `SPIPrivacyAdapter` 里加一个分支并报告 `CapabilityState`，用注入的桥写测试（参考 `FontAllowlistAdapterTests`）。

### 界面文案与英文

界面同时提供简体中文和英文。源码里的中文字面量就是本地化的键，英文放在 `Resources/en.lproj/Localizable.strings`，加翻译不用改视图：

- 接受 `LocalizedStringKey` 的 SwiftUI 初始化器（`Text`、`Button`、`Label`、`Section`、`Toggle`、`Picker`、`.help`）会自动查表，普通字面量不要包。
- 会变成 `String` 的地方（返回值、`NSMenuItem` / `NSButton` / `NSAlert` 文案、窗口标题、带插值的文案）统一走 `L10n.text("中文", 参数…)`。带插值的键写成 `%@` / `%lld` / `%lf`，不要写 `\(…)`。
- `Resources/zh-Hans.lproj` 由 `scripts/make-zh-strings.swift` 在构建时从英文表生成（开发区域是 zh-Hans），不要提交到仓库。
- 新增用户可见文案时补上英文条目。`LocalizationCoverageTests` 会检查缺键、占位符不一致，以及生成的中文表是否漂移。
- 管理器自带界面语言开关（App 菜单 → **语言** → 跟随系统 / English / 简体中文）：二级菜单按实际安装的 `.lproj` 生成，新增语言会自动出现。选择存进 `UserDefaults`，再带 `-AppleLanguages` 重新启动自己，因为 macOS 只在进程启动时解析 Bundle 本地化。浏览窗口仍按各自环境的语言设置显示。

## 3. 本地构建与验证流程

需要 macOS 14 及以上和较新的 Xcode（Swift 5.10+）。只有重新编译自带的 `sing-box` 才需要 Go。

### 启动开发界面

```sh
scripts/dev.sh
```

修改源码后退出开发进程并重新运行。此入口显式传入当前 macOS SDK 的路径与版本，并在启动前校验产物；最低系统版本仍为 macOS 14。部分 SwiftBuild 版本会把 SDK 版本误写成最低系统版本，直接 `swift run Safarier` 因此可能显示旧系统外观，即使源码已更新。在 macOS 26+ 上使用 Xcode 26+ 的 SDK 构建才能采用 Liquid Glass。开发入口也支持 `SAFARIER_HOME` 隔离数据和传入 CLI 子命令。

### 单元测试

```sh
swift test
```

全部测试必须通过，编译不能有警告。部分测试会用真实的 WebKit，部分会对生成的配置跑 `sing-box check`（找不到 `sing-box` 时自动跳过）。

### 无头探针

```sh
swift run Safarier profile list                 # 或 /Applications/起源浏览器.app/Contents/MacOS/Safarier
swift run Safarier probe <PROFILE_ID> [--url https://example.com] [--spi afp,tz,safari,fontlist]
```

探针会为这个环境启动一个真的 Runner，载入页面后输出一份 JSON：

- `capabilities.<能力>.state`：`advancedPrivacyProtections`、`proxy`、`timeZone`、`languages`、`fontAllowlist`、`displayCapabilities`、`deviceModel` 等每一项的状态：
  - `active`：已生效，并已验证（或回读一致）；
  - `degraded`：调用失败或回读不一致，保持公开行为；
  - `unverified`：已设置，但没法回读；
  - `unavailable`：这台机器的 macOS / WebKit 没有这个接口；
  - `notRequested`：这个环境没开。
- `observed.main` / `observed.worker`：网页在主线程和 Worker 里实际读到的值（语言、时区、屏幕、`devicePixelRatio`、媒体查询、Canvas 哈希等）。进程级设置在两边必须一致。
- `outbound`、`process`、`environment`、`spi.diagnostics`：实际走的出站、进程的语言和时区、macOS / WebKit 版本，以及每一步原生引擎桥接的能力记录。
- 退出码：`0` 成功，`2` 超时，`3` 页面载入失败（例如用 `--url` 时代理断开，Fail-Closed），`4` 测量脚本执行失败。

改动涉及环境模拟、隐私或代理行为的 PR，请附上相关的探针输出。

### 机型检查与真机参照

`swift run Safarier device check [MODEL]` 只测内置诊断页，不打开已有环境。`native.evidence` 记录原生安装与回读，`window` 是未显示的普通窗口布局，`offscreen` 是测量页所在的无边框窗口。`checks` 对照页面读数，`privacy` 分列开关、接口可读性和保护效果。`levels` 按项目给出最高证据等级；`matchingSample` 只说明参照条件匹配，不是整机认证。隐私收敛、未读回、缺少样本均不会自动升级。

检查显示仿真时，先省略 `MODEL` 测宿主，再指定机型。`observed.dpr` 是页面报告的像素比，`cssDpr` 是实际命中的 CSS 分辨率规则，`srcsetDpr` 是 WebKit 从内嵌透明图片中选出的倍率。三项分别与目标比较，缺失的读数不从另一项推算。

`p3` 和 `hdr` 是网页媒体查询结果。`pictureP3` 和 `pictureHDR` 则读取 `<picture>` 实际选中的图片来源，分别检查色域和动态范围。只有明确选中 sRGB 或 SDR 来源才记为 `false`；未选中或未加载成功记为 `null`，对应检查为 `unverified`。这些结果只验证本机 WebKit 的查询与选图行为，不代表宿主屏幕具有相应的物理显示能力，也不代替目标真机 Safari 的测量。

默认没有真机样本。先在目标 Mac 上运行 `swift run Safarier device check MODEL`，核对 `environment.hostDisplay` 与 `target` 的显示器、逻辑尺寸、可用区域、DPR 和色域。`hostDisplay` 取自主屏幕，采样时 Safari 窗口也要在这块屏幕上。外接显示器即使逻辑尺寸相同，实际缩放也可能不同。不要把 `observed`（起源页面读数）复制为 Safari 样本。

在目标 Mac 上启动 Safari，用下面的命令（macOS 自带的 zsh）核对当前用户运行中的 Safari 主程序和实际映射的 WebKit。只读取程序和框架版本，不读取标签页。若没有唯一的进程或框架路径，或命令报错，保留未核验状态，不要用暂存目录的版本补填。

```zsh
(
  set -e
  pid=$(pgrep -u "$(id -u)" -x Safari)
  [[ $pid == <-> ]] || exit 1
  safari=$(ps -p "$pid" -o comm=)
  [[ $safari == */Safari.app/Contents/MacOS/Safari ]] || exit 1
  kit=$(/usr/sbin/lsof -nP -a -p "$pid" -d txt -Fn | grep -E '^n/.*/WebKit\.framework/Versions/[^/]+/WebKit$' | cut -c2- | sort -u)
  [[ -n $kit && $kit != *$'\n'* ]] || exit 1
  version=$(plutil -extract CFBundleShortVersionString raw -o - "${safari%/MacOS/Safari}/Info.plist")
  build=$(plutil -extract CFBundleVersion raw -o - "${kit%/WebKit}/Resources/Info.plist")
  printf 'safariVersion: %s\nwebKitBuild: %s\n' "$version" "$build"
)
```

对照 `environment.loadedWebKit` 以及系统版本和构建。如果不一致，样本不能认证当前构建。条件匹配时，在 Safari 中手动打开 [本地测量页](scripts/safari-display.html)，保持页面缩放 100%。当前 `device check` 使用临时环境，参照应使用无痕窗口，核对高级隐私保护与工具栏状态，将视口调整至 `window.viewport` 后重新点击测量。不要改写测量值来凑齐条件。将 JSON 数组复制到本地文件，逐条人工核对：

- `model` 用 `device list` 的 ID；`display` 为 `builtIn` 或对应的外接显示器名称。按实际缩放填写 `logicalSize` 和 `workspace`（系统屏幕与可用区域的 `[宽, 高]`，单位为点），不要从可能受保护的页面值或预设反推。
- `macOS` 用三段版本号，`macOSBuild` 用系统构建号。填写 Safari 实际版本 `safariVersion`，核实运行中 Safari 加载的 WebKit 框架构建后填写 `webKitBuild` 和 `webKitEvidence: "safariProcess"`。不能用 UA、安装版本或暂存框架推算。没有证据就不收录。
- `mode` 为普通 `persistent` 或无痕 `ephemeral`，`advancedPrivacy`、`fullScreen`、`toolbarVisible` 按实际状态填写布尔值。EDR 仅在原生实测后补录，否则保留 `null`。不记录设备序列号、账号、网页历史或图形音频样本。
- 保留页面测量值，仅在核对完成后把 `reviewed` 改为 `true`。用 `SAFARIER_DEVICE_CALIBRATION=/本地路径/样本.json swift run Safarier device check MODEL` 只读比对。系统、加载引擎、显示或窗口隐私条件不符时查看 `targetSafari.reason`，同条件下单项实测的差异见 `safariChecks`。

### 打包应用

日常打包直接覆盖 `dist/起源浏览器.app`，不创建按构建号命名的子目录，也不清空 `dist` 中的其他文件。

```sh
scripts/build-singbox.sh                        # 交叉编译 darwin/arm64 + amd64 的 sing-box（需要 Go）
scripts/build-mieru.sh                          # 下载并校验官方 Mieru 两个 macOS 架构
SINGBOX_DIR=out/sing-box scripts/build-app.sh   # dist/起源浏览器.app
```

`SAFARIER_ARCH` 可选 `universal`（默认）、`arm64` 或 `x86_64`。`SAFARIER_VERSION` 覆盖版本号。星球图标来自 [Microsoft Fluent Emoji](https://github.com/microsoft/fluentui-emoji/tree/main/assets/Ringed%20planet/Color)（MIT），构建时从本地 SVG 生成。应用是 ad-hoc 签名，可以用 `codesign --verify --deep --strict dist/起源浏览器.app` 和 `lipo -archs` 检查。

## 4. 提交 Issue 与 PR 指南

**Issue**：报告问题时，写明 macOS 版本、芯片、出站方式、模拟机型和语言时区设置。敏感信息一律脱敏：不贴订阅链接、节点链接、密码和真实 IP。

**Pull Request**：

1. 一个 PR 只解决一个问题，改了的行为都要加或更新测试。
2. 核验运行时方法签名、安全降级和代理 Fail-Closed 行为。检查页面脚本注入，以及参数和日志中的密钥泄露。
3. 贴上 `swift test` 的最后几行。涉及环境模拟或代理的改动，再附探针输出或界面实测记录。
4. 照周围代码的风格写：注释用平实的话说明为什么这样做。界面文案在源码里保持中文（它就是本地化的键），另在 `Resources/en.lproj/Localizable.strings` 里补英文，见[界面文案与英文](#界面文案与英文)。
5. 原生引擎桥接层的改动，先开 Issue 附上运行时方法签名与能力核验结果，再写代码。

自带的 `sing-box` 是未修改的上游代码，许可证为 GPL-3.0-or-later。`scripts/build-singbox.sh` 会把确切的源码 commit 和编译参数写进 `SOURCE`，随应用放在 `Contents/Resources/ThirdParty/sing-box/`。如果改了编译方式，请同步更新这份说明。

Mieru 节点由官方 `mieru run` 前台进程提供 SOCKS5 入口，配置文件权限为 0600。Mieru 前置使用独立辅助进程，出口仍经 sing-box 的 `detour`；启动失败、退出、取消测试和孤儿回收都必须清理两者。`SAFARIER_MIERU` 可指定本地辅助程序，真实生命周期测试在找到它时运行。订阅缓存包含节点凭据，写入时也必须使用 0600 权限。
