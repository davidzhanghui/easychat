import EasyChatDomain
import XCTest

/// 通讯录首字母分组与外观/语言偏好的纯逻辑测试。
final class ContactIndexTests: XCTestCase {
    private func contact(_ id: String, _ name: String) -> ContactRecord {
        ContactRecord(
            mailboxID: id,
            displayName: name,
            ed25519PublicKey: Data(repeating: 1, count: 32),
            keyAgreementPublicKey: Data(repeating: 2, count: 32),
            deliveryToken: "dt-\(id)"
        )
    }

    func testSectionKeyUsesPinyinInitialAndHashFallback() {
        XCTAssertEqual(ContactIndex.sectionKey(for: "林夏"), "L")
        XCTAssertEqual(ContactIndex.sectionKey(for: "周默"), "Z")
        XCTAssertEqual(ContactIndex.sectionKey(for: "alice"), "A")
        XCTAssertEqual(ContactIndex.sectionKey(for: "Émile"), "E")
        XCTAssertEqual(ContactIndex.sectionKey(for: "  bob"), "B")
        XCTAssertEqual(ContactIndex.sectionKey(for: "123"), "#")
        XCTAssertEqual(ContactIndex.sectionKey(for: "😀"), "#")
        XCTAssertEqual(ContactIndex.sectionKey(for: ""), "#")
    }

    func testSectionsAreSortedAlphabeticallyWithHashLast() {
        let list = [
            contact("1", "周默"),
            contact("2", "陈宇"),
            contact("3", "林夏"),
            contact("4", "007"),
            contact("5", "Chloe"),
            contact("6", "李雷"),
        ]
        let sections = ContactIndex.sections(for: list)
        XCTAssertEqual(sections.map(\.key), ["C", "L", "Z", "#"])
        XCTAssertEqual(sections[0].contacts.map(\.displayName), ["陈宇", "Chloe"])
        XCTAssertEqual(sections[1].contacts.map(\.displayName), ["李雷", "林夏"])
        XCTAssertEqual(sections[3].contacts.map(\.displayName), ["007"])
    }

    func testAppearanceAndLanguagePreferencesRoundTrip() {
        XCTAssertEqual(AppearancePreference(storageValue: nil), .system)
        XCTAssertEqual(AppearancePreference(storageValue: "dark"), .dark)
        XCTAssertEqual(AppearancePreference(storageValue: "light"), .light)
        XCTAssertEqual(AppearancePreference(storageValue: "garbage"), .system)

        XCTAssertEqual(LanguagePreference(storageValue: nil), .system)
        XCTAssertEqual(LanguagePreference(storageValue: "en"), .english)
        XCTAssertEqual(LanguagePreference(storageValue: "zh-Hans"), .simplifiedChinese)
        XCTAssertNil(LanguagePreference.system.localeIdentifier)
        XCTAssertEqual(LanguagePreference.english.localeIdentifier, "en")
        XCTAssertEqual(LanguagePreference.simplifiedChinese.localeIdentifier, "zh-Hans")
    }
}
