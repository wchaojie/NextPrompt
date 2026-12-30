import Cocoa
import Foundation

// MARK: - Chromium Pickle 与 Lexical 富文本剪贴板编解码器

/// 重建后的完整原生富文本剪贴板载荷（对齐 Antigravity / Chromium 原生复制的 5 种 Pasteboard 类型）
struct RichPasteboardPayload {
    /// Chromium Pickle 编码的 `org.chromium.web-custom-data`（含 `application/x-lexical-editor`）
    let webCustomData: Data
    /// 标准 `<meta charset='utf-8'>` HTML（含完整 `data-lexical-beautiful-mention` 胶囊 span，供 Lexical importDOM 无损兜底）
    let htmlString: String
    /// 展开后的可读纯文本（供不支持富文本的外部编辑器降级粘贴）
    let plainText: String
    /// 原始捕获的 `org.chromium.source-url`（保持同源标识）
    let sourceUrlData: Data?
    /// 原始捕获的 `org.chromium.internal.source-rfh-token`（保持同渲染帧标识）
    let rfhTokenData: Data?
}

/// 从 Antigravity（Electron / Lexical）输入框捕获的富文本快照，用于在提示词优化期间冻结并无损还原 Skill / @文件 等胶囊节点
struct LexicalRichSnapshot: Equatable {
    /// Lexical 编辑器命名空间（Antigravity 默认为 "Input"）
    let namespace: String
    /// 原始剪贴板节点树是否使用顶层 paragraph 包裹（重建时保持一致）
    let usesParagraphWrapper: Bool
    /// 原始 paragraph 模板 JSON 数据（不含 children，用于多段落结构无损还原）
    let paragraphTemplateData: Data?
    /// `org.chromium.web-custom-data` 中除 `application/x-lexical-editor` 外的其他键值对
    let otherCustomPairs: [CustomPair]
    /// 原始剪贴板中的 `org.chromium.source-url` 数据
    let sourceUrlData: Data?
    /// 原始剪贴板中的 `org.chromium.internal.source-rfh-token` 数据
    let rfhTokenData: Data?
    /// 占位符按原始出现顺序排列的列表（如 ["[[CHIP_1]]", "[[CHIP_2]]"]）
    let placeholderOrder: [String]
    /// 每个占位符对应的原始 Lexical 节点 JSON 二进制数据（零修改原样回填）
    let placeholderToNodeData: [String: Data]
    /// 每个占位符对应的原始 HTML 胶囊 `<span>` 字符串（供重建 `public.html` 原样拼回）
    let placeholderToHtmlSpan: [String: String]
    /// 每个占位符对应的 Antigravity 原生纯文本芯片标记（如 `[reviewer-cross](slashCommand;reviewer-cross)`，供粘贴对齐不重复）
    let placeholderToNativePlainToken: [String: String]
    /// 每个占位符对应的人类可读展示标签（如 "/grill-me"、"@index.html"）
    let placeholderToDisplayLabel: [String: String]
    /// 含占位符的草稿文本（供后端模型润色与守恒校验）
    let tokenizedDraft: String

    /// Chromium web-custom-data 中的单个键值条目
    struct CustomPair: Equatable {
        let mimeType: String
        let value: String
    }

    /// 去除全部芯片占位符与空白后，是否仍包含可由模型润色的自然语言文字
    var hasEditableText: Bool {
        var stripped = tokenizedDraft
        for placeholder in placeholderOrder {
            stripped = stripped.replacingOccurrences(of: placeholder, with: "")
        }
        return !stripped.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// 供界面展示与纯文本复制使用的展开版原文（将 `[[CHIP_N]]` 渲染为可读标签）
    var readableOriginal: String {
        expandDisplayText(tokenizedDraft)
    }

    /// 将含占位符的文本转换为用户可读文本（如将 `[[CHIP_1]]` 替换为 `/grill-me`）
    /// - Parameter textWithTokens: 包含 `[[CHIP_N]]` 占位符的文本
    /// - Returns: 替换后的可读展示文本
    func expandDisplayText(_ textWithTokens: String) -> String {
        var output = textWithTokens
        for placeholder in placeholderOrder {
            if let label = placeholderToDisplayLabel[placeholder] {
                output = output.replacingOccurrences(of: placeholder, with: label)
            }
        }
        return output
    }

    /// 将含占位符的文本展开为 Antigravity 粘贴所需的原生纯文本标记（如 `[reviewer-cross](slashCommand;reviewer-cross)`）
    /// - Parameter textWithTokens: 包含 `[[CHIP_N]]` 占位符的文本
    /// - Returns: 与 Antigravity 原生 `public.utf8-plain-text` 对齐的文本
    func expandNativePlainText(_ textWithTokens: String) -> String {
        var output = textWithTokens
        for placeholder in placeholderOrder {
            let replacement = placeholderToNativePlainToken[placeholder] ?? placeholderToDisplayLabel[placeholder] ?? ""
            output = output.replacingOccurrences(of: placeholder, with: replacement)
        }
        return output
    }

    /// 序列化占位符与可读标签映射表为 JSON 字符串，供 `cli.mjs optimize --chips-json` 透传给模型作为只读语义提示
    /// - Returns: JSON 字符串；无映射时返回 nil
    func chipsJsonString() -> String? {
        guard !placeholderToDisplayLabel.isEmpty,
              let data = try? JSONSerialization.data(withJSONObject: placeholderToDisplayLabel, options: [.sortedKeys]),
              let str = String(data: data, encoding: .utf8) else {
            return nil
        }
        return str
    }

    /// 按优化后的占位符文本重建原生 Lexical 富文本剪贴板载荷（同步生成 `org.chromium.web-custom-data`、`public.html` 与纯文本）
    /// - Parameter textWithTokens: 经模型优化且保留全部 `[[CHIP_N]]` 占位符的文本
    /// - Returns: 完整的 `RichPasteboardPayload`；若占位符不守恒或反序列化失败返回 nil（禁止覆盖）
    func buildPasteboardPayload(fromOptimizedText textWithTokens: String) -> RichPasteboardPayload? {
        guard let regex = try? NSRegularExpression(pattern: "\\[\\[CHIP_\\d+\\]\\]") else {
            return nil
        }
        let nsText = textWithTokens as NSString
        let matches = regex.matches(in: textWithTokens, range: NSRange(location: 0, length: nsText.length))

        // 强校验：输出中的占位符频次必须与快照 100% 一致，防止丢失或重复芯片
        var seenCounts: [String: Int] = [:]
        for match in matches {
            let tok = nsText.substring(with: match.range)
            guard placeholderToNodeData[tok] != nil else {
                return nil
            }
            seenCounts[tok, default: 0] += 1
        }
        guard seenCounts.count == placeholderOrder.count else {
            return nil
        }
        for tok in placeholderOrder where seenCounts[tok] != 1 {
            return nil
        }

        // 将整段文本切分为有序片段（纯文本片段 / 富文本芯片片段）
        enum Segment {
            case text(String)
            case chip(String)
        }
        var segments: [Segment] = []
        var cursor = 0
        for match in matches {
            if match.range.location > cursor {
                let piece = nsText.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
                if !piece.isEmpty {
                    segments.append(.text(piece))
                }
            }
            let tok = nsText.substring(with: match.range)
            segments.append(.chip(tok))
            cursor = match.range.location + match.range.length
        }
        if cursor < nsText.length {
            let tail = nsText.substring(with: NSRange(location: cursor, length: nsText.length - cursor))
            if !tail.isEmpty {
                segments.append(.text(tail))
            }
        }

        /// 创建标准 Lexical text 节点字典
        /// - Parameter value: 节点文本内容
        /// - Returns: 标准 Lexical serialized text 节点
        func makeTextNode(_ value: String) -> [String: Any] {
            return [
                "detail": 0,
                "format": 0,
                "mode": "normal",
                "style": "",
                "text": value,
                "type": "text",
                "version": 1,
            ]
        }

        /// 反序列化指定占位符对应的原始芯片 JSON 节点（零修改保留全部元数据）
        /// - Parameter placeholder: 芯片占位符
        /// - Returns: 原始 JSON 字典，失败返回 nil
        func decodeOriginalChipNode(_ placeholder: String) -> [String: Any]? {
            guard let nodeData = placeholderToNodeData[placeholder],
                  let obj = try? JSONSerialization.jsonObject(with: nodeData) as? [String: Any] else {
                return nil
            }
            return obj
        }

        var topNodes: [[String: Any]] = []
        if usesParagraphWrapper {
            let baseParagraph: [String: Any] = {
                if let tplData = paragraphTemplateData,
                   let tpl = try? JSONSerialization.jsonObject(with: tplData) as? [String: Any] {
                    return tpl
                }
                return [
                    "direction": "ltr",
                    "format": "",
                    "indent": 0,
                    "type": "paragraph",
                    "version": 1,
                    "textFormat": 0,
                    "textStyle": "",
                ]
            }()
            var currentChildren: [[String: Any]] = []

            /// 将当前累积的行内子节点封装为一个 paragraph 节点并重置缓冲
            func flushParagraph() {
                var para = baseParagraph
                para["children"] = currentChildren
                topNodes.append(para)
                currentChildren = []
            }

            for seg in segments {
                switch seg {
                case .chip(let tok):
                    guard let chipObj = decodeOriginalChipNode(tok) else { return nil }
                    currentChildren.append(chipObj)
                case .text(let str):
                    let normalized = str.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
                    let parts = normalized.components(separatedBy: "\n")
                    for (idx, part) in parts.enumerated() {
                        if idx > 0 {
                            flushParagraph()
                        }
                        if !part.isEmpty {
                            currentChildren.append(makeTextNode(part))
                        }
                    }
                }
            }
            flushParagraph()
        } else {
            for seg in segments {
                switch seg {
                case .chip(let tok):
                    guard let chipObj = decodeOriginalChipNode(tok) else { return nil }
                    topNodes.append(chipObj)
                case .text(let str):
                    let normalized = str.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
                    let parts = normalized.components(separatedBy: "\n")
                    for (idx, part) in parts.enumerated() {
                        if idx > 0 {
                            topNodes.append(["type": "linebreak", "version": 1])
                        }
                        if !part.isEmpty {
                            topNodes.append(makeTextNode(part))
                        }
                    }
                }
            }
        }

        let lexicalPayload: [String: Any] = [
            "namespace": namespace,
            "nodes": topNodes,
        ]
        guard let lexicalJsonData = try? JSONSerialization.data(withJSONObject: lexicalPayload, options: [.withoutEscapingSlashes]),
              let lexicalJsonString = String(data: lexicalJsonData, encoding: .utf8) else {
            return nil
        }

        var pairs = otherCustomPairs
        pairs.append(CustomPair(mimeType: RichTextCodec.lexicalMimeType, value: lexicalJsonString))
        let pickleData = RichTextCodec.encodeChromiumWebCustomData(pairs)

        // 同步重建标准 `public.html`（复用原生捕获的胶囊 <span>，确保 Lexical importDOM 也能 100% 还原胶囊）
        var htmlParts: [String] = ["<meta charset='utf-8'>"]
        if usesParagraphWrapper {
            var currentParaHtml: [String] = []
            /// 将当前段落 HTML 片段包裹为 `<p>` 并推入总列表
            func flushHtmlParagraph() {
                let inner = currentParaHtml.isEmpty ? "<br>" : currentParaHtml.joined()
                htmlParts.append("<p>\(inner)</p>")
                currentParaHtml = []
            }
            for seg in segments {
                switch seg {
                case .chip(let tok):
                    if let span = placeholderToHtmlSpan[tok] {
                        currentParaHtml.append(span)
                    } else if let obj = decodeOriginalChipNode(tok) {
                        currentParaHtml.append(RichTextCodec.buildFallbackHtmlSpan(from: obj, displayLabel: placeholderToDisplayLabel[tok] ?? "[chip]"))
                    }
                case .text(let str):
                    let normalized = str.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
                    let parts = normalized.components(separatedBy: "\n")
                    for (idx, part) in parts.enumerated() {
                        if idx > 0 {
                            flushHtmlParagraph()
                        }
                        if !part.isEmpty {
                            currentParaHtml.append("<span style=\"white-space: pre-wrap;\">\(RichTextCodec.escapeHtml(part))</span>")
                        }
                    }
                }
            }
            flushHtmlParagraph()
        } else {
            for seg in segments {
                switch seg {
                case .chip(let tok):
                    if let span = placeholderToHtmlSpan[tok] {
                        htmlParts.append(span)
                    } else if let obj = decodeOriginalChipNode(tok) {
                        htmlParts.append(RichTextCodec.buildFallbackHtmlSpan(from: obj, displayLabel: placeholderToDisplayLabel[tok] ?? "[chip]"))
                    }
                case .text(let str):
                    let normalized = str.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
                    let parts = normalized.components(separatedBy: "\n")
                    for (idx, part) in parts.enumerated() {
                        if idx > 0 {
                            htmlParts.append("<br>")
                        }
                        if !part.isEmpty {
                            htmlParts.append("<span style=\"white-space: pre-wrap;\">\(RichTextCodec.escapeHtml(part))</span>")
                        }
                    }
                }
            }
        }

        return RichPasteboardPayload(
            webCustomData: pickleData,
            htmlString: htmlParts.joined(),
            plainText: expandNativePlainText(textWithTokens),
            sourceUrlData: sourceUrlData,
            rfhTokenData: rfhTokenData
        )
    }
}

/// Chromium Pickle (`org.chromium.web-custom-data`) 与 Lexical 富文本节点树的无损编解码工具集
enum RichTextCodec {
    /// Chromium 自定义剪贴板数据的 NSPasteboard 类型标识
    static let chromiumWebCustomDataType = NSPasteboard.PasteboardType("org.chromium.web-custom-data")
    /// Chromium 来源 URL 剪贴板类型标识
    static let chromiumSourceUrlType = NSPasteboard.PasteboardType("org.chromium.source-url")
    /// Chromium 渲染帧令牌剪贴板类型标识
    static let chromiumRfhTokenType = NSPasteboard.PasteboardType("org.chromium.internal.source-rfh-token")
    /// Lexical 编辑器序列化节点树的 MIME 类型标识
    static let lexicalMimeType = "application/x-lexical-editor"

    /// 解码 Chromium `base::Pickle` 格式的 `org.chromium.web-custom-data` 二进制数据
    /// - Parameter data: 剪贴板原始字节流
    /// - Returns: 有序 `(mimeType, value)` 数组；格式不合法时返回 nil
    static func decodeChromiumWebCustomData(_ data: Data) -> [LexicalRichSnapshot.CustomPair]? {
        let bytes = [UInt8](data)
        var offset = 0

        /// 从当前偏移读取一个小端 UInt32
        func readUInt32() -> UInt32? {
            guard offset + 4 <= bytes.count else { return nil }
            let val = UInt32(bytes[offset])
                | (UInt32(bytes[offset + 1]) << 8)
                | (UInt32(bytes[offset + 2]) << 16)
                | (UInt32(bytes[offset + 3]) << 24)
            offset += 4
            return val
        }

        /// 按 Chromium Pickle 规范读取一个带 4 字节对齐的 UTF-16LE 字符串
        func readString16() -> String? {
            guard let charLen = readUInt32() else { return nil }
            let byteLen = Int(charLen) * 2
            guard byteLen >= 0, offset + byteLen <= bytes.count else { return nil }
            let slice = Data(bytes[offset..<(offset + byteLen)])
            offset += byteLen
            let pad = (4 - (byteLen % 4)) % 4
            guard offset + pad <= bytes.count else { return nil }
            offset += pad
            return String(data: slice, encoding: .utf16LittleEndian)
        }

        guard let payloadSize = readUInt32(),
              Int(payloadSize) <= bytes.count - 4,
              let count = readUInt32(),
              count <= 64 else {
            return nil
        }

        var pairs: [LexicalRichSnapshot.CustomPair] = []
        pairs.reserveCapacity(Int(count))
        for _ in 0..<count {
            guard let mime = readString16(), let val = readString16() else {
                return nil
            }
            pairs.append(LexicalRichSnapshot.CustomPair(mimeType: mime, value: val))
        }
        return pairs
    }

    /// 将 `(mimeType, value)` 数组编码为标准 Chromium `base::Pickle` 二进制格式
    /// - Parameter pairs: 待写入的自定义键值对列表
    /// - Returns: 可直接写入 `org.chromium.web-custom-data` 的字节流
    static func encodeChromiumWebCustomData(_ pairs: [LexicalRichSnapshot.CustomPair]) -> Data {
        var payload = Data()

        /// 向缓冲追加一个小端 UInt32
        func appendUInt32(_ value: UInt32, to buf: inout Data) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { buf.append(contentsOf: $0) }
        }

        /// 按 Chromium Pickle 规范写入 UTF-16LE 长度、字节内容与 4 字节零填充对齐
        func appendString16(_ str: String, to buf: inout Data) {
            let utf16Units = Array(str.utf16)
            appendUInt32(UInt32(utf16Units.count), to: &buf)
            for unit in utf16Units {
                var le = unit.littleEndian
                withUnsafeBytes(of: &le) { buf.append(contentsOf: $0) }
            }
            let byteLen = utf16Units.count * 2
            let pad = (4 - (byteLen % 4)) % 4
            if pad > 0 {
                buf.append(contentsOf: repeatElement(UInt8(0), count: pad))
            }
        }

        appendUInt32(UInt32(pairs.count), to: &payload)
        for pair in pairs {
            appendString16(pair.mimeType, to: &payload)
            appendString16(pair.value, to: &payload)
        }

        var result = Data(capacity: 4 + payload.count)
        appendUInt32(UInt32(payload.count), to: &result)
        result.append(payload)
        return result
    }

    /// 从系统剪贴板解析 Lexical 富文本节点快照；仅当至少存在 1 个富文本芯片节点时返回有效快照
    /// - Parameter pasteboard: 目标剪贴板实例
    /// - Returns: 含芯片占位符映射的 `LexicalRichSnapshot`；纯文本或非 Lexical 数据返回 nil
    static func extractLexicalSnapshot(from pasteboard: NSPasteboard) -> LexicalRichSnapshot? {
        guard let customData = pasteboard.data(forType: chromiumWebCustomDataType),
              let pairs = decodeChromiumWebCustomData(customData) else {
            return nil
        }
        var lexicalJsonRaw: String? = nil
        var otherPairs: [LexicalRichSnapshot.CustomPair] = []
        for pair in pairs {
            if pair.mimeType == lexicalMimeType {
                lexicalJsonRaw = pair.value
            } else {
                otherPairs.append(pair)
            }
        }
        guard let jsonStr = lexicalJsonRaw,
              let jsonData = jsonStr.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
              let nodes = root["nodes"] as? [[String: Any]],
              !nodes.isEmpty else {
            return nil
        }

        let namespace = (root["namespace"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Input"
        let usesParagraphWrapper = nodes.allSatisfy { ($0["type"] as? String) == "paragraph" }
        var paragraphTemplateData: Data? = nil
        if usesParagraphWrapper, var firstPara = nodes.first {
            firstPara.removeValue(forKey: "children")
            paragraphTemplateData = try? JSONSerialization.data(withJSONObject: firstPara, options: [])
        }

        var placeholderOrder: [String] = []
        var placeholderToNodeData: [String: Data] = [:]
        var placeholderToHtmlSpan: [String: String] = [:]
        var placeholderToNativePlainToken: [String: String] = [:]
        var placeholderToDisplayLabel: [String: String] = [:]
        var outputParts: [String] = []

        // 同步从剪贴板原始 `public.html` 按序提取所有 `<span data-lexical-beautiful-mention="true" ...>...</span>` 胶囊源码与内部原生文本
        let rawHtml = pasteboard.string(forType: .html) ?? ""
        let extractedHtmlSpans = extractMentionHtmlSpans(from: rawHtml)
        let sourceUrlData = pasteboard.data(forType: chromiumSourceUrlType)
        let rfhTokenData = pasteboard.data(forType: chromiumRfhTokenType)

        /// 将单个行内节点转为文本片段或冻结为 `[[CHIP_N]]` 占位符
        /// - Parameter node: Lexical 行内节点字典
        func consumeInlineNode(_ node: [String: Any]) {
            let nodeType = (node["type"] as? String ?? "").lowercased()
            if nodeType == "text" {
                let text = (node["text"] as? String) ?? ""
                if !text.isEmpty {
                    outputParts.append(text)
                }
                return
            }
            if nodeType == "linebreak" {
                outputParts.append("\n")
                return
            }
            // 其余节点（如 contextScopeItemMention 等富文本芯片）一律原样冻结保存
            guard let rawData = try? JSONSerialization.data(withJSONObject: node, options: [.withoutEscapingSlashes]) else {
                return
            }
            let chipIndex = placeholderOrder.count
            let token = "[[CHIP_\(chipIndex + 1)]]"
            let displayLabel = inferDisplayLabel(from: node)
            placeholderOrder.append(token)
            placeholderToNodeData[token] = rawData
            placeholderToDisplayLabel[token] = displayLabel
            if chipIndex < extractedHtmlSpans.count {
                let spanEntry = extractedHtmlSpans[chipIndex]
                placeholderToHtmlSpan[token] = spanEntry.outerHtml
                placeholderToNativePlainToken[token] = spanEntry.innerText.isEmpty
                    ? inferNativePlainToken(from: node, fallbackLabel: displayLabel)
                    : spanEntry.innerText
            } else {
                let nativeTok = inferNativePlainToken(from: node, fallbackLabel: displayLabel)
                placeholderToNativePlainToken[token] = nativeTok
                placeholderToHtmlSpan[token] = buildFallbackHtmlSpan(from: node, displayLabel: nativeTok)
            }
            outputParts.append(token)
        }

        if usesParagraphWrapper {
            for (pIdx, para) in nodes.enumerated() {
                if pIdx > 0 {
                    outputParts.append("\n")
                }
                if let children = para["children"] as? [[String: Any]] {
                    for child in children {
                        consumeInlineNode(child)
                    }
                }
            }
        } else {
            for node in nodes {
                let nodeType = (node["type"] as? String ?? "").lowercased()
                if nodeType == "paragraph", let children = node["children"] as? [[String: Any]] {
                    if !outputParts.isEmpty && !(outputParts.last?.hasSuffix("\n") ?? false) {
                        outputParts.append("\n")
                    }
                    for child in children {
                        consumeInlineNode(child)
                    }
                } else {
                    consumeInlineNode(node)
                }
            }
        }

        // 未发现任何富文本芯片节点时返回 nil，交由常规纯文本路径处理
        guard !placeholderOrder.isEmpty else {
            return nil
        }

        let tokenizedDraft = outputParts.joined()
        return LexicalRichSnapshot(
            namespace: namespace,
            usesParagraphWrapper: usesParagraphWrapper,
            paragraphTemplateData: paragraphTemplateData,
            otherCustomPairs: otherPairs,
            sourceUrlData: sourceUrlData,
            rfhTokenData: rfhTokenData,
            placeholderOrder: placeholderOrder,
            placeholderToNodeData: placeholderToNodeData,
            placeholderToHtmlSpan: placeholderToHtmlSpan,
            placeholderToNativePlainToken: placeholderToNativePlainToken,
            placeholderToDisplayLabel: placeholderToDisplayLabel,
            tokenizedDraft: tokenizedDraft
        )
    }

    /// 对文本进行标准 HTML 实体转义（供重建 `public.html` 文本与属性值使用）
    /// - Parameter raw: 原始字符串
    /// - Returns: 转义后的安全 HTML 字符串
    static func escapeHtml(_ raw: String) -> String {
        return raw
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    /// 将 HTML 胶囊内部文本中的常见实体反转义回原始纯文本标记
    /// - Parameter raw: HTML 转义后的文本
    /// - Returns: 反转义后的文本
    private static func unescapeHtml(_ raw: String) -> String {
        return raw
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&amp;", with: "&")
    }

    /// 从 Antigravity 原生剪贴板 `public.html` 中按出现顺序提取全部 `data-lexical-beautiful-mention` 胶囊源码与内部原生纯文本标记
    /// - Parameter html: 剪贴板 `public.html` 原始字符串
    /// - Returns: 按序排列的 `(outerHtml, innerText)` 数组
    private static func extractMentionHtmlSpans(from html: String) -> [(outerHtml: String, innerText: String)] {
        guard !html.isEmpty,
              let regex = try? NSRegularExpression(
                pattern: "<span\\b[^>]*data-lexical-beautiful-mention=\"true\"[^>]*>([\\s\\S]*?)</span>",
                options: [.caseInsensitive]
              ) else {
            return []
        }
        let nsHtml = html as NSString
        return regex.matches(in: html, range: NSRange(location: 0, length: nsHtml.length)).map { match in
            let outer = nsHtml.substring(with: match.range)
            let innerRaw = match.numberOfRanges > 1 ? nsHtml.substring(with: match.range(at: 1)) : ""
            return (outerHtml: outer, innerText: unescapeHtml(innerRaw))
        }
    }

    /// 当剪贴板 `public.html` 缺失对应胶囊文本时，根据节点 JSON 推导 Antigravity 原生纯文本芯片标记（如 `[reviewer-cross](slashCommand;reviewer-cross)`）
    /// - Parameters:
    ///   - node: 原始 Lexical 芯片节点字典
    ///   - fallbackLabel: 兜底可读标签
    /// - Returns: 原生纯文本芯片标记
    private static func inferNativePlainToken(from node: [String: Any], fallbackLabel: String) -> String {
        if let outerData = node["data"] as? [String: Any],
           let innerJsonStr = outerData["data"] as? String,
           let innerData = innerJsonStr.data(using: .utf8),
           let innerObj = try? JSONSerialization.jsonObject(with: innerData) as? [String: Any] {
            if let slashCmd = innerObj["slashCommand"] as? [String: Any],
               let info = slashCmd["info"] as? [String: Any],
               let name = (info["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !name.isEmpty {
                let kind = (info["type"] as? String) ?? ""
                let bracketName = (kind == "SLASH_COMMAND_TYPE_SYSTEM") ? "/\(name)" : name
                return "[\(bracketName)](slashCommand;\(name))"
            }
            if let fileObj = innerObj["file"] as? [String: Any],
               let absUri = fileObj["absoluteUri"] as? String,
               !absUri.isEmpty {
                let base = URL(string: absUri)?.lastPathComponent ?? fallbackLabel
                return "[\(base)](file;\(absUri))"
            }
        }
        return fallbackLabel
    }

    /// 当剪贴板未提供对应 HTML 胶囊时，按 Lexical BeautifulMentions 标准格式从节点 JSON 兜底构造 `<span>`
    /// - Parameters:
    ///   - node: 原始 Lexical 芯片节点字典
    ///   - displayLabel: 展示标签文本
    /// - Returns: 可由 Lexical `importDOM` 直接还原的 HTML `<span>` 字符串
    static func buildFallbackHtmlSpan(from node: [String: Any], displayLabel: String) -> String {
        let trigger = escapeHtml((node["trigger"] as? String) ?? "@")
        let value = escapeHtml((node["value"] as? String) ?? "contextScopeItemMention")
        var dataAttr = ""
        if let dataObj = node["data"],
           let jsonData = try? JSONSerialization.data(withJSONObject: dataObj, options: []),
           let jsonStr = String(data: jsonData, encoding: .utf8) {
            dataAttr = " data-lexical-beautiful-mention-data=\"\(escapeHtml(jsonStr))\""
        }
        return "<span data-lexical-beautiful-mention=\"true\" data-lexical-beautiful-mention-trigger=\"\(trigger)\" data-lexical-beautiful-mention-value=\"\(value)\"\(dataAttr)>\(escapeHtml(displayLabel))</span>"
    }

    /// 从 Lexical 富文本芯片节点中提取简短可读展示标签（如 `/grill-me`、`@index.html`）
    /// - Parameter node: 单个 Lexical 芯片节点字典
    /// - Returns: 供 UI 展示和模型语义参考的标签文本
    private static func inferDisplayLabel(from node: [String: Any]) -> String {
        if let outerData = node["data"] as? [String: Any] {
            // 1. 解析 Antigravity contextScopeItemMention 嵌套 JSON 字符串 `data.data`
            if let innerJsonStr = outerData["data"] as? String,
               let innerData = innerJsonStr.data(using: .utf8),
               let innerObj = try? JSONSerialization.jsonObject(with: innerData) as? [String: Any] {
                if let slashCmd = innerObj["slashCommand"] as? [String: Any],
                   let info = slashCmd["info"] as? [String: Any],
                   let name = (info["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !name.isEmpty {
                    return name.hasPrefix("/") ? name : "/\(name)"
                }
                if let fileObj = innerObj["file"] as? [String: Any] {
                    if let absUri = fileObj["absoluteUri"] as? String,
                       let url = URL(string: absUri),
                       !url.lastPathComponent.isEmpty {
                        return "@\(url.lastPathComponent)"
                    }
                    if let relMap = fileObj["workspaceUrisToRelativePaths"] as? [String: String],
                       let firstRel = relMap.values.first,
                       !firstRel.isEmpty {
                        let base = (firstRel as NSString).lastPathComponent
                        return "@\(base.isEmpty ? firstRel : base)"
                    }
                }
                if let dirObj = innerObj["directory"] as? [String: Any],
                   let absUri = dirObj["absoluteUri"] as? String,
                   let url = URL(string: absUri),
                   !url.lastPathComponent.isEmpty {
                    return "@\(url.lastPathComponent)/"
                }
                for key in ["name", "title", "label"] {
                    if let raw = innerObj[key] as? String {
                        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmed.isEmpty {
                            return "@\(trimmed)"
                        }
                    }
                }
            }
            if let mentionText = (outerData["mentionText"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !mentionText.isEmpty {
                return (mentionText.hasPrefix("/") || mentionText.hasPrefix("@")) ? mentionText : "@\(mentionText)"
            }
        }
        if let val = (node["value"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !val.isEmpty, val != "contextScopeItemMention" {
            let trigger = (node["trigger"] as? String) ?? "@"
            return val.hasPrefix(trigger) ? val : "\(trigger)\(val)"
        }
        return "[chip]"
    }
}
