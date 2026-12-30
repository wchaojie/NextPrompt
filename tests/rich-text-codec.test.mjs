/** 直接编译运行 RichTextCodec.swift，验证 Lexical 不可改写富文本冻结（mention/代码块/行内代码/自定义链接）与原生缩进列表双向编解码。 */
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';

test(
  'RichTextCodec 冻结胶囊/代码块/行内代码/自定义链接并重建原生缩进列表节点',
  { skip: process.platform !== 'darwin' },
  /** 构造模拟 NSPasteboard 载荷并直接链接真实 RichTextCodec.swift 执行双向编解码断言。 */
  () => {
    const codecPath = path.resolve(
      path.dirname(new URL(import.meta.url).pathname),
      '../overlay/src/Core/RichTextCodec.swift',
    );
    assert.ok(fs.existsSync(codecPath), `未找到 RichTextCodec.swift: ${codecPath}`);

    const driverCode = `
import Cocoa
import Foundation

/// 断言工具：失败时输出清晰信息并以非零退出码结束
func expect(_ cond: Bool, _ msg: String) {
    if !cond {
        fputs("FAIL: \\(msg)\\n", stderr)
        exit(1)
    }
}

/// 构造包含指定 Lexical JSON 与可选 HTML 的私有隔离剪贴板，避免污染系统剪贴板
func makePasteboard(lexicalObj: [String: Any], html: String? = nil) -> NSPasteboard {
    let pb = NSPasteboard.withUniqueName()
    pb.clearContents()
    let jsonData = try! JSONSerialization.data(withJSONObject: lexicalObj, options: [.withoutEscapingSlashes])
    let jsonStr = String(data: jsonData, encoding: .utf8)!
    let pickle = RichTextCodec.encodeChromiumWebCustomData([
        LexicalRichSnapshot.CustomPair(mimeType: RichTextCodec.lexicalMimeType, value: jsonStr),
    ])
    let item = NSPasteboardItem()
    item.setData(pickle, forType: RichTextCodec.chromiumWebCustomDataType)
    if let html = html {
        item.setString(html, forType: .html)
    }
    pb.writeObjects([item])
    return pb
}

/// 从重建的 RichPasteboardPayload 反解出 Lexical JSON 根节点字典
func decodeLexicalRoot(from payload: RichPasteboardPayload) -> [String: Any] {
    guard let pairs = RichTextCodec.decodeChromiumWebCustomData(payload.webCustomData),
          let lexPair = pairs.first(where: { $0.mimeType == RichTextCodec.lexicalMimeType }),
          let data = lexPair.value.data(using: .utf8),
          let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        expect(false, "反解重建后的 Lexical JSON 失败")
        exit(1)
    }
    return root
}

/// 构造 Antigravity Slash Skill 芯片节点
func makeSlashMention(_ name: String) -> [String: Any] {
    let inner = "{\\"slashCommand\\":{\\"info\\":{\\"name\\":\\"\\(name)\\",\\"type\\":\\"SLASH_COMMAND_TYPE_WORKFLOW\\"}}}"
    return [
        "type": "custom-beautifulMention",
        "trigger": "/",
        "value": "contextScopeItemMention",
        "data": ["data": inner],
        "version": 1,
    ]
}

/// 构造 Antigravity @文件 芯片节点
func makeFileMention(_ filename: String) -> [String: Any] {
    let inner = "{\\"file\\":{\\"absoluteUri\\":\\"file:///repo/src/\\(filename)\\"}}"
    return [
        "type": "custom-beautifulMention",
        "trigger": "@",
        "value": "contextScopeItemMention",
        "data": ["data": inner],
        "version": 1,
    ]
}

/// 构造普通 Lexical text 节点（支持可选 format 位掩码，如 16 表示行内代码）
func makeText(_ text: String, format: Int = 0) -> [String: Any] {
    return ["type": "text", "text": text, "detail": 0, "format": format, "mode": "normal", "style": "", "version": 1]
}

// 场景 1：复现截图输入（/ego-browser 芯片 + autolink URL + 3 项有序列表），并验证回填重建原生缩进列表节点
do {
    let lexical: [String: Any] = [
        "namespace": "Input",
        "nodes": [
            [
                "type": "paragraph",
                "direction": "ltr",
                "format": "",
                "indent": 0,
                "version": 1,
                "children": [
                    makeSlashMention("ego-browser"),
                    makeText(" "),
                    [
                        "type": "autolink",
                        "url": "http://localhost:3000/",
                        "children": [makeText("http://localhost:3000/")],
                        "version": 1,
                    ],
                    makeText(" 请排查整个用户端站点的 UI 适配情况："),
                ],
            ],
            [
                "type": "list",
                "listType": "number",
                "tag": "ol",
                "start": 1,
                "children": [
                    ["type": "listitem", "value": 1, "children": [makeText("分辨率范围：手机端、平板、桌面端；")]],
                    ["type": "listitem", "value": 2, "children": [makeText("排查范围：各页面及弹窗打开后的适配效果；")]],
                    ["type": "listitem", "value": 3, "children": [makeText("输出要求：列出疑似问题的地方。")]],
                ],
            ],
        ],
    ]
    let html = "<meta charset='utf-8'><p><span data-lexical-beautiful-mention=\\"true\\" data-lexical-beautiful-mention-trigger=\\"/\\" data-lexical-beautiful-mention-value=\\"contextScopeItemMention\\">[ego-browser](slashCommand;ego-browser)</span> <a href=\\"http://localhost:3000/\\">http://localhost:3000/</a> 请排查整个用户端站点的 UI 适配情况：</p>"
    let pb = makePasteboard(lexicalObj: lexical, html: html)
    defer { pb.releaseGlobally() }

    guard let snap = RichTextCodec.extractLexicalSnapshot(from: pb) else {
        expect(false, "场景 1 应返回包含 /ego-browser 芯片的快照")
        exit(1)
    }
    expect(snap.placeholderOrder == ["[[CHIP_1]]"], "仅应冻结 1 个 mention 芯片，实际: \\(snap.placeholderOrder)")
    expect(snap.placeholderToDisplayLabel["[[CHIP_1]]"] == "/ego-browser", "芯片标签应为 /ego-browser")
    expect(snap.usesParagraphWrapper, "包含 paragraph 与 list 时 usesParagraphWrapper 必须为 true")
    expect(!snap.readableOriginal.contains("[chip]"), "展开原文不应含 [chip]，实际: \\(snap.readableOriginal)")
    expect(snap.tokenizedDraft.contains("http://localhost:3000/"), "tokenizedDraft 应保留真实 URL")
    expect(snap.tokenizedDraft.contains("1. 分辨率范围：手机端、平板、桌面端；"), "tokenizedDraft 应保留列表第 1 项")

    // 验证有序列表 + 嵌套无序列表回填为原生 Lexical list/listitem 节点
    let optimized = "[[CHIP_1]] http://localhost:3000/ 请全面排查 UI 适配：\\n1. 覆盖手机/平板/桌面；\\n  - 含大屏桌面端\\n2. 检查页面与弹窗。"
    guard let rebuilt = snap.buildPasteboardPayload(fromOptimizedText: optimized) else {
        expect(false, "重建富文本剪贴板载荷失败")
        exit(1)
    }
    let root = decodeLexicalRoot(from: rebuilt)
    let nodes = (root["nodes"] as? [[String: Any]]) ?? []
    expect(nodes.count == 2, "重建顶层应为 [paragraph, list] 共 2 个块，实际: \\(nodes.count)")
    expect((nodes[0]["type"] as? String) == "paragraph", "顶层第 1 块应为 paragraph")
    expect((nodes[1]["type"] as? String) == "list", "顶层第 2 块应为原生 list 节点")
    expect((nodes[1]["listType"] as? String) == "number", "列表类型应为 number")
    expect((nodes[1]["tag"] as? String) == "ol", "有序列表 tag 应为 ol")
    let listChildren = (nodes[1]["children"] as? [[String: Any]]) ?? []
    expect(listChildren.count == 3, "有序列表含 2 个常规项 + 1 个嵌套列表包装项，实际: \\(listChildren.count)")
    let nestedChildren = (listChildren[1]["children"] as? [[String: Any]]) ?? []
    expect((nestedChildren.first?["type"] as? String) == "list", "第 2 项应包裹嵌套 ul list 节点")
    expect((nestedChildren.first?["listType"] as? String) == "bullet", "嵌套子列表应为 bullet")
    expect(rebuilt.htmlString.contains("<ol>"), "重建 HTML 应含 <ol>")
    expect(rebuilt.htmlString.contains("<ul><li>"), "重建 HTML 应含嵌套 <ul><li>")
    expect(rebuilt.htmlString.contains("data-lexical-beautiful-mention=\\"true\\""), "重建 HTML 应保留原始胶囊 span")
    expect(rebuilt.plainText.contains("[ego-browser](slashCommand;ego-browser)"), "纯文本应保留原生芯片标记")
}

// 场景 2：仅含普通 URL 与有序列表（无 mention/代码/自定义链接）时返回 nil，且纯文本列表回填能生成原生 list 载荷
do {
    let lexical: [String: Any] = [
        "namespace": "Input",
        "nodes": [
            [
                "type": "paragraph",
                "children": [
                    ["type": "autolink", "url": "http://localhost:3000/", "children": [makeText("http://localhost:3000/")]],
                    makeText(" 检查页面"),
                ],
            ],
            [
                "type": "list",
                "listType": "bullet",
                "tag": "ul",
                "children": [
                    ["type": "listitem", "value": 1, "children": [makeText("移动端")]],
                ],
            ],
        ],
    ]
    let pb = makePasteboard(lexicalObj: lexical)
    defer { pb.releaseGlobally() }
    expect(RichTextCodec.extractLexicalSnapshot(from: pb) == nil, "无受保护富文本节点时应返回 nil")

    expect(RichTextCodec.buildStructuredListPayloadIfNeeded(from: "只是一段普通文字\\n第二行") == nil, "不含列表的纯文本不应生成富文本载荷")
    guard let listPayload = RichTextCodec.buildStructuredListPayloadIfNeeded(from: "请排查以下要点：\\n- 手机端\\n- 桌面端\\n  1. 1440p\\n  2. 4K") else {
        expect(false, "含列表的纯文本应生成原生 Lexical 列表载荷")
        exit(1)
    }
    let root = decodeLexicalRoot(from: listPayload)
    let nodes = (root["nodes"] as? [[String: Any]]) ?? []
    expect(nodes.count == 2, "纯文本列表重建应为 [paragraph, list]，实际: \\(nodes.count)")
    expect((nodes[1]["type"] as? String) == "list" && (nodes[1]["listType"] as? String) == "bullet", "第 2 块应为原生无序 list")
    expect(listPayload.htmlString.contains("<ul><li>") && listPayload.htmlString.contains("<ol><li>"), "HTML 应同步生成 <ul> 与嵌套 <ol>")
}

// 场景 3：硬冻结代码块、行内代码与自定义锚文本超链接，且不打乱前后 mention 芯片的 HTML span 对齐
do {
    let codeNode: [String: Any] = [
        "type": "code",
        "language": "ts",
        "direction": "ltr",
        "format": "",
        "indent": 0,
        "version": 1,
        "children": [
            ["type": "code-highlight", "text": "const x = 1;", "version": 1],
            ["type": "linebreak", "version": 1],
            ["type": "code-highlight", "text": "console.log(x);", "version": 1],
        ],
    ]
    let customLinkNode: [String: Any] = [
        "type": "link",
        "url": "https://docs.example.com/guide",
        "rel": "noreferrer",
        "target": "_blank",
        "children": [makeText("官方文档")],
        "version": 1,
    ]
    let lexical: [String: Any] = [
        "namespace": "Input",
        "nodes": [
            [
                "type": "paragraph",
                "children": [
                    makeSlashMention("grill-me"),
                    makeText(" 执行 "),
                    makeText("npm run build", format: 16),
                    makeText(" 参考 "),
                    customLinkNode,
                    makeText(" 与 "),
                    ["type": "link", "url": "http://localhost:8080/", "children": [makeText("localhost:8080")]],
                ],
            ],
            codeNode,
            [
                "type": "list",
                "listType": "number",
                "tag": "ol",
                "start": 1,
                "children": [
                    [
                        "type": "listitem",
                        "value": 1,
                        "children": [makeFileMention("App.tsx"), makeText(" 检查报错")],
                    ],
                ],
            ],
        ],
    ]
    let span1 = "<span data-lexical-beautiful-mention=\\"true\\">[grill-me](slashCommand;grill-me)</span>"
    let span2 = "<span data-lexical-beautiful-mention=\\"true\\">[App.tsx](file;file:///repo/src/App.tsx)</span>"
    let pb = makePasteboard(lexicalObj: lexical, html: "<meta charset='utf-8'><p>\\(span1)</p><p>\\(span2)</p>")
    defer { pb.releaseGlobally() }

    guard let snap = RichTextCodec.extractLexicalSnapshot(from: pb) else {
        expect(false, "场景 3 应返回快照")
        exit(1)
    }
    // 顺序：CHIP_1=/grill-me, CHIP_2=\`npm run build\`, CHIP_3=[官方文档](...), CHIP_4=code block, CHIP_5=@App.tsx
    expect(snap.placeholderOrder == ["[[CHIP_1]]", "[[CHIP_2]]", "[[CHIP_3]]", "[[CHIP_4]]", "[[CHIP_5]]"], "应冻结 5 个受保护富文本节点，实际: \\(snap.placeholderOrder)")
    expect(snap.placeholderToDisplayLabel["[[CHIP_1]]"] == "/grill-me", "CHIP_1 应为 /grill-me")
    expect(snap.placeholderToDisplayLabel["[[CHIP_2]]"] == "\`npm run build\`", "CHIP_2 应展示行内代码")
    expect(snap.placeholderToDisplayLabel["[[CHIP_3]]"] == "[官方文档](https://docs.example.com/guide)", "CHIP_3 应展示自定义链接")
    expect(snap.placeholderToDisplayLabel["[[CHIP_4]]"] == "\`\`\`ts\\nconst x = 1;\\nconsole.log(x);\\n\`\`\`", "CHIP_4 应展示完整围栏代码块")
    expect(snap.placeholderToDisplayLabel["[[CHIP_5]]"] == "@App.tsx", "CHIP_5 应为 @App.tsx")
    expect(snap.placeholderToHtmlSpan["[[CHIP_1]]"] == span1, "CHIP_1 mention HTML 不应错位")
    expect(snap.placeholderToHtmlSpan["[[CHIP_5]]"] == span2, "CHIP_5 mention HTML 不应被中间代码/链接节点错位")
    expect(snap.tokenizedDraft.contains("与 localhost:8080"), "域名一致的 link 不应被冻结")
    expect(!snap.readableOriginal.contains("[chip]"), "展开原文绝不应含 [chip]")
    if let chipsJson = snap.chipsJsonString() {
        expect(!chipsJson.contains("\\n"), "chipsJsonString 应为单行紧凑提示")
    } else {
        expect(false, "chipsJsonString 不应为 nil")
    }

    // 验证优化后回填：代码块回到顶层（不嵌进 paragraph），行内代码保持 format=16，自定义 link 保持 url，列表项以芯片开头也正确还原为原生 listitem
    let optimized = "[[CHIP_1]] 请先运行 [[CHIP_2]]，对照 [[CHIP_3]] 与 localhost:8080 排查：\\n[[CHIP_4]]\\n1. [[CHIP_5]] 定位报错原因"
    guard let rebuilt = snap.buildPasteboardPayload(fromOptimizedText: optimized) else {
        expect(false, "场景 3 重建剪贴板载荷失败")
        exit(1)
    }
    let root = decodeLexicalRoot(from: rebuilt)
    let nodes = (root["nodes"] as? [[String: Any]]) ?? []
    expect(nodes.count == 3, "重建顶层应为 [paragraph, code, list] 共 3 块（代码块前后不产生多余空段），实际: \\(nodes.count)")
    expect((nodes[0]["type"] as? String) == "paragraph", "第 1 块应为 paragraph")
    expect((nodes[1]["type"] as? String) == "code" && (nodes[1]["language"] as? String) == "ts", "第 2 块应原样还原为顶层 ts code 节点")
    expect((nodes[2]["type"] as? String) == "list" && (nodes[2]["listType"] as? String) == "number", "第 3 块应为原生有序 list")

    let p0Children = (nodes[0]["children"] as? [[String: Any]]) ?? []
    let hasInlineCode = p0Children.contains { ($0["type"] as? String) == "text" && ($0["format"] as? Int) == 16 && ($0["text"] as? String) == "npm run build" }
    let hasCustomLink = p0Children.contains { ($0["type"] as? String) == "link" && ($0["url"] as? String) == "https://docs.example.com/guide" }
    expect(hasInlineCode, "段落内应原样保留 format=16 行内代码节点")
    expect(hasCustomLink, "段落内应原样保留自定义 link 节点")

    let liChildren = (((nodes[2]["children"] as? [[String: Any]])?.first)?["children"] as? [[String: Any]]) ?? []
    expect((liChildren.first?["type"] as? String) == "custom-beautifulMention", "以芯片开头的列表项应原样保留 mention 芯片")
    expect(rebuilt.htmlString.contains("<pre><code>const x = 1;"), "HTML 应保留代码块 <pre><code>")
    expect(rebuilt.htmlString.contains("<code>npm run build</code>"), "HTML 应保留行内代码 <code>")
    expect(rebuilt.htmlString.contains("<a href=\\"https://docs.example.com/guide\\">官方文档</a>"), "HTML 应保留自定义链接 <a>")
}

// 场景 4：段内局部选区（无块级包裹）含 autolink 与 mention 芯片时 usesParagraphWrapper 保持 false
do {
    let lexical: [String: Any] = [
        "namespace": "Input",
        "nodes": [
            makeSlashMention("ego-browser"),
            makeText(" "),
            ["type": "autolink", "url": "http://localhost:3000/", "children": [makeText("http://localhost:3000/")]],
            makeText(" 检查"),
        ],
    ]
    let pb = makePasteboard(lexicalObj: lexical)
    defer { pb.releaseGlobally() }
    guard let snap = RichTextCodec.extractLexicalSnapshot(from: pb) else {
        expect(false, "场景 4 应返回快照")
        exit(1)
    }
    expect(!snap.usesParagraphWrapper, "段内局部选区 usesParagraphWrapper 应为 false")
    expect(snap.tokenizedDraft == "[[CHIP_1]] http://localhost:3000/ 检查", "段内局部选区文本不匹配: \\(snap.tokenizedDraft)")
}

// 场景 5：列表恢复边界（孤立前缀、年份数字 2026.、非 1 起步序号、同级切换 ol/ul/check、Tab+空格三级嵌套）
do {
    let nonListText = "- \\n1. \\n- [ ] \\n2026. 年度规划"
    expect(
        RichTextCodec.buildStructuredListPayloadIfNeeded(from: nonListText) == nil,
        "孤立列表前缀与超范围年份 2026. 不得误判为原生列表"
    )

    let mixedLists = [
        "3. 第三步",
        "4. 第四步",
        "- 无序项",
        "- [x] 已完成",
        "- [ ] 未完成",
        "\\t- 二级缩进（Tab）",
        "    1. 三级有序（4 空格）",
    ].joined(separator: "\\n")
    guard let payload = RichTextCodec.buildStructuredListPayloadIfNeeded(from: mixedLists) else {
        expect(false, "混合列表应生成原生 Lexical 载荷")
        exit(1)
    }
    let root = decodeLexicalRoot(from: payload)
    let nodes = (root["nodes"] as? [[String: Any]]) ?? []
    expect(nodes.count == 3, "同级切换 ol -> ul -> check 应拆为 3 个顶层 list，实际: \\(nodes.count)")
    expect((nodes[0]["listType"] as? String) == "number" && (nodes[0]["start"] as? Int) == 3, "首列表应从 3 开始")
    expect(payload.htmlString.contains("<ol start=\\"3\\">"), "HTML 应保留 start=3 属性")
    expect((nodes[1]["listType"] as? String) == "bullet", "第 2 个列表应为 bullet")
    expect((nodes[2]["listType"] as? String) == "check", "第 3 个列表应为 check")
    let checkChildren = (nodes[2]["children"] as? [[String: Any]]) ?? []
    expect(checkChildren.count == 3, "check 列表应含 2 个待办项 + 1 个嵌套子列表包装项，实际: \\(checkChildren.count)")
    expect((checkChildren[0]["checked"] as? Bool) == true, "第一条待办 checked 应为 true")
    expect((checkChildren[1]["checked"] as? Bool) == false, "第二条待办 checked 应为 false")
    expect(payload.htmlString.contains("aria-checked=\\"true\\"") && payload.htmlString.contains("aria-checked=\\"false\\""), "HTML 应输出 aria-checked 状态")
    let lvl1List = ((checkChildren[2]["children"] as? [[String: Any]])?.first) ?? [:]
    expect((lvl1List["listType"] as? String) == "bullet", "二级 Tab 缩进应为 bullet 子列表")
    let lvl1Children = (lvl1List["children"] as? [[String: Any]]) ?? []
    let lvl2Wrapper = lvl1Children.last ?? [:]
    let lvl2List = ((lvl2Wrapper["children"] as? [[String: Any]])?.first) ?? [:]
    expect((lvl2List["listType"] as? String) == "number", "三级 4 空格缩进应为 number 子列表")
}

// 场景 6：代码块边界（空代码块、模型把代码块拼在正文同一行、HTML 特殊字符转义、丢失代码块占位符拦截）
do {
    let htmlSpecialCode: [String: Any] = [
        "type": "code",
        "language": "html",
        "children": [
            ["type": "code-highlight", "text": "<script>alert(\\"&\\")</script>", "version": 1],
        ],
        "version": 1,
    ]
    let emptyCode: [String: Any] = [
        "type": "code",
        "language": "",
        "children": [],
        "version": 1,
    ]
    let lexical: [String: Any] = [
        "namespace": "Input",
        "nodes": [
            ["type": "paragraph", "children": [makeText("检查代码：")]],
            htmlSpecialCode,
            emptyCode,
        ],
    ]
    let pb = makePasteboard(lexicalObj: lexical)
    defer { pb.releaseGlobally() }
    guard let snap = RichTextCodec.extractLexicalSnapshot(from: pb) else {
        expect(false, "场景 6 应冻结 2 个代码块")
        exit(1)
    }
    expect(snap.placeholderOrder == ["[[CHIP_1]]", "[[CHIP_2]]"], "含空代码块时也应完整冻结 2 个节点")

    // 模型丢弃 CHIP_2 时必须返回 nil 拦截
    expect(snap.buildPasteboardPayload(fromOptimizedText: "检查代码：\\n[[CHIP_1]]") == nil, "丢失代码块占位符时必须拒绝重建")

    // 模型把代码块与前后文字写在同一行时，必须安全拆为顶层块，绝不嵌套进 paragraph
    guard let rebuilt = snap.buildPasteboardPayload(fromOptimizedText: "前文 [[CHIP_1]] 后文\\n[[CHIP_2]]") else {
        expect(false, "同行代码块安全拆分重建失败")
        exit(1)
    }
    let root = decodeLexicalRoot(from: rebuilt)
    let nodes = (root["nodes"] as? [[String: Any]]) ?? []
    expect(nodes.count == 4, "应安全拆为 [paragraph, code, paragraph, code] 共 4 个顶层块，实际: \\(nodes.count)")
    expect((nodes[0]["type"] as? String) == "paragraph", "第 1 块应为 paragraph")
    expect((nodes[1]["type"] as? String) == "code", "第 2 块应为顶层 code")
    expect((nodes[2]["type"] as? String) == "paragraph", "第 3 块应为 paragraph")
    expect((nodes[3]["type"] as? String) == "code", "第 4 块应为顶层空 code")
    expect(rebuilt.htmlString.contains("&lt;script&gt;alert(&quot;&amp;&quot;)&lt;/script&gt;"), "代码块 HTML 必须转义特殊字符")
}

// 场景 7：链接与行内样式边界（空 autolink 回退 url、www/协议差异同址不冻结、非 http 协议不冻结、link 内含芯片不吞并、加粗不冻结/加粗+代码冻结/纯空白代码不冻结、超深嵌套防栈溢出）
do {
    // 构造 40 层嵌套 wrapper 测试最大深度保护
    var deepNode: [String: Any] = makeText("底部文字")
    for _ in 0..<40 {
        deepNode = ["type": "mark", "children": [deepNode], "version": 1]
    }
    let lexical: [String: Any] = [
        "namespace": "Input",
        "nodes": [
            [
                "type": "paragraph",
                "children": [
                    ["type": "autolink", "url": "https://fallback.example.com", "children": []],
                    makeText(" "),
                    ["type": "link", "url": "https://example.com/", "children": [makeText("www.example.com")]],
                    makeText(" "),
                    ["type": "link", "url": "mailto:dev@example.com", "children": [makeText("联系邮箱")]],
                    makeText(" "),
                    ["type": "link", "url": "https://docs.example.com/a", "children": [makeSlashMention("commit"), makeText(" 指南")]],
                    makeText(" "),
                    makeText("加粗普通文案", format: 1),
                    makeText(" "),
                    makeText("boldCode()", format: 17),
                    makeText("   ", format: 16),
                    deepNode,
                ],
            ],
        ],
    ]
    let pb = makePasteboard(lexicalObj: lexical)
    defer { pb.releaseGlobally() }
    guard let snap = RichTextCodec.extractLexicalSnapshot(from: pb) else {
        expect(false, "场景 7 应返回快照")
        exit(1)
    }
    // 仅 /commit 与 boldCode() 被冻结；www.example.com / mailto / 加粗普通文案 / 纯空白代码 均不冻结
    expect(snap.placeholderOrder == ["[[CHIP_1]]", "[[CHIP_2]]"], "场景 7 仅应冻结 /commit 与 boldCode()，实际: \\(snap.placeholderOrder) -> \\(snap.placeholderToDisplayLabel)")
    expect(snap.placeholderToDisplayLabel["[[CHIP_1]]"] == "/commit", "link 内嵌 mention 芯片不应被吞并")
    expect(snap.placeholderToDisplayLabel["[[CHIP_2]]"] == "\`boldCode()\`", "format=17(加粗+行内代码) 应冻结保留")
    expect(snap.tokenizedDraft.contains("https://fallback.example.com"), "空 children 的 autolink 应回退到 url")
    expect(snap.tokenizedDraft.contains("www.example.com"), "仅差 www/协议/斜杠的 link 应展开为纯文本")
    expect(snap.tokenizedDraft.contains("联系邮箱"), "mailto 非 http(s) 链接不冻结")
    expect(snap.tokenizedDraft.contains("加粗普通文案"), "普通加粗文本不得冻结，允许润色")

    guard let rebuilt = snap.buildPasteboardPayload(fromOptimizedText: snap.tokenizedDraft) else {
        expect(false, "场景 7 原样回填失败")
        exit(1)
    }
    let root = decodeLexicalRoot(from: rebuilt)
    let p0 = ((root["nodes"] as? [[String: Any]])?.first?["children"] as? [[String: Any]]) ?? []
    let hasBoldCode = p0.contains { ($0["type"] as? String) == "text" && ($0["format"] as? Int) == 17 && ($0["text"] as? String) == "boldCode()" }
    expect(hasBoldCode, "回填后应原样保留 format=17 的行内代码节点")
}

print("ALL_OK")
`;

    const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'rich-text-codec-test-'));
    const driverPath = path.join(tmpDir, 'main.swift');
    const binPath = path.join(tmpDir, 'driver');
    try {
      fs.writeFileSync(driverPath, driverCode, 'utf8');
      const compile = spawnSync(
        'swiftc',
        ['-framework', 'Cocoa', codecPath, driverPath, '-o', binPath],
        { encoding: 'utf8' },
      );
      assert.equal(compile.status, 0, `swiftc 编译失败:\n${compile.stderr}`);
      const run = spawnSync(binPath, [], { encoding: 'utf8' });
      assert.equal(run.status, 0, `Swift 断言失败:\nstdout=${run.stdout}\nstderr=${run.stderr}`);
      assert.match(run.stdout, /ALL_OK/);
    } finally {
      fs.rmSync(tmpDir, { recursive: true, force: true });
    }
  },
);
