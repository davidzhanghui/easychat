import Foundation

/// 通讯录按首字母（中文取拼音首字母）分组的纯函数工具，无 UI 依赖。
public enum ContactIndex {
    public struct Section: Sendable, Equatable, Identifiable {
        public var id: String { key }
        public let key: String
        public let contacts: [ContactRecord]
    }

    /// 生成用于排序的拉丁化小写字符串（中文转拼音、去除声调与变音符号）。
    public static func sortKey(for name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let latin = trimmed.applyingTransform(.toLatin, reverse: false) ?? trimmed
        let plain = latin.applyingTransform(.stripDiacritics, reverse: false) ?? latin
        return plain.lowercased()
    }

    /// 返回 `A`~`Z` 分组键；非字母开头（数字、符号、表情、空名）统一归入 `#`。
    public static func sectionKey(for name: String) -> String {
        guard let first = sortKey(for: name).unicodeScalars.first,
              ("a"..."z").contains(first) else {
            return "#"
        }
        return String(first).uppercased()
    }

    /// 字母分组升序，`#` 固定排在最后；组内按拉丁化名称排序。
    public static func sections(for contacts: [ContactRecord]) -> [Section] {
        let grouped = Dictionary(grouping: contacts) { sectionKey(for: $0.displayName) }
        return grouped.keys
            .sorted { lhs, rhs in
                if lhs == "#" { return false }
                if rhs == "#" { return true }
                return lhs < rhs
            }
            .map { key in
                let sorted = (grouped[key] ?? []).sorted { a, b in
                    let ka = sortKey(for: a.displayName)
                    let kb = sortKey(for: b.displayName)
                    return ka == kb ? a.mailboxID < b.mailboxID : ka < kb
                }
                return Section(key: key, contacts: sorted)
            }
    }
}

/// 外观偏好：跟随系统 / 浅色 / 深色。
public enum AppearancePreference: String, CaseIterable, Sendable, Identifiable {
    case system
    case light
    case dark

    public var id: String { rawValue }

    public init(storageValue: String?) {
        self = storageValue.flatMap(AppearancePreference.init(rawValue:)) ?? .system
    }
}

/// 应用内语言偏好：跟随系统 / 简体中文 / English。
public enum LanguagePreference: String, CaseIterable, Sendable, Identifiable {
    case system
    case simplifiedChinese = "zh-Hans"
    case english = "en"

    public var id: String { rawValue }

    public init(storageValue: String?) {
        self = storageValue.flatMap(LanguagePreference.init(rawValue:)) ?? .system
    }

    /// `nil` 表示跟随系统语言。
    public var localeIdentifier: String? {
        self == .system ? nil : rawValue
    }
}
