import Foundation

/// 纯 Foundation 的 Markdown → 自包含安全 HTML 渲染器（零外部资源、零 UI 依赖）。
/// 支持 ATX 标题、GFM 表格（含对齐）、围栏代码块、引用块、无序/有序列表、分隔线、
/// 行内代码、粗体、斜体、删除线与链接，严格转义 HTML 防御 XSS。
public enum MarkdownHTMLRenderer {
    public static func renderDocument(markdown: String, isDark: Bool) -> String {
        let bodyHTML = renderBody(markdown: markdown)
        let bg = isDark ? "#131411" : "#FCF9F4"
        let surface = isDark ? "#1C1C19" : "#F6F3EE"
        let codeBg = isDark ? "#20201D" : "#F0EDE9"
        let text = isDark ? "#E5E2DD" : "#1C1C19"
        let muted = isDark ? "#C4B7AF" : "#59413A"
        let border = isDark ? "#3B3833" : "#E6DFD5"
        let accent = isDark ? "#FFB59D" : "#C2410C"
        let tableHeaderBg = isDark ? "#252420" : "#EFEBE3"

        return """
        <!doctype html>
        <html lang="zh-CN">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1.0">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; img-src data:;">
        <style>
          :root { color-scheme: \(isDark ? "dark" : "light"); }
          * { box-sizing: border-box; }
          body {
            margin: 0;
            padding: 20px 22px 40px;
            background: \(bg);
            color: \(text);
            font-family: -apple-system, BlinkMacSystemFont, "PingFang SC", "Helvetica Neue", sans-serif;
            font-size: 14.5px;
            line-height: 1.72;
            word-wrap: break-word;
            -webkit-font-smoothing: antialiased;
          }
          h1, h2, h3, h4, h5, h6 {
            margin: 1.25em 0 0.55em;
            line-height: 1.35;
            font-weight: 650;
            color: \(text);
          }
          h1 { font-size: 1.55em; padding-bottom: 0.3em; border-bottom: 1px solid \(border); }
          h2 { font-size: 1.3em; padding-bottom: 0.22em; border-bottom: 1px solid \(border); }
          h3 { font-size: 1.12em; }
          h4 { font-size: 1.02em; }
          body > :first-child { margin-top: 0; }
          p { margin: 0.7em 0; }
          a { color: \(accent); text-decoration: none; border-bottom: 1px dashed \(accent); }
          hr { border: 0; border-top: 1px solid \(border); margin: 1.4em 0; }
          blockquote {
            margin: 0.9em 0;
            padding: 0.6em 1em;
            background: \(surface);
            border-left: 3px solid \(accent);
            border-radius: 0 8px 8px 0;
            color: \(muted);
          }
          blockquote p { margin: 0.3em 0; }
          ul, ol { margin: 0.65em 0; padding-left: 1.5em; }
          li { margin: 0.28em 0; }
          code {
            font-family: ui-monospace, SFMono-Regular, Menlo, Monaco, Consolas, monospace;
            font-size: 0.88em;
            background: \(codeBg);
            padding: 0.14em 0.38em;
            border-radius: 5px;
            color: \(accent);
          }
          pre {
            margin: 0.9em 0;
            padding: 12px 14px;
            background: \(codeBg);
            border: 1px solid \(border);
            border-radius: 10px;
            overflow-x: auto;
            line-height: 1.55;
          }
          pre code {
            background: transparent;
            padding: 0;
            border-radius: 0;
            color: \(text);
            font-size: 12.8px;
          }
          .table-wrap {
            width: 100%;
            overflow-x: auto;
            margin: 0.95em 0;
            border: 1px solid \(border);
            border-radius: 10px;
            background: \(surface);
          }
          table {
            width: 100%;
            border-collapse: collapse;
            font-size: 13.5px;
            min-width: 320px;
          }
          th, td {
            padding: 9px 12px;
            border-bottom: 1px solid \(border);
            border-right: 1px solid \(border);
            vertical-align: top;
          }
          th:last-child, td:last-child { border-right: none; }
          tr:last-child td { border-bottom: none; }
          thead th {
            background: \(tableHeaderBg);
            font-weight: 600;
            text-align: left;
            white-space: nowrap;
          }
          del { opacity: 0.65; }
        </style>
        </head>
        <body>
        \(bodyHTML)
        </body>
        </html>
        """
    }

    public static func renderBody(markdown: String) -> String {
        let normalized = markdown
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.components(separatedBy: "\n")
        var out: [String] = []
        var i = 0

        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            // 空行跳过
            if trimmed.isEmpty {
                i += 1
                continue
            }

            // 围栏代码块 ```
            if trimmed.hasPrefix("```") {
                let lang = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                var codeLines: [String] = []
                i += 1
                while i < lines.count {
                    let candidate = lines[i]
                    if candidate.trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                        i += 1
                        break
                    }
                    codeLines.append(candidate)
                    i += 1
                }
                let escapedCode = escapeHTML(codeLines.joined(separator: "\n"))
                let classAttr = lang.isEmpty ? "" : " class=\"language-\(escapeHTML(sanitizeIdentifier(lang)))\""
                out.append("<pre><code\(classAttr)>\(escapedCode)</code></pre>")
                continue
            }

            // 分隔线 --- / *** / ___
            if isHorizontalRule(trimmed) {
                out.append("<hr>")
                i += 1
                continue
            }

            // ATX 标题 # - ######
            if let heading = parseHeading(trimmed) {
                out.append("<h\(heading.level)>\(renderInline(heading.text))</h\(heading.level)>")
                i += 1
                continue
            }

            // GFM 表格（表头行 + 分隔行）
            if i + 1 < lines.count,
               line.contains("|"),
               let alignments = parseTableSeparator(lines[i + 1]) {
                let headerCells = splitTableRow(line)
                var thead = "<thead><tr>"
                for (col, cell) in headerCells.enumerated() {
                    let alignStyle = col < alignments.count ? alignments[col].cssStyle : ""
                    thead += "<th\(alignStyle)>\(renderInline(cell))</th>"
                }
                thead += "</tr></thead>"
                i += 2

                var tbodyRows: [String] = []
                while i < lines.count {
                    let rowLine = lines[i]
                    let rowTrimmed = rowLine.trimmingCharacters(in: .whitespaces)
                    if rowTrimmed.isEmpty || !rowLine.contains("|") {
                        break
                    }
                    let cells = splitTableRow(rowLine)
                    var rowHTML = "<tr>"
                    let colCount = max(headerCells.count, cells.count)
                    for col in 0..<colCount {
                        let cellText = col < cells.count ? cells[col] : ""
                        let alignStyle = col < alignments.count ? alignments[col].cssStyle : ""
                        rowHTML += "<td\(alignStyle)>\(renderInline(cellText))</td>"
                    }
                    rowHTML += "</tr>"
                    tbodyRows.append(rowHTML)
                    i += 1
                }
                let tbody = tbodyRows.isEmpty ? "" : "<tbody>\(tbodyRows.joined())</tbody>"
                out.append("<div class=\"table-wrap\"><table>\(thead)\(tbody)</table></div>")
                continue
            }

            // 引用块 >
            if trimmed.hasPrefix(">") {
                var quoteLines: [String] = []
                while i < lines.count {
                    let qt = lines[i].trimmingCharacters(in: .whitespaces)
                    if qt.hasPrefix(">") {
                        var inner = String(qt.dropFirst())
                        if inner.hasPrefix(" ") { inner.removeFirst() }
                        quoteLines.append(inner)
                        i += 1
                    } else if qt.isEmpty {
                        break
                    } else {
                        break
                    }
                }
                let innerHTML = renderBody(markdown: quoteLines.joined(separator: "\n"))
                out.append("<blockquote>\(innerHTML)</blockquote>")
                continue
            }

            // 无序列表 - / * / +
            if let firstItem = parseUnorderedListItem(trimmed) {
                var items: [String] = [firstItem]
                i += 1
                while i < lines.count {
                    let nextTrimmed = lines[i].trimmingCharacters(in: .whitespaces)
                    if let item = parseUnorderedListItem(nextTrimmed) {
                        items.append(item)
                        i += 1
                    } else {
                        break
                    }
                }
                let liHTML = items.map { "<li>\(renderInline($0))</li>" }.joined()
                out.append("<ul>\(liHTML)</ul>")
                continue
            }

            // 有序列表 1.
            if let firstItem = parseOrderedListItem(trimmed) {
                var items: [String] = [firstItem]
                i += 1
                while i < lines.count {
                    let nextTrimmed = lines[i].trimmingCharacters(in: .whitespaces)
                    if let item = parseOrderedListItem(nextTrimmed) {
                        items.append(item)
                        i += 1
                    } else {
                        break
                    }
                }
                let liHTML = items.map { "<li>\(renderInline($0))</li>" }.joined()
                out.append("<ol>\(liHTML)</ol>")
                continue
            }

            // 普通段落（合并相邻非块级行）
            var paraLines: [String] = [trimmed]
            i += 1
            while i < lines.count {
                let nextLine = lines[i]
                let nextTrimmed = nextLine.trimmingCharacters(in: .whitespaces)
                if nextTrimmed.isEmpty
                    || nextTrimmed.hasPrefix("```")
                    || nextTrimmed.hasPrefix(">")
                    || isHorizontalRule(nextTrimmed)
                    || parseHeading(nextTrimmed) != nil
                    || parseUnorderedListItem(nextTrimmed) != nil
                    || parseOrderedListItem(nextTrimmed) != nil
                    || (i + 1 < lines.count && nextLine.contains("|") && parseTableSeparator(lines[i + 1]) != nil) {
                    break
                }
                paraLines.append(nextTrimmed)
                i += 1
            }
            out.append("<p>\(renderInline(paraLines.joined(separator: " ")))</p>")
        }

        return out.joined(separator: "\n")
    }

    // MARK: - 块级解析辅助

    private static func parseHeading(_ trimmed: String) -> (level: Int, text: String)? {
        var count = 0
        for ch in trimmed {
            if ch == "#" {
                count += 1
            } else {
                break
            }
        }
        guard (1...6).contains(count) else { return nil }
        let restIndex = trimmed.index(trimmed.startIndex, offsetBy: count)
        guard restIndex < trimmed.endIndex, trimmed[restIndex] == " " else { return nil }
        let text = trimmed[trimmed.index(after: restIndex)...]
            .trimmingCharacters(in: .whitespaces)
        return (count, text)
    }

    private static func isHorizontalRule(_ trimmed: String) -> Bool {
        let stripped = trimmed.filter { !$0.isWhitespace }
        guard stripped.count >= 3 else { return false }
        let chars = Set(stripped)
        return chars.count == 1 && (chars.contains("-") || chars.contains("*") || chars.contains("_"))
    }

    private static func parseUnorderedListItem(_ trimmed: String) -> String? {
        for prefix in ["- ", "* ", "+ "] {
            if trimmed.hasPrefix(prefix) {
                return String(trimmed.dropFirst(prefix.count))
            }
        }
        return nil
    }

    private static func parseOrderedListItem(_ trimmed: String) -> String? {
        var idx = trimmed.startIndex
        var digitCount = 0
        while idx < trimmed.endIndex, trimmed[idx].isNumber {
            digitCount += 1
            idx = trimmed.index(after: idx)
        }
        guard digitCount > 0, idx < trimmed.endIndex, trimmed[idx] == "." else { return nil }
        let afterDot = trimmed.index(after: idx)
        guard afterDot < trimmed.endIndex, trimmed[afterDot] == " " else { return nil }
        return String(trimmed[trimmed.index(after: afterDot)...])
    }

    private enum TableAlign {
        case left, center, right
        var cssStyle: String {
            switch self {
            case .left: return ""
            case .center: return " style=\"text-align:center\""
            case .right: return " style=\"text-align:right\""
            }
        }
    }

    private static func parseTableSeparator(_ line: String) -> [TableAlign]? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.contains("-") && trimmed.contains("|") else { return nil }
        let cells = splitTableRow(trimmed)
        guard !cells.isEmpty else { return nil }
        var alignments: [TableAlign] = []
        for raw in cells {
            let cell = raw.trimmingCharacters(in: .whitespaces)
            guard !cell.isEmpty else { return nil }
            let startsColon = cell.hasPrefix(":")
            let endsColon = cell.hasSuffix(":")
            let core = cell.trimmingCharacters(in: CharacterSet(charactersIn: ":"))
            guard core.count >= 1, core.allSatisfy({ $0 == "-" }) else { return nil }
            if startsColon && endsColon {
                alignments.append(.center)
            } else if endsColon {
                alignments.append(.right)
            } else {
                alignments.append(.left)
            }
        }
        return alignments
    }

    private static func splitTableRow(_ line: String) -> [String] {
        var trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("|") { trimmed.removeFirst() }
        if trimmed.hasSuffix("|") { trimmed.removeLast() }

        var cells: [String] = []
        var current = ""
        var inInlineCode = false
        let chars = Array(trimmed)
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            if ch == "\\" && i + 1 < chars.count && chars[i + 1] == "|" {
                current.append("|")
                i += 2
                continue
            }
            if ch == "`" {
                inInlineCode.toggle()
                current.append(ch)
            } else if ch == "|" && !inInlineCode {
                cells.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
            } else {
                current.append(ch)
            }
            i += 1
        }
        cells.append(current.trimmingCharacters(in: .whitespaces))
        return cells
    }

    // MARK: - 行内解析与转义（先保护行内代码，防止误解析和 XSS）

    private static func renderInline(_ raw: String) -> String {
        var codeTokens: [String] = []
        var shielded = ""
        let chars = Array(raw)
        var i = 0
        while i < chars.count {
            if chars[i] == "`" {
                var end = i + 1
                while end < chars.count && chars[end] != "`" {
                    end += 1
                }
                if end < chars.count {
                    let codeContent = String(chars[(i + 1)..<end])
                    let placeholder = "\u{E000}EC\(codeTokens.count)\u{E001}"
                    codeTokens.append("<code>\(escapeHTML(codeContent))</code>")
                    shielded += placeholder
                    i = end + 1
                    continue
                }
            }
            shielded.append(chars[i])
            i += 1
        }

        // 先对非代码文本完整做 HTML 转义，彻底防御 XSS
        var result = escapeHTML(shielded)

        // 链接 [text](url)（仅放行 http/https/mailto 协议）
        result = replaceRegex(
            in: result,
            pattern: #"\[([^\[\]]+)\]\(([^\s\)]+)\)"#
        ) { groups in
            guard groups.count == 3 else { return groups.first ?? "" }
            let label = groups[1]
            let rawURL = groups[2]
            let lower = rawURL.lowercased()
            let safe = lower.hasPrefix("https://") || lower.hasPrefix("http://") || lower.hasPrefix("mailto:")
            if safe {
                return "<a href=\"\(rawURL)\">\(label)</a>"
            }
            return label
        }

        // 粗体 **text**
        result = replaceRegex(in: result, pattern: #"\*\*([^\*]+)\*\*"#) { "<strong>\($0[1])</strong>" }
        // 删除线 ~~text~~
        result = replaceRegex(in: result, pattern: #"~~([^~]+)~~"#) { "<del>\($0[1])</del>" }
        // 斜体 *text*
        result = replaceRegex(in: result, pattern: #"(?<!\*)\*([^\*\n]+)\*(?!\*)"#) { "<em>\($0[1])</em>" }

        // 还原行内代码占位符
        for (idx, html) in codeTokens.enumerated() {
            result = result.replacingOccurrences(of: "\u{E000}EC\(idx)\u{E001}", with: html)
        }
        return result
    }

    private static func replaceRegex(
        in input: String,
        pattern: String,
        transform: ([String]) -> String
    ) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return input }
        let ns = input as NSString
        let matches = regex.matches(in: input, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return input }

        let mutable = NSMutableString(string: input)
        for match in matches.reversed() {
            var groups: [String] = []
            for g in 0..<match.numberOfRanges {
                let r = match.range(at: g)
                groups.append(r.location != NSNotFound ? ns.substring(with: r) : "")
            }
            mutable.replaceCharacters(in: match.range, with: transform(groups))
        }
        return mutable as String
    }

    private static func escapeHTML(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&#39;")
    }

    private static func sanitizeIdentifier(_ raw: String) -> String {
        String(raw.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" })
    }
}
