import EasyChatDomain
import XCTest

final class EasyChatDomainTests: XCTestCase {
    func testHardLimitsMatchSpec() {
        XCTAssertEqual(EasyChatLimits.maxVideoBytes, 200 * 1024 * 1024)
        XCTAssertEqual(EasyChatLimits.maxNonVideoBytes, 50 * 1024 * 1024)
        XCTAssertEqual(EasyChatLimits.chunkSizeBytes, 10 * 1024 * 1024)
        XCTAssertEqual(EasyChatLimits.maxServerTTLSeconds, 48 * 60 * 60)
        XCTAssertEqual(EasyChatLimits.r2BucketName, "easychat")
        XCTAssertEqual(EasyChatLimits.libsignalVersion, "v0.110.0")
    }

    func testMediaQuotaBoundaries() throws {
        XCTAssertEqual(try validateMediaQuota(kind: .video, sizeBytes: 200 * 1024 * 1024), 20)
        XCTAssertEqual(try validateMediaQuota(kind: .document, sizeBytes: 50 * 1024 * 1024), 5)
        XCTAssertEqual(try validateMediaQuota(kind: .image, sizeBytes: 10 * 1024 * 1024 + 1), 2)
        XCTAssertEqual(try validateMediaQuota(kind: .audio, sizeBytes: 1), 1)

        XCTAssertThrowsError(try validateMediaQuota(kind: .video, sizeBytes: 200 * 1024 * 1024 + 1)) { err in
            XCTAssertEqual(
                err as? MediaQuotaError,
                .quotaExceeded(kind: .video, size: 200 * 1024 * 1024 + 1, maxAllowed: 200 * 1024 * 1024)
            )
        }
        XCTAssertThrowsError(try validateMediaQuota(kind: .document, sizeBytes: 50 * 1024 * 1024 + 1)) { err in
            XCTAssertEqual(
                err as? MediaQuotaError,
                .quotaExceeded(kind: .document, size: 50 * 1024 * 1024 + 1, maxAllowed: 50 * 1024 * 1024)
            )
        }
        XCTAssertThrowsError(try validateMediaQuota(kind: .image, sizeBytes: 0)) { err in
            XCTAssertEqual(err as? MediaQuotaError, .invalidSize(0))
        }
    }

    func testMarkdownHTMLRendererBlocksTablesCodeAndXSS() {
        let md = """
        # 代理配置报告

        - 第一项：使用 `http://127.0.0.1:1087`
        - 第二项：**加粗** 与 *斜体* 和 ~~删除~~

        1. 步骤一
        2. 步骤二

        > 引用说明 <script>alert(1)</script>

        | Agent | 配置 | 状态 |
        | :--- | :---: | ---: |
        | Codex | `respect_system_proxy = true` | 已生效 |

        ```bash
        echo "<tag>"
        ```

        [安全链接](https://example.com) [危险链接](javascript:alert(1))
        """

        let light = MarkdownHTMLRenderer.renderDocument(markdown: md, isDark: false)
        XCTAssertTrue(light.contains("<h1>代理配置报告</h1>"))
        XCTAssertTrue(light.contains("<code>http://127.0.0.1:1087</code>"))
        XCTAssertTrue(light.contains("<strong>加粗</strong>"))
        XCTAssertTrue(light.contains("<em>斜体</em>"))
        XCTAssertTrue(light.contains("<del>删除</del>"))
        XCTAssertTrue(light.contains("<ul><li>"))
        XCTAssertTrue(light.contains("<ol><li>"))
        XCTAssertTrue(light.contains("<blockquote>"))
        XCTAssertTrue(light.contains("<div class=\"table-wrap\"><table>"))
        XCTAssertTrue(light.contains("<th style=\"text-align:center\">配置</th>"))
        XCTAssertTrue(light.contains("<th style=\"text-align:right\">状态</th>"))
        XCTAssertTrue(light.contains("<code>respect_system_proxy = true</code>"))
        XCTAssertTrue(light.contains("<pre><code class=\"language-bash\">echo &quot;&lt;tag&gt;&quot;</code></pre>"))
        XCTAssertFalse(light.contains("<script>alert(1)</script>"))
        XCTAssertTrue(light.contains("&lt;script&gt;alert(1)&lt;/script&gt;"))
        XCTAssertTrue(light.contains("<a href=\"https://example.com\">安全链接</a>"))
        XCTAssertFalse(light.contains("javascript:alert(1)"))
        XCTAssertTrue(light.contains("#FCF9F4"))
        XCTAssertTrue(light.contains("Content-Security-Policy"))

        let dark = MarkdownHTMLRenderer.renderDocument(markdown: "# 暗黑", isDark: true)
        XCTAssertTrue(dark.contains("#131411"))
    }

    func testFormatByteSizeUsesKBMinimumAndIntegersAbove1KB() {
        XCTAssertEqual(formatByteSize(0), "0 KB")
        XCTAssertEqual(formatByteSize(-10), "0 KB")
        XCTAssertEqual(formatByteSize(54), "0.05 KB")
        XCTAssertEqual(formatByteSize(59), "0.06 KB")
        XCTAssertEqual(formatByteSize(144), "0.14 KB")
        XCTAssertEqual(formatByteSize(512), "0.50 KB")
        XCTAssertEqual(formatByteSize(1018), "0.99 KB")
        XCTAssertEqual(formatByteSize(1020), "1 KB")
        XCTAssertEqual(formatByteSize(1023), "1 KB")
        XCTAssertEqual(formatByteSize(1024), "1 KB")
        XCTAssertEqual(formatByteSize(165_888), "162 KB")
        XCTAssertEqual(formatByteSize(1024 * 1024 - 1), "1 MB")
        XCTAssertEqual(formatByteSize(1024 * 1024), "1 MB")
        XCTAssertEqual(formatByteSize(3_250_585), "3 MB")
        XCTAssertEqual(formatByteSize(200 * 1024 * 1024), "200 MB")
        XCTAssertEqual(formatByteSize(1024 * 1024 * 1024), "1 GB")
        XCTAssertEqual(formatByteSize(1_610_612_736), "2 GB")
    }
}
