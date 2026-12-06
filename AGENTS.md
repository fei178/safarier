# Safarier 项目开发规范

本文件适用于 Safarier 仓库。开始改代码前，沿正常入口找到同类实现和对应测试，确认现有模块职责和行为。涉及构建、发布或具体功能时，查阅 [贡献指南](CONTRIBUTING.zh-CN.md) 的相关章节。

## 模块与入口

模块依赖以 [Package.swift](Package.swift) 为准。新增逻辑放进已有职责对应的模块。

| 路径 | 职责与现有实现 |
| --- | --- |
| `Sources/SafarierCore` | 共享模型、输入规则、持久化、凭据和 Runner 启动协议。参考 `Profile`、`RecordRepository`、`JSONDocumentStore`、`RunnerLauncher`。保持此层独立于界面和 WebKit。 |
| `Sources/SafarierNetwork` | 订阅与出站解析、代理链、网络测试和辅助进程生命周期。参考 `SubscriptionParser`、`ProxyChainBuilder`、`SingboxConfigBuilder`、`SingboxProcessManager`。 |
| `Sources/SafarierWebKit` | WebView 配置、数据存储隔离和 WebKit 能力适配。参考 `WebViewConfigurationFactory`、`DataStoreManager`、`SPIPrivacyAdapter`。 |
| `Sources/SafarierObjCSupport` | Objective-C 运行时及原生引擎桥接。动态调用集中在这里，Swift 侧通过现有适配层使用。 |
| `Sources/Safarier` | `main.swift` 分派图形管理器、CLI 和 Runner。`ManagerGUI` 管理 SwiftUI 界面和编辑状态，`ManagerCLI*.swift` 承接命令，`RunnerMain` 管启动和资源生命周期，`Browser` 管运行中的窗口、会话和标签。每个 profile 的 Runner 单独运行。 |

GUI、CLI 和 Runner 共用模型、仓储和配置构建逻辑。修改共享行为时，检查受影响的入口。修改表单时，沿用 `ProfileEditorState` 的草稿流程，让未保存的输入留在编辑层。修改出站时，沿用 `Profile.outbound` 和 `setOutbound(_:)` 表达与更新互斥状态。

## 写法与改动范围

- 以同模块的相邻实现为准，沿用命名、可见性、错误类型、主线程隔离和测试风格。优先复用现有类型和入口，直接表达业务规则。注释说明这样做的原因和需要保留的约束。
- 改动集中在需求涉及的路径。避免顺手重构、格式化、增加依赖，或为了假设中的复用增加协议、包装层和配置开关。保持现有调用方、CLI 和已保存数据的兼容性，明确要求变更的行为按任务处理。
- 默认把改动留在工作区供用户审阅。创建 Git 提交和推送分别需要用户明确授权，授权提交不等于授权推送。
- 新增用户可见文案时，源码用中文键，英文条目补到 `Resources/en.lproj/Localizable.strings`。SwiftUI 支持 `LocalizedStringKey` 的位置直接用字面量，AppKit 或普通 `String` 用 `L10n.text`，格式化文案沿用现有占位符。生成的 `zh-Hans.lproj` 由构建脚本管理。

## 校验与错误处理

- 在负责接收该输入的边界校验，例如 GUI 草稿转模型、CLI 解析、旧数据解码、订阅解析和系统 API 调用。值一旦来自已校验的模型，内部代码直接使用其约束。保存、测试、启动等独立入口有同一条规则时，复用同一处实现。
- 每个新增校验、重试、兜底或兼容分支，都要有能指出的触发条件和预期结果。避免重复判空、吞掉错误后用默认值继续、以及为不受支持的输入预留路径。沿用现有错误通道，在能修复或向用户解释的边界处理失败。
- 保留真实的持久化与生命周期约束。修改存储时沿用仓储的并发控制、原子写入和旧格式兼容。修改 Runner 或代理辅助进程时，沿用现有清理路径，验证启动失败和退出时的状态。

## 项目必须保留的约束

- 浏览行为以原生 WebKit 和进程级配置为准。保持普通页面零脚本注入，保留项目已有的用户主动只读操作和诊断探针边界。
- 原生引擎调用走 `SafarierObjCSupport`，用现有机制核验可用性和运行时签名，适用时写后回读。失败按现有能力状态报告，保留公开 API 行为。
- 已配置代理的环境必须保持 Fail-Closed。代理或前置链路失效时报告失败，禁止回退到直连。凭据沿用钥匙串和现有受保护的传递、存储路径。命令行参数、日志、错误和测试数据中不得出现真实凭据。

## 验证

- 测试放在 `Tests/` 中对应的 XCTest 目标里。先用 `swift test --filter <测试类或方法>` 验证受影响路径。行为有变更时优先扩展现有测试，回归用例覆盖实际触发条件。跨模块改动或提交代码前按贡献指南运行 `swift test`。
- GUI 冒烟用 `scripts/dev.sh`，涉及环境数据的验证把 `SAFARIER_HOME` 指向临时目录。涉及实际 WebKit、原生能力或代理行为时，按贡献指南补相应的探针或界面实测。交付时报告实际运行的验证和未验证的行为。
