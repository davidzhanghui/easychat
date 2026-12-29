import Foundation

/// 与 UITextView 共享 UTF-16 选区。表情面板的退格按完整字符处理肤色、旗帜和组合表情。
struct ComposerDraft {
    var text = ""
    var selection = NSRange(location: 0, length: 0)
    var isComposing = false

    var canSend: Bool { !isComposing && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    mutating func insert(_ value: String) {
        let range = Range(selection, in: text) ?? text.endIndex..<text.endIndex
        let start = range.lowerBound.utf16Offset(in: text)
        text.replaceSubrange(range, with: value)
        selection = NSRange(location: start + value.utf16.count, length: 0)
    }

    mutating func backspace() {
        guard let range = Range(selection, in: text) else { return }
        if range.isEmpty {
            guard range.lowerBound > text.startIndex else { return }
            selection = NSRange(text.index(before: range.lowerBound)..<range.lowerBound, in: text)
        }
        insert("")
    }
}

enum VoiceRelease {
    case cancel, tooShort, send

    static let cancelThreshold: CGFloat = -56

    init(translation: CGFloat, duration: TimeInterval) {
        if translation <= Self.cancelThreshold {
            self = .cancel
        } else {
            self = duration < 0.5 ? .tooShort : .send
        }
    }
}
