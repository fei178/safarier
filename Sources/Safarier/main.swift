import Foundation
import SafarierCore

// 同一个二进制三种身份：`run ...` 进入 Runner（一个 profile 一个进程），不带子命令进入图形管理器，
// 其它子命令是命令行 Manager。
let arguments = Array(CommandLine.arguments.dropFirst())
let role = ExecutableRole.resolve(arguments)

// ManagerGUI presents an activation window. CLI and Runner entry points fail closed when unlicensed.
if role != .manager {
    do {
        let license = try MachineLicense()
        guard try license.isAuthorized() else {
            let requestCode = try license.deviceRequestCode()
            FileHandle.standardError.write(Data("Safarier 尚未授权。请打开应用并把本机认证串发给授权管理员：\(requestCode)\n".utf8))
            exit(77)
        }
    } catch {
        FileHandle.standardError.write(Data("Safarier 授权验证失败：\(error)\n".utf8))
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
