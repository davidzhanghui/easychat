import XCTest

final class ComposerDraftTests: XCTestCase {
    func testInsertAtCursorAndDeleteOneGrapheme() {
        var draft = ComposerDraft(text: "甲乙", selection: NSRange(location: 1, length: 0))
        for emoji in ["👩🏽‍💻", "🇨🇳", "❤️"] {
            draft.insert(emoji)
            XCTAssertEqual(draft.text, "甲\(emoji)乙")
            draft.backspace()
            XCTAssertEqual(draft.text, "甲乙")
            XCTAssertEqual(draft.selection, NSRange(location: 1, length: 0))
        }
    }

    func testReplaceAndDeleteSelection() {
        var draft = ComposerDraft(text: "甲乙", selection: NSRange(location: 0, length: 2))
        draft.insert("🇨🇳")
        XCTAssertEqual(draft.text, "🇨🇳")
        draft.selection = NSRange(location: 0, length: draft.text.utf16.count)
        draft.backspace()
        draft.backspace()
        XCTAssertEqual(draft.text, "")
        XCTAssertFalse(draft.canSend)
    }

    func testBlankOrUncommittedDraftCannotSend() {
        XCTAssertFalse(ComposerDraft(text: " \t\n").canSend)
        XCTAssertFalse(ComposerDraft(text: "ni", isComposing: true).canSend)
        XCTAssertTrue(ComposerDraft(text: "你").canSend)
    }

    func testVoiceReleaseBoundaries() {
        XCTAssertEqual(VoiceRelease(translation: -56, duration: 1), .cancel)
        XCTAssertEqual(VoiceRelease(translation: -70, duration: 0.2), .cancel)
        XCTAssertEqual(VoiceRelease(translation: 0, duration: 0.49), .tooShort)
        XCTAssertEqual(VoiceRelease(translation: -55, duration: 0.5), .send)
    }
}
