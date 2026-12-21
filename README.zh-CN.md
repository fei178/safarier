<div align="center">
  <img src="docs/assets/logo.svg" width="108" height="108" alt="Safarier Icon" />
  <h1>Safarier</h1>
  <p><strong>专为 macOS 打造的原生 Safari 多环境指纹浏览器</strong></p>
  <p>基于 Apple 真 Safari 内核与 Safari 无痕隐私护盾构建 — 支持多账号独立沙盒、34 款真实 Mac 机型模拟、语言时区自动跟随代理、内置全协议订阅引擎。</p>
  <p>
    <img src="https://img.shields.io/badge/macOS-14.0%2B-1d1d1f?style=flat-square&logo=apple" alt="macOS 14.0+" />
    <img src="https://img.shields.io/badge/Apple%20Silicon%20%26%20Intel-Universal-34C759?style=flat-square" alt="Universal" />
    <img src="https://img.shields.io/badge/Engine-Native%20Safari-007AFF?style=flat-square&logo=safari" alt="Native Safari" />
    <a href="https://linux.do"><img src="https://img.shields.io/badge/Community-LINUX%20DO-F59E0B?style=flat-square" alt="LINUX DO" /></a>
  </p>
  <p>
    <a href="README.md">English</a> · <strong>简体中文</strong>
  </p>
</div>

<div align="center">
  <img src="docs/assets/hero-zh.png" width="100%" alt="Safarier 多环境管理器与浏览窗口预览" />
</div>

---

## 为什么选择 Safarier？

市面上绝大多数指纹浏览器都是基于 Chromium 魔改，靠往网页里注入脚本来伪造硬件信息，极易被风控系统识破“篡改痕迹”。

**Safarier 走的是完全不同的原生路线：**

- **100% 真 macOS Safari 内核**：直接调用苹果系统原生 `WebKit` 渲染引擎。在任何网站看来，你的网络握手、渲染管线、系统特征就是一台真实的 Mac Safari。
- **Safari 无痕级原生隐私护盾**：默认开启苹果原生的反指纹保护，对 Canvas、WebGL、Audio 采样按会话自然加噪，不注入一行篡改代码，天然融入真实 Mac 用户群。
- **多账号彻底物理隔离**：每个环境都在独立进程与专属沙盒中运行，Cookie、登录状态、本地缓存、代理通道彼此完全隔离，互不串号。

<div align="center">
  <img src="docs/assets/check-zh.png" width="460" alt="Safarier 实测风控检测结果（低风险）" />
</div>

---

## 从源码运行

在 macOS 14 或以上系统安装 Xcode 后，在项目目录运行：

```sh
scripts/dev.sh
```

如需生成 `起源浏览器.app`，请参阅[打包说明](CONTRIBUTING.zh-CN.md#打包应用)。

---

## Safarier 能为你模拟什么环境？

| 核心能力 | 实际效果与优势 |
|---|---|
| **多环境隔离与一键复制** | 支持 **持久环境**（长期保持账号登录态）与 **临时无痕环境**（关窗即焚）。支持右键或按 **`⌘D`** 一键复制环境配置，秒开新沙盒。 |
| **启动页签列表** | 每个环境可配置多个网址、调整顺序，并逐项暂停自动打开；启动时在同一窗口按顺序打开已启用项，并将首个启用项作为主页。详见[启动页签说明](docs/startup-tabs.md)。 |
| **34 款真实 Mac 机型模拟** | 内置 **MacBook Pro 16" & 14"**（Apple Silicon XDR）、**MacBook Air 15" & 13"**、**iMac 24" 4.5K**、**Mac Studio（搭配 5K Studio Display）**、**Mac mini（4K Retina）**、**Mac Pro（搭配 6K Pro Display XDR）** 真实预设，自动对齐视口比例、Retina 像素比、P3 广色域与 HDR 屏幕特性。 |
| **语言与时区自动跟随代理** | 开启「**跟随代理**」后，启动时自动识别出口地区与时区；语言默认按生效时区匹配（如美国时区使用 en-US）。仅手动配置时区也会同步语言，自定义语言优先。 |
| **真机级系统字体隔离** | 默认开启：屏蔽第三方字体，并按生效语言过滤内置及下载的中日韩专用字体；英文环境隐藏宋体、冬青黑体、苹方及其本地化别名，保留常用字体和通用字符回退。修改语言、时区或字体设置后需重启环境。 |
| **内置全协议代理引擎** | 无需额外开启代理软件。支持直接导入机场订阅链接，或直接粘贴单条/多条节点链接（全面支持 `VLESS` / `Reality`、`VMess`、`Trojan`、`Shadowsocks` / `SS2022`、`AnyTLS`、`SOCKS5`、`HTTP`）。 |
| **两跳链式代理** | 在代理编辑页为 SOCKS5 / HTTP 出口添加前置：已保存代理、订阅节点或自定义 sing-box 出站 JSON。环境选择此代理后使用完整链路，连接测试显示最终出口 IP；任一跳失败都不会退回单跳或直连。 |
| **断连阻断，零真实 IP 泄漏** | 每个环境的网页请求与 DNS 解析强制走该环境的独立代理通道；如果节点断开，页面立即停止加载，绝不静默退回本机网络。 |
| **直连绕过系统代理与 TUN** | 在出站选择「直连」时可开启「**强制使用本机网络**」，自动绑定活跃物理网卡与本地真实 DNS 出网，跳过电脑系统代理与 Clash / VPN 虚拟网卡（TUN），且完全不影响电脑上其他软件和其他环境；无可用物理网卡时直接阻断，绝不偷偷切回代理软件。CLI 支持 `--bypass-system-proxy` / `--no-bypass-system-proxy`。 |

支持 [Clash YAML 订阅及本地文件](docs/clash-upstream-proxies.md)中的 **HTTP / HTTPS、SOCKS5、Shadowsocks / SS2022、VMess、Trojan、AnyTLS、VLESS / Reality、Mieru 和 Hysteria2**（含端口跳跃）。这些节点均可直接绑定环境或用作前置；只导入节点，不应用 Clash 的 DNS、路由规则和监听配置。

添加和刷新订阅默认跟随系统网络设置；遇到 HTTP 403 时会自动直连重试一次。自动重试仅用于下载订阅。

远程订阅中的 Hysteria2 链接无法直接导入时，Safarier 会自动向同一地址请求 Clash 格式；在补齐节点并保留已有可用节点及名称后，采用更完整的结果。

订阅列表和节点选择器提供单个及批量 **HTTPS 延迟**测试，整批并发请求、逐个显示结果，单节点超时 8 秒，可随时取消。订阅页和节点选择器默认按延迟升序排列，点击「HTTPS 延迟」标题切换升序 / 降序；失败节点始终排在底部，未完成测速的节点排在成功节点之后。选择器的「测试当前列表」测试搜索匹配的全部节点；搜索为空时测试整个订阅。普通节点共用一个临时代理核心，Mieru 使用独立桥接。前置编辑页显示前置自身的延迟；保存后的代理详情「测试连接」显示完整链路的耗时和最终出口 IP。

---

## 配置链式代理

在左侧「代理」中新增或编辑最终出口，填写服务器和认证信息，然后在「前置连接」选择「已保存代理」「订阅节点」或「自定义」。已保存代理旁的「新增代理…」可以直接添加前置；自定义填写单个 sing-box 出站对象，不接受完整配置或手动 `detour`。

连接顺序为 **本机 → 前置 → 当前出口代理 → 网站**。在环境的网络设置中选择该出口代理即可，多个环境共用此链路；修改后重启环境生效。「测试连接」测试完整链路，语言和时区跟随最终出口。首版覆盖 TCP 网页访问，仅支持两跳；不能选择自身或已配置前置的代理。被链路引用的代理和订阅不能删除，前置节点失效时阻止启动。

CLI 也可配置前置（`EXIT_PROXY_ID`、`ENTRY_PROXY_ID`、`SUBSCRIPTION_ID` 替换为实际 ID）：

```sh
safarier proxy update EXIT_PROXY_ID --upstream-proxy ENTRY_PROXY_ID
safarier proxy update EXIT_PROXY_ID --upstream-sub SUBSCRIPTION_ID --upstream-node "节点名"
safarier proxy update EXIT_PROXY_ID --upstream-json-file /path/to/outbound.json
safarier proxy update EXIT_PROXY_ID --upstream-proxy none
```

账号密码以普通文本保存在环境资料中；2FA 密钥和代理密码以普通文本保存在独立的 `credentials.json`（文件权限 `0600`）中。查看本地已保存值不弹钥匙串授权框。旧钥匙串中允许非交互读取的值会自动迁移；被 macOS 阻止的旧值无法静默恢复，需要重新填写。留空不会覆盖已保存的代理密码。

自定义 JSON 可能包含凭据，保存在权限为 `0600` 的代理配置文件中，分享前请移除认证信息。

保存任何前置连接后，代理文件使用版本 2，旧版 Safarier 会拒绝读取，避免把链路误当单跳。需要回退旧版时，先在新版中移除所有代理的前置连接并保存。早期开发版已保存的链路需要在新版中重新保存一次，才能获得此保护。

---

## 深度还原真 Safari 浏览体验

<div align="center">
  <img src="docs/assets/browser-zh.png" width="100%" alt="Safarier 原生 Safari 浏览体验与右键菜单" />
</div>

Safarier 完整还原了你在 Mac 上最顺手的 Safari 操作习惯：

- **统一工具栏与智能地址栏**：左侧显示当前环境标识，居中地址栏支持安全锁展示、加载进度条，右键支持一键「**粘贴并前往 / 粘贴并搜索**」。
- **账号与密码**：在当前环境的「账号平台」保存账号和密码后，打开匹配的 HTTPS 登录页，浏览器会自动填充识别到的空登录框；同站多个账号会弹出选择框。请填写实际登录域名（不带 `www.` 的配置也匹配其 `www.` 站点）。识别到匹配的 2FA 验证页时，会在浏览器内显示当前验证码供复制，不会自动提交。支持 Base32 密钥和六位、30 秒的 SHA1 TOTP 配置链接。在地址栏旁的钥匙面板也可以查看验证码、保存或更新密码。未识别的表单或不支持自动填充的系统上，可选中输入框按 `⇧⌘L`。密码保存在本机独立凭据文件，浏览器不采集网页中输入的密码，不自动提交。
- **扩展管理**（运行需要 macOS 15.4+）：在管理器侧边栏选择「扩展管理」，拖入或选择含 `manifest.json` 的 ZIP、扩展目录或 `.appex` 包。ZIP 可带外层目录，每包一个扩展。安装包只保存在本机，默认关闭。开启后适用于所有现有及新建环境，扩展可在获准的网站运行脚本，数据仍按环境隔离。旧版按环境开启的扩展需要重新确认。点「更新」选择同一扩展的新版本，核对权限后确认。更新成功后立即卸载并删除旧包，不留备份。已运行的环境重启后加载新版。已启用的扩展图标在所有网页上显示，点击图标即可打开扩展弹窗。工具栏的拼图保留完整列表和加载状态。
- **完整 Safari 右键菜单**：支持在新标签页、后台标签页或新窗口打开链接/图片/视频；选中文字点击「**用 Google 搜索**」会直接在**当前环境的代理与新标签页**中打开，绝不跳出到系统默认浏览器。
- **多窗口与多标签丝滑切换**：支持 macOS 原生标签栏、标签拖拽合并、标签概览网格，以及按 **`⌘\`` / `⌘·`**（兼容中英文输入法）在多个窗口与不同环境之间一键切换。

### 常用快捷键速查

| 功能 | 快捷键 | 功能 | 快捷键 |
|---|---|---|---|
| **新建标签页 / 新建窗口** | `⌘T` / `⌘N` | **循环切换窗口（支持中文输入法）** | `⌘\`` / `⌘·` |
| **恢复刚关闭的标签页** | `⇧⌘T` | **切换到第 1–8 个 / 最后一个标签** | `⌘1`–`⌘8` / `⌘9` |
| **关闭标签页 / 关闭其他标签页** | `⌘W` / `⌥⌘W` | **下一个 / 上一个标签页** | `⇧⌘]` / `⇧⌘[` |
| **聚焦地址栏** | `⌘L` | **显示所有标签页概览** | `⇧⌘\` |
| **重新载入 / 忽略缓存刷新** | `⌘R` / `⌥⌘R` | **缩放页面 / 仅缩放文字** | `⌘+` `⌘-` / `⌥⌘+` `⌥⌘-` |
| **页内查找 / 用所选内容查找** | `⌘F` / `⌘E` | **网页检查器 / 显示页面源代码** | `⌥⌘I` / `⌥⌘U` |
| **存储页面为 / 打印与导出 PDF** | `⌘S` / `⌘P` | **查看下载项 / 打开环境管理器** | `⌥⌘L` / `⌥⌘0` |

---

## 参与贡献与开发手册

有关代码结构、运行时能力核验、代理断线处理，以及如何用 `swift test` 和 `safarier probe` 验证改动，请参阅[开发手册](CONTRIBUTING.zh-CN.md)。

---

## 开源声明与友链

Safarier 基于 Swift 与 Apple 原生 WebKit 构建。应用内附带未修改的 [SagerNet/sing-box](https://sing-box.sagernet.org/)（GPL-3.0-or-later）Universal 辅助程序用于多协议节点路由，完整许可证位于应用包内 `Contents/Resources/ThirdParty/sing-box/`。

- 社区与友链：[LINUX DO](https://linux.do)


Mieru 由官方未修改的辅助程序提供，随应用包含 Apple Silicon 和 Intel 版本；GPL 许可证和源码位置见 `Contents/Resources/ThirdParty/mieru/`。构建应用前运行 `scripts/build-mieru.sh` 准备并校验该程序。
