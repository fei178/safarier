import Foundation
import SafarierCore
import SafarierObjCSupport

// 同一个二进制三种身份：`run ...` 进入 Runner（一个 profile 一个进程），不带子命令进入图形管理器，
// 其它子命令是命令行 Manager。
let arguments = Array(CommandLine.arguments.dropFirst())
let role = ExecutableRole.resolve(arguments)

// 启动时统一静默。仅管理器账号编辑器可按用户请求为单次读取允许系统弹窗。
guard SFRDisableLoginKeychainPrompts() == errSecSuccess else {
    let message = L10n.text("无法以非交互方式访问钥匙串。")
    FileHandle.standardError.write(Data("\(message)\n".utf8))
    exit(1)
}

// ManagerGUI presents an activation window. CLI and Runner entry points fail closed when unlicensed.
if role != .manager {
    do {
        let license = try MachineLicense()
        guard try license.isAuthorized() else {
            let requestCode = try license.deviceRequestCode()
            let message = L10n.text("起源浏览器尚未授权。请打开应用并把本机认证串发给授权管理员：%@", requestCode)
            FileHandle.standardError.write(Data("\(message)\n".utf8))
            exit(77)
        }
    } catch {
        let message = L10n.text("起源浏览器授权验证失败：%@", String(describing: error))
        FileHandle.standardError.write(Data("\(message)\n".utf8))
        exit(1)
    }
}

switch role {
case .runner:
    MainActor.assumeIsolated {
        RunnerMain.start(arguments: arguments)
    }
case .manager:
    MainActor.assumeIsolated {
        ManagerGUI.start()
    }
case .cli:
    let status = MainActor.assumeIsolated {
        ManagerCLI.run(arguments)
    }
    exit(status)
}
