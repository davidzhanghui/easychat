import Foundation

/// 从用户输入或二维码扫码结果中提取标准化的一次性配对连接码（`EC-XXXX-XXXX`）。
public enum PairingCodeParser {
    private static let pattern = #"EC-[0-9A-Z]{4}-[0-9A-Z]{4}"#

    public static func extractCode(from raw: String) -> String? {
        let upper = raw.uppercased()
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: upper, range: NSRange(upper.startIndex..., in: upper)),
              let range = Range(match.range, in: upper) else {
            return nil
        }
        return String(upper[range])
    }
}
