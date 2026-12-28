import Cocoa
import Foundation

// MARK: - 悬浮窗多语言（i18n）运行时加载器

/// macOS 悬浮窗多语言引擎：
/// - 从单一真相源 locales/<lang>.json 加载词条并缓存（同时兼容 .app/Contents/Resources/locales 与源码目录）；
/// - 默认 auto 模式遍历 macOS 系统 Locale.preferredLanguages 按语种/脚本归一，全部未命中回退 en；
/// - 支持运行期热切换语言，无需重启进程。
final class I18n {
    /// 全局共享单例
    static let shared = I18n()

    /// 受支持的 8 种界面语言代码（与后端/前端保持完全一致顺序）
    static let supportedLocales: [String] = [
        "zh-CN",
        "zh-TW",
        "en",
        "ja",
        "ko",
        "es",
        "fr",
        "de",
    ]

    /// config.json 的 language 字段允许值集合
    static let allowedLanguageSettings: [String] = ["auto"] + supportedLocales

    /// 兜底回退语言
    static let fallbackLocale: String = "en"

    /// 各语言母语原名（Endonym），用于语言下拉框防误切迷路
    static let nativeNames: [String: String] = [
        "zh-CN": "简体中文",
        "zh-TW": "繁體中文",
        "en": "English",
        "ja": "日本語",
        "ko": "한국어",
        "es": "Español",
        "fr": "Français",
        "de": "Deutsch",
    ]

    /// 当前配置值（"auto" 或 8 语种代码）
    private(set) var configuredLanguage: String = "auto"

    /// 当前实际生效的标准语种代码
    private(set) var activeLocale: String = "en"

    /// 可选外部插件根目录（供开发模式或未打包 Resources 时兜底查找 locales/）
    private var pluginRootURL: URL?

    /// 已加载的词条缓存：locale -> namespace -> key -> template
    private var catalogs: [String: [String: [String: String]]] = [:]

    /// 初始化默认按系统语言解析
    private init() {
        self.activeLocale = Self.detectSystemLocale()
    }

    /// 配置插件根目录与初始语言（启动时调用一次）
    /// - Parameters:
    ///   - pluginRoot: 插件根目录 URL
    ///   - language: config.json 中的 language 字段值（为空默认 "auto"）
    /// - Returns: 生效语种是否发生变化
    @discardableResult
    func configure(pluginRoot: URL?, language: String?) -> Bool {
        self.pluginRootURL = pluginRoot
        self.catalogs.removeAll()
        return setLanguage(language)
    }

    /// 切换配置语言并即时更新生效语种
    /// - Parameter rawLanguage: "auto" 或 8 语种代码
    /// - Returns: 配置值或生效语种是否发生变化
    @discardableResult
    func setLanguage(_ rawLanguage: String?) -> Bool {
        let normalizedSetting = Self.normalizeLanguageSetting(rawLanguage) ?? "auto"
        let nextActive: String
        if normalizedSetting == "auto" {
            nextActive = Self.detectSystemLocale()
        } else {
            nextActive = normalizedSetting
        }
        let changed = (normalizedSetting != configuredLanguage) || (nextActive != activeLocale)
        configuredLanguage = normalizedSetting
        activeLocale = nextActive
        return changed
    }

    /// 当前系统首选语言解析结果（用于 "跟随系统（xxx）" 标签展示）
    var systemLocale: String {
        Self.detectSystemLocale()
    }

    /// 当前语言是否为中日韩全角标点习惯
    var usesCjkPunctuation: Bool {
        activeLocale == "zh-CN" || activeLocale == "zh-TW" || activeLocale == "ja"
    }

    /// 返回适合 DateFormatter 使用的当前语言 Locale
    var effectiveDateLocale: Locale {
        Locale(identifier: activeLocale.replacingOccurrences(of: "-", with: "_"))
    }

    /// 将 config.json 的 language 字段规范化为 "auto" 或 8 语种代码
    /// - Parameter raw: 原始字符串
    /// - Returns: 合法配置值或 nil
    static func normalizeLanguageSetting(_ raw: String?) -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        let lower = raw.lowercased()
        if lower == "auto" {
            return "auto"
        }
        for locale in supportedLocales where locale.lowercased() == lower {
            return locale
        }
        return nil
    }

    /// 将单个系统语言标签归一为受支持的 8 语种之一；未命中返回 nil
    /// - Parameter raw: 原始 BCP 47 / POSIX / AppleLanguages 标签
    /// - Returns: 标准语种代码或 nil
    static func normalizeLocaleTag(_ raw: String?) -> String? {
        guard let raw = raw else { return nil }
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let dotRange = cleaned.range(of: ".") {
            cleaned = String(cleaned[..<dotRange.lowerBound])
        }
        if let atRange = cleaned.range(of: "@") {
            cleaned = String(cleaned[..<atRange.lowerBound])
        }
        cleaned = cleaned.replacingOccurrences(of: "_", with: "-").lowercased()
        guard !cleaned.isEmpty, cleaned != "c", cleaned != "posix", cleaned != "auto" else {
            return nil
        }
        let parts = cleaned.split(separator: "-").map(String.init)
        guard let primary = parts.first else { return nil }
        switch primary {
        case "zh":
            let rest = Set(parts.dropFirst())
            if rest.contains("hant") || rest.contains("tw") || rest.contains("hk") || rest.contains("mo") {
                return "zh-TW"
            }
            return "zh-CN"
        case "en": return "en"
        case "ja": return "ja"
        case "ko": return "ko"
        case "es": return "es"
        case "fr": return "fr"
        case "de": return "de"
        default: return nil
        }
    }

    /// 遍历 macOS 系统首选语言列表并归一匹配，全部未命中回退为 "en"
    /// - Returns: 受支持的标准语种代码
    static func detectSystemLocale() -> String {
        for tag in Locale.preferredLanguages {
            if let matched = normalizeLocaleTag(tag) {
                return matched
            }
        }
        if let matched = normalizeLocaleTag(Locale.current.identifier) {
            return matched
        }
        return fallbackLocale
    }

    /// 翻译指定键名并替换 `{param}` 占位符；当前语种缺失时自动回退 en
    /// - Parameters:
    ///   - key: 完整词条键名（形如 `overlay.settings.title` 或 `common.cancel`）
    ///   - params: 可选占位符字典
    /// - Returns: 本地化文本
    func t(_ key: String, _ params: [String: String] = [:]) -> String {
        var template = lookup(locale: activeLocale, key: key)
        if template == nil && activeLocale != Self.fallbackLocale {
            template = lookup(locale: Self.fallbackLocale, key: key)
        }
        guard var out = template else {
            return key
        }
        for (name, value) in params {
            out = out.replacingOccurrences(of: "{\(name)}", with: value)
        }
        return out
    }

    /// 返回 "跟随系统（当前解析语言母语名）" 的下拉首项文案
    /// - Returns: 自动语言项展示文本
    func formatAutoLanguageLabel() -> String {
        let sys = systemLocale
        let native = Self.nativeNames[sys] ?? sys
        return t("common.languageAutoWithLocale", ["locale": native])
    }

    /// 构造带动态快捷键后缀的本地化悬停提示（中日韩使用全角括号，其余使用半角空格括号）
    /// - Parameters:
    ///   - base: 基础提示文案
    ///   - shortcut: 快捷键文本（空或 nil 时省略）
    /// - Returns: 完整悬停文案
    func formatShortcutTooltip(_ base: String, shortcut: String?) -> String {
        guard let sc = shortcut, !sc.isEmpty else {
            return base
        }
        if usesCjkPunctuation {
            return "\(base)（\(sc)）"
        }
        return "\(base) (\(sc))"
    }

    /// 返回当前语言本地化的可选预测模型列表（与 src/config.mjs 对齐）
    /// - Returns: (模型 ID, 本地化展示标签) 数组
    func availableModelOptions() -> [(id: String, label: String)] {
        let rec = t("common.modelRecommended")
        let fast = t("common.modelFast")
        return [
            ("gemini-helium-low", "Gemini Helium (Low · \(rec))"),
            ("gemini-helium-medium", "Gemini Helium (Medium)"),
            ("gemini-helium-high", "Gemini Helium (High)"),
            ("gemini-4-hydrogen-low", "Gemini Hydrogen (Low · \(fast))"),
            ("gemini-4-carbon-low", "Gemini Carbon (Low)"),
        ]
    }

    /// 在缓存词条中按 `namespace.subKey` 查找模板
    /// - Parameters:
    ///   - locale: 目标语种
    ///   - key: 完整词条键名
    /// - Returns: 模板字符串或 nil
    private func lookup(locale: String, key: String) -> String? {
        guard let dot = key.firstIndex(of: ".") else { return nil }
        let ns = String(key[..<dot])
        let subKey = String(key[key.index(after: dot)...])
        let catalog = loadCatalog(for: locale)
        return catalog[ns]?[subKey]
    }

    /// 按需读取并缓存指定语种的 locales/<locale>.json
    /// - Parameter locale: 标准语种代码
    /// - Returns: 分命名空间的词条字典
    private func loadCatalog(for locale: String) -> [String: [String: String]] {
        if let cached = catalogs[locale] {
            return cached
        }
        let fm = FileManager.default
        var candidateURLs: [URL] = []
        if let resURL = Bundle.main.resourceURL {
            candidateURLs.append(resURL.appendingPathComponent("locales").appendingPathComponent("\(locale).json"))
            candidateURLs.append(resURL.appendingPathComponent("plugin-bundle").appendingPathComponent("locales").appendingPathComponent("\(locale).json"))
        }
        if let root = pluginRootURL {
            candidateURLs.append(root.appendingPathComponent("locales").appendingPathComponent("\(locale).json"))
        }

        for url in candidateURLs where fm.fileExists(atPath: url.path) {
            if let data = try? Data(contentsOf: url),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                var parsed: [String: [String: String]] = [:]
                for (ns, rawSection) in json {
                    if let dict = rawSection as? [String: String] {
                        parsed[ns] = dict
                    }
                }
                catalogs[locale] = parsed
                return parsed
            }
        }
        catalogs[locale] = [:]
        return [:]
    }
}

/// 简洁全局翻译辅助函数，等价于 `I18n.shared.t(key, params)`
/// - Parameters:
///   - key: 词条键名
///   - params: 可选占位符字典
/// - Returns: 本地化文本
func L(_ key: String, _ params: [String: String] = [:]) -> String {
    I18n.shared.t(key, params)
}
