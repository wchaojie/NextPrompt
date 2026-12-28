import Cocoa
import Foundation

// MARK: - Antigravity 插件离线检测与一键安装器

/// 插件安装状态枚举
enum PluginInstallStatus: Equatable {
    /// 已在 Antigravity 全局插件目录检测到完整插件
    case installed(path: String, version: String?, isSymlink: Bool)
    /// 未检测到插件或核心文件不完整
    case notInstalled(targetPath: String, bundleAvailable: Bool)

    /// 是否已安装可用
    var isInstalled: Bool {
        if case .installed = self { return true }
        return false
    }

    /// 用于 UI 签名去重的稳定标识
    var signature: String {
        switch self {
        case .installed(_, let ver, let isSym):
            return "installed:\(ver ?? ""):\(isSym ? 1 : 0)"
        case .notInstalled(_, let avail):
            return "missing:\(avail ? 1 : 0)"
        }
    }
}

/// 一键安装完成后的结果摘要
struct PluginInstallResult {
    let installedPath: String
    let version: String
    let nodeBin: String?
    let warnings: [String]
}

/// 插件安装错误定义
enum PluginInstallError: LocalizedError {
    case bundleMissing
    case symlinkProtected(String, broken: Bool)
    case copyFailed(String)

    var errorDescription: String? {
        switch self {
        case .bundleMissing:
            return L("overlay.plugin.errBundleMissing")
        case .symlinkProtected(let path, let broken):
            if broken {
                return L("overlay.plugin.errSymlinkBroken", ["path": path])
            }
            return L("overlay.plugin.errSymlinkProtected", ["path": path])
        case .copyFailed(let detail):
            return L("overlay.plugin.errCopyFailed", ["detail": detail])
        }
    }
}

/// 负责检测 Antigravity 全局插件目录并将 .app 内置离线 plugin-bundle 一键安装到 ~/.gemini/config/plugins/next-prompt
enum PluginInstaller {
    /// Antigravity 全局插件标准安装目录（~/.gemini/config/plugins/next-prompt）
    static var defaultGlobalPluginDir: URL {
        URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent(".gemini")
            .appendingPathComponent("config")
            .appendingPathComponent("plugins")
            .appendingPathComponent("next-prompt")
    }

    /// .app 内置的离线插件包目录（NextPrompt.app/Contents/Resources/plugin-bundle）
    static var embeddedBundleDir: URL? {
        guard let resURL = Bundle.main.resourceURL else { return nil }
        let candidate = resURL.appendingPathComponent("plugin-bundle")
        return isCompletePluginDir(candidate) ? candidate : nil
    }

    /// 校验给定插件目录是否包含运行所需的全部核心文件（含 MCP 入口与面板产物）
    /// - Parameter dir: 插件目录 URL
    /// - Returns: 完整可用返回 true
    private static func isCompletePluginDir(_ dir: URL) -> Bool {
        let fm = FileManager.default
        let required = [
            "plugin.json",
            "hooks.json",
            "mcp_config.json",
            "dist/panel.html",
            "src/hook.mjs",
            "src/cli.mjs",
        ]
        for rel in required {
            if !fm.fileExists(atPath: dir.appendingPathComponent(rel).path) {
                return false
            }
        }
        // 核对 mcp_config.json 中声明的 MCP 入口脚本实际存在（兼容离线包 dist/mcp-server.mjs 与开发软链 src/mcp-server.mjs）
        let mcpConfigURL = dir.appendingPathComponent("mcp_config.json")
        guard let raw = try? Data(contentsOf: mcpConfigURL),
              let json = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
              let servers = json["mcpServers"] as? [String: Any],
              let npServer = servers["next_prompt"] as? [String: Any],
              let args = npServer["args"] as? [String],
              let entryArg = args.first else {
            return false
        }
        let resolvedEntry: String
        if entryArg.hasPrefix("${PLUGIN_ROOT}/") {
            let rel = String(entryArg.dropFirst("${PLUGIN_ROOT}/".count))
            resolvedEntry = dir.appendingPathComponent(rel).path
        } else {
            resolvedEntry = entryArg
        }
        return fm.fileExists(atPath: resolvedEntry)
    }

    /// 读取 plugin.json 中的 version 字段
    /// - Parameter dir: 插件目录 URL
    /// - Returns: 版本号字符串或 nil
    private static func readManifestVersion(_ dir: URL) -> String? {
        let url = dir.appendingPathComponent("plugin.json")
        guard let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let version = obj["version"] as? String,
              !version.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        return version.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 判断目标路径本身是否为符号链接（不解引用）
    /// - Parameter url: 目标路径
    /// - Returns: 是符号链接返回 true
    private static func isSymlinkPath(_ url: URL) -> Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let type = attrs[.type] as? FileAttributeType else {
            return false
        }
        return type == .typeSymbolicLink
    }

    /// 检测本机 Antigravity 是否已安装 Next Prompt 插件
    /// - Returns: 当前安装状态
    static func inspect() -> PluginInstallStatus {
        let targetDir = defaultGlobalPluginDir
        let isSym = isSymlinkPath(targetDir)
        if isCompletePluginDir(targetDir) {
            return .installed(
                path: targetDir.path,
                version: readManifestVersion(targetDir),
                isSymlink: isSym
            )
        }
        return .notInstalled(
            targetPath: targetDir.path,
            bundleAvailable: embeddedBundleDir != nil
        )
    }

    /// 探测本机可用的稳定 Node.js 绝对路径及版本（检查是否满足 >= 22.13.0）
    /// - Parameter preferredNodeBin: 启动参数传入的默认 node 路径
    /// - Returns: 可执行路径与是否满足最低版本要求
    private static func detectNodeRuntime(preferredNodeBin: String) -> (path: String?, version: String?, meetsMinimum: Bool) {
        let home = NSHomeDirectory()
        var candidates: [String] = []
        if !preferredNodeBin.isEmpty {
            candidates.append(preferredNodeBin)
        }
        candidates.append(contentsOf: [
            "\(home)/.local/share/fnm/aliases/default/bin/node",
            "/opt/homebrew/bin/node",
            "/usr/local/bin/node",
            "/usr/bin/node",
        ])

        let fm = FileManager.default
        var foundPath: String? = nil
        for candidate in candidates where fm.isExecutableFile(atPath: candidate) {
            foundPath = candidate
            break
        }
        guard let nodePath = foundPath else {
            return (nil, nil, false)
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: nodePath)
        proc.arguments = ["-v"]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            proc.waitUntilExit()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            let raw = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let cleaned = raw.hasPrefix("v") ? String(raw.dropFirst()) : raw
            let parts = cleaned.split(separator: ".").compactMap { Int($0) }
            let ok = parts.count >= 2 && (parts[0] > 22 || (parts[0] == 22 && parts[1] >= 13))
            return (nodePath, raw.isEmpty ? nil : raw, ok)
        } catch {
            return (nodePath, nil, false)
        }
    }

    /// 检测本机是否已安装 agy CLI
    /// - Returns: 存在可用 agy 可执行文件返回 true
    private static func hasAgyCli() -> Bool {
        let home = NSHomeDirectory()
        let fm = FileManager.default
        let candidates = [
            "\(home)/.local/bin/agy",
            "/opt/homebrew/bin/agy",
            "/usr/local/bin/agy",
        ]
        if candidates.contains(where: { fm.isExecutableFile(atPath: $0) }) {
            return true
        }
        let pathEnv = ProcessInfo.processInfo.environment["PATH"] ?? ""
        for dir in pathEnv.split(separator: ":") {
            let full = "\(dir)/agy"
            if fm.isExecutableFile(atPath: full) {
                return true
            }
        }
        return false
    }

    /// 将 .app 内置的离线 plugin-bundle 原子安装到 ~/.gemini/config/plugins/next-prompt，
    /// 并自动按本机稳定 node 绝对路径更新 mcp_config.json，避免 GUI 宿主 PATH 缺失。
    /// - Parameters:
    ///   - preferredNodeBin: 优先尝试的 node 路径
    ///   - dataDir: 插件数据目录（安装时同步确保存在）
    /// - Returns: 安装结果或结构化错误
    static func installEmbeddedPlugin(preferredNodeBin: String, dataDir: URL) -> Result<PluginInstallResult, PluginInstallError> {
        guard let sourceDir = embeddedBundleDir else {
            return .failure(.bundleMissing)
        }
        let targetDir = defaultGlobalPluginDir
        if isSymlinkPath(targetDir) {
            let broken = !FileManager.default.fileExists(atPath: targetDir.path)
            return .failure(.symlinkProtected(targetDir.path, broken: broken))
        }

        let fm = FileManager.default
        let pluginsParent = targetDir.deletingLastPathComponent()
        let stagingDir = pluginsParent.appendingPathComponent(".next-prompt-install-\(ProcessInfo.processInfo.processIdentifier)-\(Int(Date().timeIntervalSince1970))")

        var warnings: [String] = []
        let nodeInfo = detectNodeRuntime(preferredNodeBin: preferredNodeBin)
        if nodeInfo.path == nil {
            warnings.append(L("overlay.plugin.warnNoNode"))
        } else if !nodeInfo.meetsMinimum {
            warnings.append(L("overlay.plugin.warnOldNode", ["ver": nodeInfo.version ?? ""]))
        }
        if !hasAgyCli() {
            warnings.append(L("overlay.plugin.warnNoAgy"))
        }

        do {
            try fm.createDirectory(at: pluginsParent, withIntermediateDirectories: true)
            if fm.fileExists(atPath: stagingDir.path) {
                try fm.removeItem(at: stagingDir)
            }
            try fm.copyItem(at: sourceDir, to: stagingDir)

            // 将 mcp_config.json 中的 command 写入探测到的稳定绝对路径，解决 GUI 宿主环境 PATH 缺失 fnm/nvm 的问题
            if let stableNode = nodeInfo.path {
                let mcpConfigURL = stagingDir.appendingPathComponent("mcp_config.json")
                if let raw = try? Data(contentsOf: mcpConfigURL),
                   var json = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
                   var servers = json["mcpServers"] as? [String: Any],
                   var npServer = servers["next_prompt"] as? [String: Any] {
                    npServer["command"] = stableNode
                    servers["next_prompt"] = npServer
                    json["mcpServers"] = servers
                    if let updated = try? JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys]) {
                        try updated.write(to: mcpConfigURL, options: .atomic)
                    }
                }
            }

            if fm.fileExists(atPath: targetDir.path) {
                _ = try fm.replaceItemAt(targetDir, withItemAt: stagingDir)
            } else {
                try fm.moveItem(at: stagingDir, to: targetDir)
            }

            try fm.createDirectory(at: dataDir, withIntermediateDirectories: true)
            let version = readManifestVersion(targetDir) ?? "0.2.0"
            return .success(PluginInstallResult(
                installedPath: targetDir.path,
                version: version,
                nodeBin: nodeInfo.path,
                warnings: warnings
            ))
        } catch {
            try? fm.removeItem(at: stagingDir)
            return .failure(.copyFailed(error.localizedDescription))
        }
    }
}
