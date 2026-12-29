import EasyChatDomain
import Foundation

/// 按应用内选定语言解析对应的 `.lproj` Bundle（绕开 `String(localized:locale:)` 在未重启进程时不切换 Bundle 的限制）。
public func easyChatLocalizedBundle(for locale: Locale) -> Bundle {
    let rawID = locale.identifier.replacingOccurrences(of: "_", with: "-")
    var candidates: [String] = [rawID]
    if let langCode = locale.language.languageCode?.identifier {
        if langCode == "zh" {
            candidates.append("zh-Hans")
        } else {
            candidates.append(langCode)
        }
    }
    for id in candidates {
        if let path = Bundle.main.path(forResource: id, ofType: "lproj"),
           let bundle = Bundle(path: path) {
            return bundle
        }
    }
    return .main
}

/// 读取当前语言下的本地化字符串。
public func L(_ key: String, locale: Locale) -> String {
    let rawID = locale.identifier.replacingOccurrences(of: "_", with: "-")
    var candidates: [String] = [rawID]
    let langCode = locale.language.languageCode?.identifier
    if let langCode {
        candidates.append(langCode == "zh" ? "zh-Hans" : langCode)
    }
    for id in candidates {
        if let path = Bundle.main.path(forResource: id, ofType: "lproj"),
           let bundle = Bundle(path: path) {
            return bundle.localizedString(forKey: key, value: key, table: nil)
        }
    }
    // 请求中文且未找到对应 .lproj（如测试环境无 app bundle）时直接返回中文源键
    if langCode == "zh" || rawID.hasPrefix("zh") {
        return key
    }
    return Bundle.main.localizedString(forKey: key, value: key, table: nil)
}

/// 读取当前语言下的格式化本地化字符串（使用 `String(format:locale:arguments:)`）。
public func LF(_ key: String, locale: Locale, _ args: CVarArg...) -> String {
    let template = L(key, locale: locale)
    return String(format: template, locale: locale, arguments: args)
}

/// 判断给定 `Locale` 是否为英文（用于时间与简短格式分支）。
func isEnglishLocale(_ locale: Locale) -> Bool {
    locale.language.languageCode?.identifier == "en"
}

extension StorageCategory {
    public func localizedName(locale: Locale) -> String {
        switch self {
        case .all: return L("全部", locale: locale)
        case .image: return L("图片", locale: locale)
        case .video: return L("视频", locale: locale)
        case .audio: return L("语音", locale: locale)
        case .document: return L("文档", locale: locale)
        }
    }
}

extension MessageContent {
    public func localizedPreviewText(locale: Locale) -> String {
        switch self {
        case .text(let value):
            return value
        case .image:
            return L("[图片]", locale: locale)
        case .voice(let record):
            let secs = max(1, Int((record.durationSeconds ?? 1).rounded()))
            return LF("语音 0:%02d", locale: locale, secs)
        case .video(let record):
            return LF("[视频] %@", locale: locale, record.fileName)
        case .document(let record):
            return "[\(fileExtensionBadge(record.fileName))] \(record.fileName)"
        }
    }
}

extension ConversationStorageUsage {
    public func localizedSummaryText(locale: Locale) -> String {
        var parts: [String] = []
        if imageBytes > 0 { parts.append(LF("图 %@", locale: locale, formatByteSize(imageBytes))) }
        if videoBytes > 0 { parts.append(LF("视频 %@", locale: locale, formatByteSize(videoBytes))) }
        if audioBytes > 0 { parts.append(LF("语音 %@", locale: locale, formatByteSize(audioBytes))) }
        if documentBytes > 0 { parts.append(LF("文档 %@", locale: locale, formatByteSize(documentBytes))) }
        if parts.isEmpty { return L("仅文本消息", locale: locale) }
        return parts.joined(separator: " · ")
    }
}
