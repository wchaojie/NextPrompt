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
        guard !placeholderToDisplayLabel.isEmpty else {
            return nil
        }
        var compactMap: [String: String] = [:]
        for (key, rawVal) in placeholderToDisplayLabel {
            let singleLine = rawVal
                .replacingOccurrences(of: "\r\n", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
                .replacingOccurrences(of: "\r", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !singleLine.isEmpty {
                compactMap[key] = singleLine.count > 80 ? String(singleLine.prefix(80)) : singleLine
            }
        }
        guard !compactMap.isEmpty,
              let data = try? JSONSerialization.data(withJSONObject: compactMap, options: [.sortedKeys]),
              let str = String(data: data, encoding: .utf8) else {
            return nil
        }
        return str
    }

    /// 按优化后的占位符文本重建原生 Lexical 富文本剪贴板载荷（同步生成 `org.chromium.web-custom-data`、`public.html` 与纯文本，并将 `- ` / `1. ` 等自动恢复为原生缩进列表节点）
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
        var segments: [RichTextCodec.InlinePiece] = []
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

        /// 渲染指定占位符对应的 HTML 片段（优先复用原生捕获或定制 HTML，缺失时回退标准胶囊 span）
        /// - Parameter placeholder: 芯片占位符
        /// - Returns: HTML 字符串
        func renderChipHtml(_ placeholder: String) -> String {
            if let span = placeholderToHtmlSpan[placeholder] {
                return span
            }
            if let obj = decodeOriginalChipNode(placeholder) {
                return RichTextCodec.buildFallbackHtmlSpan(from: obj, displayLabel: placeholderToDisplayLabel[placeholder] ?? "[chip]")
            }
            return ""
        }

        var topNodes: [[String: Any]] = []
        var htmlParts: [String] = ["<meta charset='utf-8'>"]

        if usesParagraphWrapper {
            let baseParagraph: [String: Any] = {
                if let tplData = paragraphTemplateData,
                   let tpl = try? JSONSerialization.jsonObject(with: tplData) as? [String: Any] {
                    return tpl
                }
                return RichTextCodec.defaultParagraphTemplate
            }()
            let lines = RichTextCodec.parseBlockLines(from: segments) { tok in
                guard let obj = decodeOriginalChipNode(tok) else { return false }
                return RichTextCodec.isBlockLevelNode(obj)
            }
            guard let built = RichTextCodec.buildBlockNodesAndHtml(
                from: lines,
                baseParagraph: baseParagraph,
                decodeChipNode: decodeOriginalChipNode,
                renderChipHtml: renderChipHtml
            ) else {
                return nil
            }
            topNodes = built.nodes
            htmlParts.append(contentsOf: built.htmlParts)
        } else {
            for seg in segments {
                switch seg {
                case .chip(let tok):
                    guard let chipObj = decodeOriginalChipNode(tok) else { return nil }
                    topNodes.append(chipObj)
                    htmlParts.append(renderChipHtml(tok))
                case .text(let str):
                    let normalized = str.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
                    let parts = normalized.components(separatedBy: "\n")
                    for (idx, part) in parts.enumerated() {
                        if idx > 0 {
                            topNodes.append(["type": "linebreak", "version": 1])
                            htmlParts.append("<br>")
                        }
                        if !part.isEmpty {
                            topNodes.append(RichTextCodec.makeTextNode(part))
                            htmlParts.append("<span style=\"white-space: pre-wrap;\">\(RichTextCodec.escapeHtml(part))</span>")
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
    /// Lexical 行内代码格式化掩码（IS_CODE = 1 << 4 = 16）
    private static let lexicalInlineCodeFormatBit: Int = 16
    /// 递归遍历节点树的最大深度保护，防止畸形剪贴板 JSON 导致栈溢出
    private static let maxNodeRecursionDepth: Int = 32
    /// 默认 Lexical 段落节点模板
    static let defaultParagraphTemplate: [String: Any] = [
        "direction": "ltr",
        "format": "",
        "indent": 0,
        "type": "paragraph",
        "version": 1,
        "textFormat": 0,
        "textStyle": "",
    ]

    /// 行内切分片段（纯文本或已冻结富文本节点占位符）
    enum InlinePiece {
        case text(String)
        case chip(String)
    }

    /// 原生 Lexical 列表类型（无序、有序、待办）
    enum StructuredListKind: Equatable {
        case bullet
        case number
        case check

        /// 对应 Lexical 列表的 `listType` 字段值
        var lexicalListType: String {
            switch self {
            case .bullet: return "bullet"
            case .number: return "number"
            case .check: return "check"
            }
        }

        /// 对应 Lexical 列表及 HTML 的标签名
        var htmlTag: String {
            switch self {
            case .number: return "ol"
            case .bullet, .check: return "ul"
            }
        }
    }

    /// 解析后的逻辑块级行模型（块级冻结节点、列表项或普通段落）
    enum BlockLine {
        case blockChip(String)
        case listItem(kind: StructuredListKind, indent: Int, value: Int, checked: Bool, pieces: [InlinePiece])
        case paragraph([InlinePiece])
    }

    /// 创建标准 Lexical text 节点字典
    /// - Parameter value: 节点文本内容
    /// - Returns: 标准 Lexical serialized text 节点
    static func makeTextNode(_ value: String) -> [String: Any] {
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

    /// 判断节点字典是否为块级 Lexical 节点（不得嵌套进 paragraph.children，需直接置于顶层 nodes）
    /// - Parameter node: Lexical 节点字典
    /// - Returns: 块级节点返回 true
    static func isBlockLevelNode(_ node: [String: Any]) -> Bool {
        let blockTypes: Set<String> = ["paragraph", "list", "heading", "quote", "code", "horizontalrule"]
        return blockTypes.contains((node["type"] as? String ?? "").lowercased())
    }

    /// 按行将有序行内片段解析为块级行列表，自动识别 `- ` / `* ` / `+ ` / `1. ` / `- [ ] ` 与嵌套缩进，并独立安置块级冻结节点（如代码块）
    /// - Parameters:
    ///   - segments: 切分后的行内片段序列
    ///   - isBlockChip: 判定某个 `[[CHIP_N]]` 是否为块级节点的回调
    /// - Returns: 逻辑块级行数组
    static func parseBlockLines(
        from segments: [InlinePiece],
        isBlockChip: (String) -> Bool
    ) -> [BlockLine] {
        let checkRegex = try? NSRegularExpression(pattern: "^([ \\t]*)[-*+][ \\t]+\\[([ xX])\\][ \\t]+(.*)$")
        let bulletRegex = try? NSRegularExpression(pattern: "^([ \\t]*)[-*+][ \\t]+(.*)$")
        let numberRegex = try? NSRegularExpression(pattern: "^([ \\t]*)(\\d{1,3})\\.[ \\t]+(.*)$")

        /// 计算行首缩进层级（1 个 Tab 或 2 个空格记为 1 级，上限 6 级）
        /// - Parameter rawIndent: 行首空白前缀
        /// - Returns: 归一化缩进层级
        func computeIndentLevel(_ rawIndent: String) -> Int {
            var spaces = 0
            for ch in rawIndent {
                spaces += (ch == "\t") ? 2 : 1
            }
            return min(6, spaces / 2)
        }

        /// 判断一组行内片段剥离空白后是否仍含有效内容（避免把孤立的 `- ` 或 `1. ` 误判为列表项）
        /// - Parameter pieces: 行内片段数组
        /// - Returns: 包含芯片或非空白文字返回 true
        func hasVisibleContent(_ pieces: [InlinePiece]) -> Bool {
            for piece in pieces {
                switch piece {
                case .chip:
                    return true
                case .text(let s):
                    if !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        return true
                    }
                }
            }
            return false
        }

        /// 将单行片段分类为列表项或普通段落
        /// - Parameter pieces: 单行内所有片段
        /// - Returns: 分类后的 `BlockLine`
        func classifyLine(_ pieces: [InlinePiece]) -> BlockLine {
            guard case .text(let firstStr)? = pieces.first else {
                return .paragraph(pieces)
            }
            let nsFirst = firstStr as NSString
            let fullRange = NSRange(location: 0, length: nsFirst.length)
            let restPieces = Array(pieces.dropFirst())

            /// 拼装剥离列表前缀后的剩余行内片段
            /// - Parameter tail: 首段剩余纯文本
            /// - Returns: 完整剩余片段数组
            func makeRemainderPieces(_ tail: String) -> [InlinePiece] {
                var out: [InlinePiece] = []
                if !tail.isEmpty {
                    out.append(.text(tail))
                }
                out.append(contentsOf: restPieces)
                return out
            }

            if let re = checkRegex, let m = re.firstMatch(in: firstStr, range: fullRange) {
                let indentStr = nsFirst.substring(with: m.range(at: 1))
                let mark = nsFirst.substring(with: m.range(at: 2)).lowercased()
                let tail = nsFirst.substring(with: m.range(at: 3))
                let rem = makeRemainderPieces(tail)
                if hasVisibleContent(rem) {
                    return .listItem(
                        kind: .check,
                        indent: computeIndentLevel(indentStr),
                        value: 1,
                        checked: mark == "x",
                        pieces: rem
                    )
                }
                // 孤立空待办前缀（如 `- [ ] `）直接按普通段落保留，禁止继续落入 bulletRegex 误判为正文 `[ ] ` 的无序项
                return .paragraph(pieces)
            }

            if let re = bulletRegex, let m = re.firstMatch(in: firstStr, range: fullRange) {
                let indentStr = nsFirst.substring(with: m.range(at: 1))
                let tail = nsFirst.substring(with: m.range(at: 2))
                let rem = makeRemainderPieces(tail)
                if hasVisibleContent(rem) {
                    return .listItem(
                        kind: .bullet,
                        indent: computeIndentLevel(indentStr),
                        value: 1,
                        checked: false,
                        pieces: rem
                    )
                }
            }

            if let re = numberRegex, let m = re.firstMatch(in: firstStr, range: fullRange) {
                let indentStr = nsFirst.substring(with: m.range(at: 1))
                let numStr = nsFirst.substring(with: m.range(at: 2))
                let tail = nsFirst.substring(with: m.range(at: 3))
                if let num = Int(numStr), (1...999).contains(num) {
                    let rem = makeRemainderPieces(tail)
                    if hasVisibleContent(rem) {
                        return .listItem(
                            kind: .number,
                            indent: computeIndentLevel(indentStr),
                            value: num,
                            checked: false,
                            pieces: rem
                        )
                    }
                }
            }

            return .paragraph(pieces)
        }

        var lines: [BlockLine] = []
        var currentPieces: [InlinePiece] = []
        var skipOneLeadingNewline = false

        for seg in segments {
            switch seg {
            case .chip(let tok):
                skipOneLeadingNewline = false
                if isBlockChip(tok) {
                    // 若代码块前一行已有非空白正文，先刷出该行；仅因分隔换行造成的空缓冲不产生多余空段
                    if hasVisibleContent(currentPieces) {
                        lines.append(classifyLine(currentPieces))
                    }
                    currentPieces = []
                    lines.append(.blockChip(tok))
                    skipOneLeadingNewline = true
                } else {
                    currentPieces.append(.chip(tok))
                }
            case .text(let raw):
                var normalized = raw
                    .replacingOccurrences(of: "\r\n", with: "\n")
                    .replacingOccurrences(of: "\r", with: "\n")
                if skipOneLeadingNewline {
                    skipOneLeadingNewline = false
                    if normalized.hasPrefix("\n") {
                        normalized.removeFirst()
                    }
                }
                if normalized.isEmpty {
                    continue
                }
                let parts = normalized.components(separatedBy: "\n")
                for (idx, part) in parts.enumerated() {
                    if idx > 0 {
                        lines.append(classifyLine(currentPieces))
                        currentPieces = []
                    }
                    if !part.isEmpty {
                        currentPieces.append(.text(part))
                    }
                }
            }
        }
        if !currentPieces.isEmpty || lines.isEmpty {
            lines.append(classifyLine(currentPieces))
        }
        return lines
    }

    /// 将解析后的逻辑块级行组装为原生 Lexical 顶层节点数组与同步 HTML 片段（支持多级嵌套有序/无序/待办列表与块级冻结节点）
    /// - Parameters:
    ///   - lines: `parseBlockLines` 产出的逻辑行数组
    ///   - baseParagraph: 段落节点模板字典
    ///   - decodeChipNode: 反序列化占位符对应原始节点字典的回调
    ///   - renderChipHtml: 渲染占位符对应 HTML 片段的回调
    /// - Returns: `(nodes, htmlParts)`；若芯片反序列化失败返回 nil
    static func buildBlockNodesAndHtml(
        from lines: [BlockLine],
        baseParagraph: [String: Any],
        decodeChipNode: (String) -> [String: Any]?,
        renderChipHtml: (String) -> String
    ) -> (nodes: [[String: Any]], htmlParts: [String])? {
        /// 将单行片段列表转换为 Lexical 行内子节点数组与 HTML 内联字符串
        /// - Parameter pieces: 行内片段数组
        /// - Returns: `(children, htmlInner)`；芯片反序列化失败返回 nil
        func renderInlinePieces(_ pieces: [InlinePiece]) -> (children: [[String: Any]], htmlInner: String)? {
            var children: [[String: Any]] = []
            var htmlPieces: [String] = []
            for piece in pieces {
                switch piece {
                case .chip(let tok):
                    guard let obj = decodeChipNode(tok) else { return nil }
                    children.append(obj)
                    htmlPieces.append(renderChipHtml(tok))
                case .text(let s):
                    if !s.isEmpty {
                        children.append(makeTextNode(s))
                        htmlPieces.append("<span style=\"white-space: pre-wrap;\">\(escapeHtml(s))</span>")
                    }
                }
            }
            return (children, htmlPieces.joined())
        }

        /// 单个列表项描述记录
        struct ListLineEntry {
            let kind: StructuredListKind
            let indent: Int
            let value: Int
            let checked: Bool
            let pieces: [InlinePiece]
        }

        /// 递归构建连续同层级与嵌套子层级的 Lexical `list` / `listitem` 节点与匹配 HTML
        /// - Parameters:
        ///   - entries: 连续列表行切片
        ///   - startIndex: 起始下标
        ///   - baseIndent: 当前列表基准缩进层级
        ///   - listKind: 当前列表类型
        /// - Returns: `(node, html, nextIndex)`；芯片反序列化失败返回 nil
        func buildListRun(
            entries: [ListLineEntry],
            startIndex: Int,
            baseIndent: Int,
            listKind: StructuredListKind
        ) -> (node: [String: Any], html: String, nextIndex: Int)? {
            var listChildren: [[String: Any]] = []
            var htmlItems: [String] = []
            let startVal = (listKind == .number) ? entries[startIndex].value : 1
            var runningVal = startVal
            var idx = startIndex

            while idx < entries.count {
                let entry = entries[idx]
                if entry.indent < baseIndent {
                    break
                }
                if entry.indent == baseIndent && entry.kind != listKind {
                    break
                }
                if entry.indent > baseIndent {
                    guard let sub = buildListRun(
                        entries: entries,
                        startIndex: idx,
                        baseIndent: entry.indent,
                        listKind: entry.kind
                    ) else {
                        return nil
                    }
                    // 对齐 Lexical 规范：嵌套子列表包在独立占位 listitem 中
                    let wrapperItem: [String: Any] = [
                        "children": [sub.node],
                        "direction": "ltr",
                        "format": "",
                        "indent": 0,
                        "type": "listitem",
                        "value": runningVal,
                        "version": 1,
                    ]
                    listChildren.append(wrapperItem)
                    if !htmlItems.isEmpty {
                        let lastIdx = htmlItems.count - 1
                        if htmlItems[lastIdx].hasSuffix("</li>") {
                            htmlItems[lastIdx] = String(htmlItems[lastIdx].dropLast(5)) + sub.html + "</li>"
                        } else {
                            htmlItems.append("<li>\(sub.html)</li>")
                        }
                    } else {
                        htmlItems.append("<li>\(sub.html)</li>")
                    }
                    idx = sub.nextIndex
                    continue
                }

                guard let rendered = renderInlinePieces(entry.pieces) else {
                    return nil
                }
                let itemVal = (listKind == .number) ? entry.value : runningVal
                var itemNode: [String: Any] = [
                    "children": rendered.children,
                    "direction": "ltr",
                    "format": "",
                    "indent": 0,
                    "type": "listitem",
                    "value": itemVal,
                    "version": 1,
                ]
                if listKind == .check {
                    itemNode["checked"] = entry.checked
                }
                listChildren.append(itemNode)
                let innerHtml = rendered.htmlInner.isEmpty ? "<br>" : rendered.htmlInner
                if listKind == .check {
                    htmlItems.append("<li role=\"checkbox\" aria-checked=\"\(entry.checked ? "true" : "false")\">\(innerHtml)</li>")
                } else {
                    htmlItems.append("<li>\(innerHtml)</li>")
                }
                runningVal = itemVal + 1
                idx += 1
            }

            let listNode: [String: Any] = [
                "children": listChildren,
                "direction": "ltr",
                "format": "",
                "indent": 0,
                "listType": listKind.lexicalListType,
                "start": startVal,
                "tag": listKind.htmlTag,
                "type": "list",
                "version": 1,
            ]
            let openTag: String
            if listKind == .number && startVal != 1 {
                openTag = "<ol start=\"\(startVal)\">"
            } else {
                openTag = "<\(listKind.htmlTag)>"
            }
            let listHtml = "\(openTag)\(htmlItems.joined())</\(listKind.htmlTag)>"
            return (listNode, listHtml, idx)
        }

        var topNodes: [[String: Any]] = []
        var htmlParts: [String] = []
        var lineIdx = 0

        while lineIdx < lines.count {
            switch lines[lineIdx] {
            case .blockChip(let tok):
                guard let obj = decodeChipNode(tok) else { return nil }
                topNodes.append(obj)
                htmlParts.append(renderChipHtml(tok))
                lineIdx += 1

            case .paragraph(let pieces):
                guard let rendered = renderInlinePieces(pieces) else { return nil }
                var para = baseParagraph
                para["children"] = rendered.children
                topNodes.append(para)
                let innerHtml = rendered.htmlInner.isEmpty ? "<br>" : rendered.htmlInner
                htmlParts.append("<p>\(innerHtml)</p>")
                lineIdx += 1

            case .listItem:
                var runEntries: [ListLineEntry] = []
                while lineIdx < lines.count,
                      case .listItem(let kind, let indent, let value, let checked, let pieces) = lines[lineIdx] {
                    runEntries.append(ListLineEntry(kind: kind, indent: indent, value: value, checked: checked, pieces: pieces))
                    lineIdx += 1
                }
                var subIdx = 0
                while subIdx < runEntries.count {
                    let first = runEntries[subIdx]
                    guard let built = buildListRun(
                        entries: runEntries,
                        startIndex: subIdx,
                        baseIndent: first.indent,
                        listKind: first.kind
                    ) else {
                        return nil
                    }
                    topNodes.append(built.node)
                    htmlParts.append(built.html)
                    subIdx = built.nextIndex
                }
            }
        }

        return (topNodes, htmlParts)
    }

    /// 为不含芯片的纯文本提示词构造带原生 Lexical 缩进列表节点的剪贴板载荷（仅当文本包含 `- ` / `1. ` / `- [ ] ` 等列表行时返回非 nil）
    /// - Parameters:
    ///   - plainText: 待回填的纯文本提示词
    ///   - namespace: Lexical 编辑器命名空间（Antigravity 默认 "Input"）
    /// - Returns: 含原生 `list` / `listitem` 节点与同步 HTML 的 `RichPasteboardPayload`；不含列表时返回 nil
    static func buildStructuredListPayloadIfNeeded(
        from plainText: String,
        namespace: String = "Input"
    ) -> RichPasteboardPayload? {
        let trimmed = plainText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let lines = parseBlockLines(from: [.text(plainText)]) { _ in false }
        let hasListLine = lines.contains {
            if case .listItem = $0 { return true }
            return false
        }
        guard hasListLine else {
            return nil
        }

        guard let built = buildBlockNodesAndHtml(
            from: lines,
            baseParagraph: defaultParagraphTemplate,
            decodeChipNode: { _ in nil },
            renderChipHtml: { _ in "" }
        ) else {
            return nil
        }

        let lexicalPayload: [String: Any] = [
            "namespace": namespace,
            "nodes": built.nodes,
        ]
        guard let lexicalJsonData = try? JSONSerialization.data(withJSONObject: lexicalPayload, options: [.withoutEscapingSlashes]),
              let lexicalJsonString = String(data: lexicalJsonData, encoding: .utf8) else {
            return nil
        }
        let pickleData = encodeChromiumWebCustomData([
            LexicalRichSnapshot.CustomPair(mimeType: lexicalMimeType, value: lexicalJsonString),
        ])
        let htmlString = "<meta charset='utf-8'>" + built.htmlParts.joined()
        return RichPasteboardPayload(
            webCustomData: pickleData,
            htmlString: htmlString,
            plainText: plainText,
            sourceUrlData: nil,
            rfhTokenData: nil
        )
    }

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
        let blockNodeTypes: Set<String> = ["paragraph", "list", "heading", "quote", "code", "horizontalrule"]
        let usesParagraphWrapper = nodes.contains { blockNodeTypes.contains(($0["type"] as? String ?? "").lowercased()) }
        var paragraphTemplateData: Data? = nil
        if usesParagraphWrapper,
           var firstPara = nodes.first(where: { (($0["type"] as? String) ?? "").lowercased() == "paragraph" }) {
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
        var mentionSpanCursor = 0
        let sourceUrlData = pasteboard.data(forType: chromiumSourceUrlType)
        let rfhTokenData = pasteboard.data(forType: chromiumRfhTokenType)

        /// 判断节点是否为 Lexical 富文本胶囊芯片（如 Slash Skill / @文件 mention），避免非 mention 节点错位消费 HTML 胶囊列表
        /// - Parameter node: Lexical 节点字典
        /// - Returns: 命中 mention 胶囊特征返回 true
        func isMentionNode(_ node: [String: Any]) -> Bool {
            let t = (node["type"] as? String ?? "").lowercased()
            if t.contains("mention") {
                return true
            }
            if node["trigger"] != nil {
                return true
            }
            if let val = node["value"] as? String, val.lowercased().contains("mention") {
                return true
            }
            return false
        }

        /// 判断 `link` 节点的展示文字与目标 URL 是否不同（仅在二者实质不同且为 http(s) 链接时输出 Markdown 链接保留 URL）
        /// - Parameters:
        ///   - label: 链接内部文字
        ///   - url: 链接目标地址
        /// - Returns: 需要保留 `[label](url)` 形式返回 true
        func shouldFormatAsMarkdownLink(label: String, url: String) -> Bool {
            let trimmedLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedUrl = url.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedLabel.isEmpty,
                  !trimmedUrl.isEmpty,
                  !trimmedLabel.contains("[[CHIP_") else {
                return false
            }
            let lowerUrl = trimmedUrl.lowercased()
            guard lowerUrl.hasPrefix("http://") || lowerUrl.hasPrefix("https://") else {
                return false
            }
            if trimmedLabel.contains(trimmedUrl) {
                return false
            }
            /// 规范化 URL/域名用于对比，忽略协议头、www 前缀与末尾斜杠差异
            func normalizeForCompare(_ raw: String) -> String {
                var s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                for prefix in ["https://", "http://"] where s.hasPrefix(prefix) {
                    s = String(s.dropFirst(prefix.count))
                }
                if s.hasPrefix("www.") {
                    s = String(s.dropFirst(4))
                }
                while s.hasSuffix("/") {
                    s.removeLast()
                }
                return s
            }
            return normalizeForCompare(trimmedLabel) != normalizeForCompare(trimmedUrl)
        }

        /// 将单个无法展开或需原样保护的富文本节点冻结为 `[[CHIP_N]]` 占位符并写入目标片段数组
        /// - Parameters:
        ///   - node: 原始 Lexical 节点字典
        ///   - customDisplayLabel: 可选显式展示标签（用于代码块、行内代码、自定义链接等，避免显示 `[chip]`）
        ///   - customHtmlSpan: 可选显式 HTML 片段（用于代码块、行内代码、自定义链接等）
        ///   - customNativePlain: 可选显式纯文本回退内容
        ///   - buffer: 输出片段缓冲
        func freezeChipNode(
            _ node: [String: Any],
            customDisplayLabel: String? = nil,
            customHtmlSpan: String? = nil,
            customNativePlain: String? = nil,
            into buffer: inout [String]
        ) {
            guard let rawData = try? JSONSerialization.data(withJSONObject: node, options: [.withoutEscapingSlashes]) else {
                return
            }
            let token = "[[CHIP_\(placeholderOrder.count + 1)]]"
            let displayLabel = customDisplayLabel ?? inferDisplayLabel(from: node)
            placeholderOrder.append(token)
            placeholderToNodeData[token] = rawData
            placeholderToDisplayLabel[token] = displayLabel
            if let explicitHtml = customHtmlSpan {
                placeholderToHtmlSpan[token] = explicitHtml
                placeholderToNativePlainToken[token] = customNativePlain ?? displayLabel
            } else if isMentionNode(node), mentionSpanCursor < extractedHtmlSpans.count {
                let spanEntry = extractedHtmlSpans[mentionSpanCursor]
                mentionSpanCursor += 1
                placeholderToHtmlSpan[token] = spanEntry.outerHtml
                placeholderToNativePlainToken[token] = spanEntry.innerText.isEmpty
                    ? inferNativePlainToken(from: node, fallbackLabel: displayLabel)
                    : spanEntry.innerText
            } else {
                let nativeTok = customNativePlain ?? inferNativePlainToken(from: node, fallbackLabel: displayLabel)
                placeholderToNativePlainToken[token] = nativeTok
                placeholderToHtmlSpan[token] = buildFallbackHtmlSpan(from: node, displayLabel: nativeTok)
            }
            buffer.append(token)
        }

        /// 递归收集节点内部纯文本内容（不触发冻结，供判断自定义链接或提取代码块源码展示用）
        /// - Parameters:
        ///   - node: 目标 Lexical 节点
        ///   - depth: 当前递归深度
        /// - Returns: `(text, containsProtectedChip)`
        func collectRawPlainText(_ node: [String: Any], depth: Int = 0) -> (text: String, containsProtectedChip: Bool) {
            guard depth <= maxNodeRecursionDepth else {
                return ("", false)
            }
            let t = (node["type"] as? String ?? "").lowercased()
            if isMentionNode(node) {
                return ("", true)
            }
            if t == "text" || t == "code-highlight" || t == "hashtag" {
                let fmt = (node["format"] as? Int) ?? 0
                let raw = (node["text"] as? String) ?? ""
                let isInlineCode = (t == "text" && (fmt & lexicalInlineCodeFormatBit) != 0 && !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                return (raw, isInlineCode)
            }
            if t == "tab" {
                let tabText = (node["text"] as? String) ?? "\t"
                return (tabText.isEmpty ? "\t" : tabText, false)
            }
            if t == "linebreak" {
                return ("\n", false)
            }
            if let children = node["children"] as? [[String: Any]] {
                var out = ""
                var hasChip = false
                for child in children {
                    let sub = collectRawPlainText(child, depth: depth + 1)
                    out.append(sub.text)
                    if sub.containsProtectedChip {
                        hasChip = true
                    }
                }
                return (out, hasChip)
            }
            return ("", false)
        }

        /// 按 Markdown 列表语义递归展开 Lexical `list` / `listitem`（支持有序、无序、待办与嵌套列表，保留内部芯片）
        /// - Parameters:
        ///   - listNode: Lexical `list` 节点字典
        ///   - indent: 嵌套层级（顶层为 0）
        ///   - depth: 当前递归深度
        ///   - buffer: 输出片段缓冲
        func consumeListNode(_ listNode: [String: Any], indent: Int, depth: Int, into buffer: inout [String]) {
            guard depth <= maxNodeRecursionDepth,
                  let children = listNode["children"] as? [[String: Any]], !children.isEmpty else {
                return
            }
            let listType = (listNode["listType"] as? String ?? "").lowercased()
            let tag = (listNode["tag"] as? String ?? "").lowercased()
            var runningIndex = (listNode["start"] as? Int) ?? 1

            for child in children {
                let childType = (child["type"] as? String ?? "").lowercased()
                if childType == "list" {
                    consumeListNode(child, indent: indent + 1, depth: depth + 1, into: &buffer)
                    continue
                }
                guard childType == "listitem" else {
                    consumeNode(child, listIndent: indent, depth: depth + 1, into: &buffer)
                    continue
                }
                let itemChildren = (child["children"] as? [[String: Any]]) ?? []
                // Lexical 嵌套列表会包在仅含 list 子节点的占位 listitem 中，直接递归子列表避免多出空序号
                let isNestedListWrapper = !itemChildren.isEmpty && itemChildren.allSatisfy {
                    (($0["type"] as? String) ?? "").lowercased() == "list"
                }
                if isNestedListWrapper {
                    for subList in itemChildren {
                        consumeListNode(subList, indent: indent + 1, depth: depth + 1, into: &buffer)
                    }
                    continue
                }

                if !buffer.isEmpty && !(buffer.last?.hasSuffix("\n") ?? false) {
                    buffer.append("\n")
                }
                if indent > 0 {
                    buffer.append(String(repeating: "  ", count: indent))
                }
                if listType == "number" || tag == "ol" {
                    let val = (child["value"] as? Int) ?? runningIndex
                    buffer.append("\(val). ")
                    runningIndex = val + 1
                } else if listType == "check" {
                    let checked = (child["checked"] as? Bool) ?? false
                    buffer.append(checked ? "- [x] " : "- [ ] ")
                } else {
                    buffer.append("- ")
                }

                for itemChild in itemChildren {
                    let icType = (itemChild["type"] as? String ?? "").lowercased()
                    if icType == "list" {
                        consumeListNode(itemChild, indent: indent + 1, depth: depth + 1, into: &buffer)
                    } else {
                        consumeNode(itemChild, listIndent: indent, depth: depth + 1, into: &buffer)
                    }
                }
            }
        }

        /// 将任意 Lexical 节点（行内文本、链接、列表、标题、引用、代码块或富文本芯片）递归转为含占位符的草稿片段
        /// - Parameters:
        ///   - node: 目标 Lexical 节点字典
        ///   - listIndent: 当前列表嵌套层级
        ///   - depth: 当前递归深度
        ///   - buffer: 输出片段缓冲
        func consumeNode(_ node: [String: Any], listIndent: Int = 0, depth: Int = 0, into buffer: inout [String]) {
            guard depth <= maxNodeRecursionDepth else {
                return
            }
            let nodeType = (node["type"] as? String ?? "").lowercased()

            // 1. 纯文本与轻量行内叶子节点（其中带 IS_CODE 位掩码的非空行内代码节点原样冻结保护，防止被模型改写）
            if nodeType == "text" {
                let text = (node["text"] as? String) ?? ""
                let formatMask = (node["format"] as? Int) ?? 0
                if (formatMask & lexicalInlineCodeFormatBit) != 0,
                   !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    let label = "`\(text)`"
                    freezeChipNode(
                        node,
                        customDisplayLabel: label,
                        customHtmlSpan: "<code>\(escapeHtml(text))</code>",
                        customNativePlain: label,
                        into: &buffer
                    )
                    return
                }
                if !text.isEmpty {
                    buffer.append(text)
                }
                return
            }
            if nodeType == "code-highlight" || nodeType == "hashtag" {
                let text = (node["text"] as? String) ?? ""
                if !text.isEmpty {
                    buffer.append(text)
                }
                return
            }
            if nodeType == "tab" {
                let tabText = (node["text"] as? String) ?? "\t"
                buffer.append(tabText.isEmpty ? "\t" : tabText)
                return
            }
            if nodeType == "linebreak" {
                buffer.append("\n")
                return
            }

            // 2. 自动链接（autolink）与超链接（link）：
            //    - autolink 与展示文本即 URL 的 link 直接展开为真实 URL（由 AutoLink 自动还原蓝链，零占位符摩擦）；
            //    - 带自定义锚文本的富文本 link（如 [官方文档](https://...)）原样冻结保留原生超链接节点，且展示真实文字+URL
            if nodeType == "link" {
                let url = (node["url"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let probe = collectRawPlainText(node, depth: depth)
                if !probe.containsProtectedChip,
                   shouldFormatAsMarkdownLink(label: probe.text, url: url) {
                    let label = "[\(probe.text)](\(url))"
                    freezeChipNode(
                        node,
                        customDisplayLabel: label,
                        customHtmlSpan: "<a href=\"\(escapeHtml(url))\">\(escapeHtml(probe.text))</a>",
                        customNativePlain: label,
                        into: &buffer
                    )
                    return
                }
            }
            if nodeType == "autolink" || nodeType == "link" {
                var linkParts: [String] = []
                if let children = node["children"] as? [[String: Any]] {
                    for child in children {
                        consumeNode(child, listIndent: listIndent, depth: depth + 1, into: &linkParts)
                    }
                }
                let childText = linkParts.joined()
                let url = (node["url"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if childText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    if !url.isEmpty {
                        buffer.append(url)
                    }
                } else {
                    buffer.append(childText)
                }
                return
            }

            // 3. 标准行内格式容器节点
            if nodeType == "mark" || nodeType == "overflow" {
                if let children = node["children"] as? [[String: Any]] {
                    for child in children {
                        consumeNode(child, listIndent: listIndent, depth: depth + 1, into: &buffer)
                    }
                }
                return
            }

            // 4. 标准块级结构节点（段落、列表、标题、引用、代码块、分隔线）
            if nodeType == "paragraph" {
                if let children = node["children"] as? [[String: Any]] {
                    for child in children {
                        consumeNode(child, listIndent: listIndent, depth: depth + 1, into: &buffer)
                    }
                }
                return
            }
            if nodeType == "list" {
                consumeListNode(node, indent: listIndent, depth: depth + 1, into: &buffer)
                return
            }
            if nodeType == "listitem" {
                if let children = node["children"] as? [[String: Any]] {
                    for child in children {
                        consumeNode(child, listIndent: listIndent, depth: depth + 1, into: &buffer)
                    }
                }
                return
            }
            if nodeType == "heading" {
                let tag = (node["tag"] as? String ?? "").lowercased()
                if tag.hasPrefix("h"), let level = Int(tag.dropFirst()), (1...6).contains(level) {
                    buffer.append("\(String(repeating: "#", count: level)) ")
                }
                if let children = node["children"] as? [[String: Any]] {
                    for child in children {
                        consumeNode(child, listIndent: listIndent, depth: depth + 1, into: &buffer)
                    }
                }
                return
            }
            if nodeType == "quote" {
                var quoteParts: [String] = []
                if let children = node["children"] as? [[String: Any]] {
                    for child in children {
                        consumeNode(child, listIndent: listIndent, depth: depth + 1, into: &quoteParts)
                    }
                }
                let joined = quoteParts.joined()
                if !joined.isEmpty {
                    let quoted = joined
                        .components(separatedBy: "\n")
                        .map { "> \($0)" }
                        .joined(separator: "\n")
                    buffer.append(quoted)
                }
                return
            }
            if nodeType == "code" {
                // 代码块整块原样冻结，防止优化模型改写代码/报错日志内容，回填时无损还原原生 Lexical code 节点
                let body = collectRawPlainText(node, depth: depth).text
                let lang = (node["language"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let fenced = "```\(lang)\n\(body)\n```"
                freezeChipNode(
                    node,
                    customDisplayLabel: fenced,
                    customHtmlSpan: "<pre><code>\(escapeHtml(body))</code></pre>",
                    customNativePlain: fenced,
                    into: &buffer
                )
                return
            }
            if nodeType == "horizontalrule" {
                buffer.append("---")
                return
            }

            // 5. 其余非 mention 的未知容器节点若带有 children，递归提取内部文字避免整块误冻为 [chip]
            if !isMentionNode(node),
               let children = node["children"] as? [[String: Any]],
               !children.isEmpty {
                for child in children {
                    consumeNode(child, listIndent: listIndent, depth: depth + 1, into: &buffer)
                }
                return
            }

            // 6. 真正的富文本芯片节点（如 contextScopeItemMention 等）原样冻结为 [[CHIP_N]]
            freezeChipNode(node, into: &buffer)
        }

        for (idx, node) in nodes.enumerated() {
            let nodeType = (node["type"] as? String ?? "").lowercased()
            let isBlock = blockNodeTypes.contains(nodeType)
            if idx > 0 {
                let prevType = (nodes[idx - 1]["type"] as? String ?? "").lowercased()
                let prevIsBlock = blockNodeTypes.contains(prevType)
                if isBlock || prevIsBlock {
                    outputParts.append("\n")
                }
            }
            consumeNode(node, listIndent: 0, depth: 0, into: &outputParts)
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
        for key in ["url", "text", "altText"] {
            if let raw = (node[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !raw.isEmpty {
                return raw
            }
        }
        return "[chip]"
    }
}
