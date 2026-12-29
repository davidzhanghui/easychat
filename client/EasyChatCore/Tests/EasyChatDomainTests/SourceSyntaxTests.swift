import EasyChatDomain
import XCTest

final class SourceSyntaxTests: XCTestCase {
    private func tokens(_ text: String, _ ext: String, _ kind: SourceSyntax.Kind) -> [String] {
        SourceSyntax.tokens(in: text, extension: ext)
            .filter { $0.kind == kind }
            .map { (text as NSString).substring(with: $0.range) }
    }

    func testJSONEscapesAndUnicodeRanges() {
        let text = #"{"标题":"😄\"test","n":-1.2e+2,"flag":true,"empty":null}"#
        XCTAssertEqual(tokens(text, "JSON", .key), [#""标题""#, #""n""#, #""flag""#, #""empty""#])
        XCTAssertEqual(tokens(text, "json", .string), [#""😄\"test""#])
        XCTAssertEqual(tokens(text, "json", .number), ["-1.2e+2"])
        XCTAssertEqual(tokens(text, "json", .literal), ["true", "null"])
    }

    func testMarkdownAndMarkup() {
        let markdown = "# 标题\n**强调** 与 `inline`\n- [链接](index.html)"
        XCTAssertEqual(tokens(markdown, "markdown", .keyword), ["# 标题", "-"])
        XCTAssertEqual(tokens(markdown, "md", .string), ["`inline`"])
        XCTAssertEqual(tokens(markdown, "md", .key), ["**强调**", "[链接](index.html)"])
        let html = #"<div id="内容"><!-- <tag> --></div>"#
        XCTAssertEqual(tokens(html, "htm", .keyword), ["<div", "</div"])
        XCTAssertEqual(tokens(html, "html", .key), ["id"])
        XCTAssertEqual(tokens(html, "html", .comment), ["<!-- <tag> -->"])
    }

    func testCodeCommentsAndStringsAreOpaque() {
        let code = #"let url = "https://example.test/true" // return false"#
        XCTAssertEqual(tokens(code, "swift", .keyword), ["let"])
        XCTAssertEqual(tokens(code, "swift", .comment), ["// return false"])
        XCTAssertEqual(tokens(code, "swift", .literal), [])
        XCTAssertEqual(tokens("def run(): # 注释", "py", .comment), ["# 注释"])
        XCTAssertEqual(tokens("SELECT 1 -- note", "sql", .keyword), ["SELECT"])
        for ext in ["java", "kt", "c", "cpp", "cs", "go", "rs", "js", "ts", "php", "rb", "sh"] {
            XCTAssertEqual(tokens("return 1", ext, .keyword), ["return"], ext)
        }
    }

    func testSafeFallbacks() {
        XCTAssertTrue(SourceSyntax.tokens(in: "return 1", extension: "txt").isEmpty)
        XCTAssertTrue(SourceSyntax.tokens(in: String(repeating: "let a = 1\n", count: 100_000), extension: "swift").isEmpty)
        XCTAssertTrue(SourceSyntax.tokens(in: String(repeating: "1,", count: 50_000), extension: "json").isEmpty)
    }
}
