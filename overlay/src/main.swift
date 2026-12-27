import Cocoa
import Foundation

// MARK: - 命令行参数解析与程序入口

/// 按常见稳定安装位置探测默认 Node 可执行路径，避免硬编码单机用户名目录
/// - Returns: 可用的 Node 绝对路径（兜底返回 /usr/local/bin/node）
func resolveDefaultNodeBin() -> String {
    let home = NSHomeDirectory()
    let candidates = [
        "\(home)/.local/share/fnm/aliases/default/bin/node",
        "/opt/homebrew/bin/node",
        "/usr/local/bin/node",
        "/usr/bin/node",
    ]
    for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
        return path
    }
    return "/usr/local/bin/node"
}

/// 判断给定路径是否指向 agy CLI 独立的 plugin_data 目录
/// - Parameter rawPath: 待检查路径
/// - Returns: 命中 antigravity-cli/plugin_data 时返回 true
func isCliScopedPluginDataDir(_ rawPath: String) -> Bool {
    let normalized = rawPath.replacingOccurrences(of: "\\", with: "/").lowercased()
    return normalized.contains("/.gemini/antigravity-cli/plugin_data")
        || normalized.contains("/antigravity-cli/plugin_data/")
}

/// 解析悬浮窗启动参数（--data-dir、--plugin-root、--node-bin）
/// - Parameter args: 进程参数数组
/// - Returns: 解析后的目录与 Node 路径
func parseLaunchOptions(_ args: [String]) -> (dataDir: URL, pluginRoot: URL, nodeBin: String) {
    let defaultSharedDataDir = NSHomeDirectory() + "/.gemini/antigravity/plugin_data/next-prompt"
    let envPluginData = ProcessInfo.processInfo.environment["PLUGIN_DATA"]
    let safeEnvPluginData = envPluginData.flatMap { isCliScopedPluginDataDir($0) ? nil : $0 }
    var dataDirStr = ProcessInfo.processInfo.environment["NEXT_PROMPT_DATA"]
        ?? ProcessInfo.processInfo.environment["AGY_NEXT_PROMPT_DATA"]
        ?? safeEnvPluginData
        ?? defaultSharedDataDir
    var pluginRootStr = ProcessInfo.processInfo.environment["PLUGIN_ROOT"]
        ?? (NSHomeDirectory() + "/.gemini/config/plugins/next-prompt")
    var nodeBin = resolveDefaultNodeBin()

    var i = 1
    while i < args.count {
        let arg = args[i]
        if arg.hasPrefix("--data-dir=") {
            dataDirStr = String(arg.dropFirst("--data-dir=".count))
        } else if arg == "--data-dir", i + 1 < args.count {
            dataDirStr = args[i + 1]
            i += 1
        } else if arg.hasPrefix("--plugin-root=") {
            pluginRootStr = String(arg.dropFirst("--plugin-root=".count))
        } else if arg == "--plugin-root", i + 1 < args.count {
            pluginRootStr = args[i + 1]
            i += 1
        } else if arg.hasPrefix("--node-bin=") {
            nodeBin = String(arg.dropFirst("--node-bin=".count))
        } else if arg == "--node-bin", i + 1 < args.count {
            nodeBin = args[i + 1]
            i += 1
        }
        i += 1
    }

    return (
        URL(fileURLWithPath: (dataDirStr as NSString).expandingTildeInPath),
        URL(fileURLWithPath: (pluginRootStr as NSString).expandingTildeInPath),
        nodeBin
    )
}

let launchOptions = parseLaunchOptions(CommandLine.arguments)
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let controller = OverlayController(
    dataDir: launchOptions.dataDir,
    pluginRoot: launchOptions.pluginRoot,
    nodeBin: launchOptions.nodeBin
)
app.delegate = controller
app.run()
