import Foundation

/// 只返回原文中的 UTF-16 范围，供两端 TextKit 着色。未知类型或过于密集的源码保持纯文本。
public enum SourceSyntax {
    public enum Kind: Sendable { case keyword, key, string, number, literal, comment }

    public struct Token: Sendable {
        public let range: NSRange
        public let kind: Kind
    }

    private typealias Rule = (Kind, String)
    private static let codeExtensions: Set<String> = [
        "swift", "m", "mm", "h", "c", "cc", "cpp", "hpp", "cs", "java", "kt", "kts", "scala",
        "js", "mjs", "cjs", "jsx", "ts", "tsx", "go", "rs", "dart", "php", "py", "rb",
        "sh", "bash", "zsh", "sql", "lua",
    ]

    public static func supports(_ ext: String) -> Bool {
        rules(for: ext.lowercased()) != nil
    }

    public static func tokens(in text: String, extension ext: String) -> [Token] {
        guard !text.isEmpty, text.utf8.count <= 256 * 1024,
              let rules = rules(for: ext.lowercased()) else { return [] }
        // 各规则只用非捕获组，外层每组对应一个颜色。同一次扫描避免字符串、注释重复着色。
        let pattern = rules.map { "(\($0.1))" }.joined(separator: "|")
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .anchorsMatchLines) else { return [] }
        let deadline = ContinuousClock.now + .milliseconds(250)
        let range = NSRange(location: 0, length: text.utf16.count)
        var result: [Token] = []
        regex.enumerateMatches(in: text, options: .reportProgress, range: range) { match, flags, stop in
            if result.count >= 12_000 || Task.isCancelled || ContinuousClock.now >= deadline || flags.contains(.internalError) {
                result.removeAll()
                stop.pointee = true
                return
            }
            guard let match else { return }
            if let index = rules.indices.first(where: { match.range(at: $0 + 1).location != NSNotFound }) {
                result.append(Token(range: match.range, kind: rules[index].0))
            }
        }
        return result
    }

    private static func rules(for ext: String) -> [Rule]? {
        let quoted = #""(?:\\.|[^"\\\r\n])*""#
        let strings = quoted + #"|'(?:\\.|[^'\\\r\n])*'|`[^`\r\n]*`"#
        let number = #"-?\b(?:0[xX][0-9a-fA-F]+|\d+(?:\.\d+)?(?:[eE][+-]?\d+)?)\b"#
        let literals = #"\b(?:true|false|null|nil|undefined|True|False|None)\b"#
        let block = #"/\*[\s\S]*?(?:\*/|\z)"#
        switch ext {
        case "json", "jsonl", "jsonc":
            return [(.comment, block + #"|//.*"#), (.key, quoted + #"(?=\s*:)"#),
                    (.string, quoted), (.number, number), (.literal, literals)]
        case "md", "markdown", "mdown":
            return [
                (.string, #"^```[\s\S]*?(?:^```[^\r\n]*|\z)|`[^`\r\n]+`"#),
                (.keyword, #"^#{1,6}[ \t]+.*|^[ \t]*(?:[-*+>]|\d+\.)(?=[ \t])"#),
                (.key, #"\*\*[^*\r\n]+\*\*|__[^_\r\n]+__|!?\[[^\[\]\r\n]*\]\([^)()\r\n]*\)"#),
            ]
        case "html", "htm", "xml", "xhtml", "vue", "svg":
            return [(.comment, #"<!--[\s\S]*?(?:-->|\z)"#), (.keyword, #"</?[a-zA-Z][\w:.-]*|<!DOCTYPE"#),
                    (.key, #"\b[\w:.-]+(?=\s*=)"#), (.string, strings), (.literal, #"&[\w#]+;"#)]
        case "yaml", "yml", "toml", "ini", "properties":
            return [(.comment, #"#.*"#), (.key, #"\b[\w.-]+(?=[ \t]*[:=])"#),
                    (.string, strings), (.number, number), (.literal, literals)]
        case "css", "scss", "less":
            return [(.comment, block), (.string, strings), (.key, #"\b[\w-]+(?=\s*:)"#),
                    (.literal, #"#[0-9a-fA-F]{3,8}\b"#), (.number, number)]
        default:
            guard codeExtensions.contains(ext) else { return nil }
            let comments: String
            switch ext {
            case "py", "rb", "sh", "bash", "zsh": comments = #"#.*"#
            case "sql", "lua": comments = block + "|--.*"
            default: comments = block + "|//.*"
            }
            let keywords = ext == "sql"
                ? #"(?i:\b(?:select|insert|update|delete|into|values|from|where|join|on|left|right|inner|outer|as|and|or|not|in|is|null|by|group|order|limit|offset|having|create|drop|table|set|distinct|asc|desc|case|when|then|end)\b)"#
                : #"\b(?:abstract|actor|as|async|await|break|case|catch|class|const|continue|default|def|defer|do|elif|else|end|enum|export|extends|extension|final|finally|fn|for|from|func|fun|function|go|guard|if|implements|import|in|include|interface|is|let|local|match|mut|namespace|new|override|package|private|protected|protocol|pub|public|raise|return|self|static|struct|super|switch|this|throw|throws|trait|try|type|typealias|use|using|val|var|void|while|with|yield|then|fi|done|echo|int|bool|double|float|char|string|String|Int|Bool|Double)\b"#
            return [(.comment, comments), (.string, strings), (.literal, literals), (.number, number),
                    (.keyword, keywords), (.key, #"\b[a-zA-Z_]\w*(?=\s*\()"#)]
        }
    }
}
