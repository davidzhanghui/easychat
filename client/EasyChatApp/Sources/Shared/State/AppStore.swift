import CryptoKit
import EasyChatCrypto
import EasyChatDomain
import EasyChatStorage
import EasyChatTransport
import Foundation
import SwiftUI

#if !DEBUG && !canImport(LibSignalClient)
#error("Release builds MUST link official signalapp/libsignal (LibSignalClient)")
#endif

/// EasyChat 全局状态中枢（`@MainActor @Observable`），统一连接：
/// - `EncryptedVaultStore`（AES-256-GCM 零明文加密本地库 + ECVB1 流式分块附件）
/// - `LibSignalSessionAdapter`（官方 `signalapp/libsignal` v0.110.0 PQXDH + Double Ratchet）
/// - `URLSessionRelayClient`（HTTP/WSS/R2 流式分片直传与直下）
/// - `NearbyMigrationService`（Bonjour 局域网近场发现）
@MainActor
@Observable
public final class AppStore {
    // 外观、语言与导航
    public var appearance: AppearancePreference {
        didSet { UserDefaults.standard.set(appearance.rawValue, forKey: Self.appearanceStorageKey) }
    }
    public var language: LanguagePreference {
        didSet {
            let defaults = UserDefaults.standard
            defaults.set(language.rawValue, forKey: Self.languageStorageKey)
            // 同步系统级首选语言，使非 SwiftUI 文案（如系统弹窗、权限说明）在下次启动时一并生效
            if let id = language.localeIdentifier {
                defaults.set([id], forKey: "AppleLanguages")
            } else {
                defaults.removeObject(forKey: "AppleLanguages")
            }
            if !isNearbyAdvertising {
                nearbyStatusText = tr(nearbyStatusText == L("已停止广播", locale: .init(identifier: oldValue.localeIdentifier ?? "zh-Hans")) ? "已停止广播" : "未开启广播")
            }
        }
    }

    private func tr(_ key: String) -> String {
        L(key, locale: locale)
    }

    private func trf(_ key: String, _ args: CVarArg...) -> String {
        let template = L(key, locale: locale)
        return String(format: template, locale: locale, arguments: args)
    }
    /// `nil` 表示跟随系统。
    public var preferredColorScheme: ColorScheme? {
        switch appearance {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
    /// 注入 SwiftUI 环境的应用内语言；跟随系统时为当前系统语言。
    public var locale: Locale {
        language.localeIdentifier.map(Locale.init(identifier:)) ?? Locale.autoupdatingCurrent
    }
    private static let appearanceStorageKey = "easychat.preferredColorScheme"
    private static let languageStorageKey = "easychat.language"

    public enum MainTab: String, CaseIterable, Identifiable, Sendable {
        case chats
        case contacts
        case settings
        public var id: String { rawValue }
    }

    public enum SettingsPane: String, CaseIterable, Identifiable, Hashable, Sendable {
        case pairing
        case relay
        case storage
        case backup
        case appearance
        case language
        case about
        public var id: String { rawValue }
    }

    public var selectedTab: MainTab = .chats {
        didSet {
            guard oldValue != selectedTab, selectedTab == .chats else { return }
            // 在下一个主线程 turn 读取最新的 selectedConversationID，避免覆盖跨 Tab 的 openChat 目标
            Task { @MainActor [weak self] in
                guard let self, self.selectedTab == .chats, let id = self.selectedConversationID else { return }
                await self.markConversationRead(id)
            }
        }
    }
    public enum ChatRoute: Hashable, Sendable {
        case conversation(String)
        case info(String)
    }

    /// iOS 各 Tab 独立导航栈。
    public var chatPath: [ChatRoute] = []
    public var contactsPath: [String] = []
    public var settingsPath: [SettingsPane] = []
    /// macOS 双栏选中状态。
    public var selectedContactDetailID: String?
    public var selectedSettingsPane: SettingsPane? = .pairing
    public var contactSearchQuery: String = ""
    public var selectedConversationID: String?
    public var activeSheet: AppModal?
    public var searchFocusTrigger: Int = 0

    // 核心状态
    public private(set) var isReady = false
    public private(set) var identitySecrets: LocalIdentitySecrets?
    public private(set) var contacts: [ContactRecord] = []
    public private(set) var hiddenConversationIDs: Set<String> = []
    public private(set) var activeMessages: [ChatMessage] = []
    public private(set) var vaultStats: LocalVaultStats = LocalVaultStats(
        totalBytes: 0,
        conversationCount: 0,
        messageCount: 0,
        vaultPathDisplay: "~/Library/Application Support/EasyChat/LocalVault",
        usages: []
    )
    public private(set) var nodeStatus: RelayNodeStatus = RelayNodeStatus(serverURL: "http://127.0.0.1:8080")
    public private(set) var lastPairCode: String?
    public private(set) var lastPairCodeIsOfflinePreview = false
    public private(set) var nearbyPeers: [NearbyPeer] = []
    public private(set) var isNearbyAdvertising = false
    public private(set) var nearbyStatusText: String = "未开启广播"
    public private(set) var localMigrationCode: String = NearbyPairingCipher.generatePairingCode()
    public var serverURLInput: String = "http://127.0.0.1:8080"
    public var pinnedCertSHA256Input: String = ""
    public var searchQuery: String = ""
    public var statusBanner: String?
    public var errorBanner: String?

    public let voiceRecorder = VoiceRecorder()
    private let nearbyService = NearbyMigrationService()
    private let relayClient = URLSessionRelayClient(baseURLString: "http://127.0.0.1:8080")
    private var restoring = false
    private var activeOperations = 0
    private var ackRetries: [String: Task<Void, Never>] = [:]
    private var hasUploadedPreKeys = false
    private var vault: EncryptedVaultStore?
    private var lastMessagesByConversation: [String: ChatMessage] = [:]
    private var sendingConversationCounts: [String: Int] = [:]
    private var inFlightIncomingByConversation: [String: Int] = [:]
    private var deletingConversationIDs: Set<String> = []
    private var pairingWindowExpiresAt: Date?
    private var inFlightIncomingMsgIDs: Set<String> = []
    private var reconnectTask: Task<Void, Never>?
    private var pendingSyncRetryTask: Task<Void, Never>?
    private var incomingRetryAttempt: Int = 0
    private static let incomingRetryDelaysSeconds: [UInt64] = [5, 15, 30]

    public enum AppModal: Identifiable, Equatable {
        case addContact
        case previewImage(ChatMessage)
        case previewFile(ChatMessage)

        public var id: String {
            switch self {
            case .addContact: return "addContact"
            case .previewImage(let m): return "img-\(m.msgID)"
            case .previewFile(let m): return "file-\(m.msgID)"
            }
        }
    }

    public init() {
        let defaults = UserDefaults.standard
        self.appearance = AppearancePreference(storageValue: defaults.string(forKey: Self.appearanceStorageKey))
        self.language = LanguagePreference(storageValue: defaults.string(forKey: Self.languageStorageKey))
        let initialLocale = self.language.localeIdentifier.map(Locale.init(identifier:)) ?? Locale.autoupdatingCurrent
        self.nearbyStatusText = L("未开启广播", locale: initialLocale)
    }

    public func bootstrap() async {
        guard !isReady else { return }
        do {
            let store = try EncryptedVaultStore(baseDirectory: EncryptedVaultStore.defaultVaultURL())
            self.vault = store
            self.identitySecrets = await store.loadIdentity()
            self.serverURLInput = await store.loadRelayServerURL()
            self.pinnedCertSHA256Input = await store.loadPinnedCertSHA256()

            await refreshFromVault()
            if let id = identitySecrets {
                if let savedState = await store.loadSignalStateData(), !savedState.isEmpty {
                    let adapter = try LibSignalSessionAdapter(localMailboxID: id.identity.mailboxID, persistedState: savedState)
                    if let obj = try? JSONSerialization.jsonObject(with: savedState) as? [String: Any],
                       (obj["schemaVersion"] as? Int) != 2 || (obj["localMailboxID"] as? String) != id.identity.mailboxID {
                        let upgraded = try await adapter.exportState()
                        try await store.commitSignalState(upgraded, replacing: savedState)
                    }
                } else {
                    let adapter = try LibSignalSessionAdapter(localMailboxID: id.identity.mailboxID)
                    let initial = try await adapter.exportState()
                    try await store.commitSignalState(initial, replacing: nil)
                }
                await relayClient.configure(baseURLString: serverURLInput, identity: id, pinnedCertSHA256: pinnedCertSHA256Input)
                await checkRelayHealth()
                await connectAndSyncIfReachable()
            }
            isReady = true
        } catch {
            errorBanner = trf("本地加密库初始化失败：%@", error.localizedDescription)
            isReady = true
        }
    }

    // MARK: - 颜色模式切换

    public func toggleColorScheme(current: ColorScheme) {
        appearance = (current == .dark) ? .light : .dark
    }

    // MARK: - 身份创建与指纹

    public func createLocalIdentity(displayName: String) async {
        guard !restoring else { return }
        activeOperations += 1
        defer { activeOperations -= 1 }
        let trimmed = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let vault else { return }

        let secrets = IdentityKeyGenerator.generateIdentity(displayName: trimmed)
        do {
            let engine = try LibSignalSessionAdapter(localMailboxID: secrets.identity.mailboxID)
            try await vault.saveIdentity(secrets, signalState: engine.exportState())
            try await vault.saveRelayServerURL(serverURLInput)
            try await vault.savePinnedCertSHA256(pinnedCertSHA256Input)
            self.identitySecrets = secrets
            self.hasUploadedPreKeys = false
            await relayClient.configure(baseURLString: serverURLInput, identity: secrets, pinnedCertSHA256: pinnedCertSHA256Input)
            await refreshFromVault()
            statusBanner = tr("已在本机生成加密身份，服务端不留存账号信息")
            await checkRelayHealth()
            await connectAndSyncIfReachable()
        } catch {
            errorBanner = trf("保存本机身份失败：%@", error.localizedDescription)
        }
    }

    public func localFingerprintDisplay() -> String {
        guard let pub = identitySecrets?.identity.identityPublicKey else {
            return "---- · ---- · ---- · ----"
        }
        return SafetyNumberGenerator.fingerprint(localPublicKey: pub, remotePublicKey: pub)
    }

    public func safetyFingerprint(with contact: ContactRecord) -> String {
        guard let localPub = identitySecrets?.identity.identityPublicKey else {
            return "---- · ---- · ---- · ----"
        }
        return SafetyNumberGenerator.fingerprint(localPublicKey: localPub, remotePublicKey: contact.ed25519PublicKey)
    }

    // MARK: - 设置与导航

    /// 跳转到设置 Tab 的指定分类（关闭当前弹窗）。
    public func openSettings(_ pane: SettingsPane) {
        activeSheet = nil
        selectedTab = .settings
        selectedSettingsPane = pane
        settingsPath = [pane]
    }

    /// 从通讯录「发消息」或配对成功后进入会话：已有会话则继续，已删除的会话恢复为空白会话。
    public func openChat(with mailboxID: String) async {
        guard let vault, !restoring, !deletingConversationIDs.contains(mailboxID) else { return }
        guard await vault.contact(mailboxID: mailboxID) != nil else { return }
        try? await vault.unhideConversation(mailboxID: mailboxID)
        selectedTab = .chats
        chatPath = [.conversation(mailboxID)]
        await selectConversation(mailboxID)
    }

    /// 展示联系人资料页（如从聊天页右上角进入）。
    public func showContactDetail(_ mailboxID: String) {
        selectedTab = .contacts
        selectedContactDetailID = mailboxID
        contactsPath = [mailboxID]
    }

    // MARK: - 会话与消息列表

    /// 聊天 Tab：未被删除的会话，按最后一条消息（无消息则按配对时间）倒序。
    public var conversationList: [ContactRecord] {
        let visible = contacts.filter { !hiddenConversationIDs.contains($0.mailboxID) }
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return visible }
        return visible.filter {
            $0.displayName.localizedCaseInsensitiveContains(q) ||
            (lastMessagesByConversation[$0.mailboxID]?.content.previewText.localizedCaseInsensitiveContains(q) ?? false)
        }
    }

    public var hasVisibleConversations: Bool {
        contacts.contains { !hiddenConversationIDs.contains($0.mailboxID) }
    }

    /// 通讯录 Tab：全部联系人按拼音首字母分组。
    public var contactSections: [ContactIndex.Section] {
        let q = contactSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let list = q.isEmpty ? contacts : contacts.filter { $0.displayName.localizedCaseInsensitiveContains(q) }
        return ContactIndex.sections(for: list)
    }

    public var totalUnreadCount: Int {
        contacts.filter { !hiddenConversationIDs.contains($0.mailboxID) }.reduce(0) { $0 + $1.unreadCount }
    }

    public func contact(for mailboxID: String) -> ContactRecord? {
        contacts.first { $0.mailboxID == mailboxID }
    }

    public func isSending(in mailboxID: String) -> Bool {
        (sendingConversationCounts[mailboxID] ?? 0) > 0
    }

    public func hasActiveTransfer(in mailboxID: String) -> Bool {
        (sendingConversationCounts[mailboxID] ?? 0) > 0 || (inFlightIncomingByConversation[mailboxID] ?? 0) > 0
    }

    /// 标为已读（不进入会话）。
    public func markConversationRead(_ mailboxID: String) async {
        try? await vault?.markConversationRead(mailboxID)
        await refreshFromVault()
    }

    /// 删除聊天：物理删除本机聊天记录与附件，联系人保留。
    public func deleteConversation(_ mailboxID: String) async {
        guard let vault, !restoring, !deletingConversationIDs.contains(mailboxID) else { return }
        guard !hasActiveTransfer(in: mailboxID) else {
            errorBanner = tr("该会话仍有消息正在收发，请稍后再删除")
            return
        }
        activeOperations += 1
        deletingConversationIDs.insert(mailboxID)
        defer {
            deletingConversationIDs.remove(mailboxID)
            activeOperations -= 1
        }
        do {
            let freed = try await vault.deleteConversation(mailboxID: mailboxID)
            if selectedConversationID == mailboxID {
                selectedConversationID = nil
                chatPath = []
            }
            await MediaThumbnailCache.shared.clear()
            await refreshFromVault()
            statusBanner = freed > 0
                ? trf("已删除聊天并从本机清除 %@，联系人已保留", formatByteSize(freed))
                : tr("已删除聊天，联系人已保留")
        } catch {
            errorBanner = trf("删除聊天失败：%@", error.localizedDescription)
        }
    }

    /// 删除联系人：同时原子清理其 Signal 会话状态，并删除全部本机聊天记录与附件。
    public func deleteContact(_ mailboxID: String) async {
        guard let vault, !restoring, !deletingConversationIDs.contains(mailboxID) else { return }
        guard !hasActiveTransfer(in: mailboxID) else {
            errorBanner = tr("与该联系人仍有消息正在收发，请稍后再删除")
            return
        }
        activeOperations += 1
        deletingConversationIDs.insert(mailboxID)
        defer {
            deletingConversationIDs.remove(mailboxID)
            activeOperations -= 1
        }
        let name = contact(for: mailboxID)?.displayName ?? ""
        do {
            if let me = identitySecrets, await vault.loadSignalStateData()?.isEmpty == false {
                var deleted = false
                for _ in 0..<5 {
                    let (engine, base) = try await signalCopy(me, vault)
                    await engine.deleteSession(for: mailboxID)
                    let updated = try await engine.exportState()
                    do {
                        _ = try await vault.deleteContact(
                            mailboxID: mailboxID,
                            updatedSignalState: updated,
                            replacing: base
                        )
                        deleted = true
                        break
                    } catch VaultError.staleSignalState {
                        continue
                    }
                }
                if !deleted {
                    throw VaultError.staleSignalState
                }
            } else {
                _ = try await vault.deleteContact(mailboxID: mailboxID)
            }
            if selectedConversationID == mailboxID {
                selectedConversationID = nil
                chatPath = []
            }
            if selectedContactDetailID == mailboxID { selectedContactDetailID = nil }
            contactsPath.removeAll { $0 == mailboxID }
            await MediaThumbnailCache.shared.clear()
            await refreshFromVault()
            statusBanner = trf("已删除联系人「%@」及其本机聊天记录", name)
        } catch {
            errorBanner = trf("删除联系人失败：%@", error.localizedDescription)
        }
    }

    private func beginSending(_ mailboxID: String) {
        sendingConversationCounts[mailboxID, default: 0] += 1
    }

    private func endSending(_ mailboxID: String) {
        let next = (sendingConversationCounts[mailboxID] ?? 1) - 1
        sendingConversationCounts[mailboxID] = next > 0 ? next : nil
    }

    private func beginIncoming(_ mailboxID: String) {
        inFlightIncomingByConversation[mailboxID, default: 0] += 1
    }

    private func endIncoming(_ mailboxID: String) {
        let next = (inFlightIncomingByConversation[mailboxID] ?? 1) - 1
        inFlightIncomingByConversation[mailboxID] = next > 0 ? next : nil
    }

    /// 当前真正呈现在屏幕上的会话（聊天 Tab 外不算已读）。
    private var visibleConversationID: String? {
        selectedTab == .chats ? selectedConversationID : nil
    }

    public func lastMessage(for contact: ContactRecord) -> ChatMessage? {
        lastMessagesByConversation[contact.mailboxID]
    }

    public func selectConversation(_ mailboxID: String?) async {
        selectedConversationID = mailboxID
        guard let mailboxID, let vault else {
            activeMessages = []
            return
        }
        try? await vault.markConversationRead(mailboxID)
        await refreshFromVault()
    }

    public func selectedContact() -> ContactRecord? {
        guard let id = selectedConversationID else { return nil }
        return contacts.first { $0.mailboxID == id }
    }

    // MARK: - 发送消息（严格执行配额校验与 E2EE 加密）

    public func sendText(_ text: String) async {
        guard !restoring else { return }
        activeOperations += 1
        defer { activeOperations -= 1 }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let contact = selectedContact(), let vault, let me = identitySecrets,
              !deletingConversationIDs.contains(contact.mailboxID) else { return }
        beginSending(contact.mailboxID)
        defer { endSending(contact.mailboxID) }

        let msgID = UUID().uuidString.lowercased()
        let chatMsg = ChatMessage(
            msgID: msgID,
            conversationID: contact.mailboxID,
            isOutgoing: true,
            content: .text(trimmed),
            state: .pending
        )
        do {
            try await vault.appendChatMessage(chatMsg)
            await refreshFromVault()

            let payload = try JSONEncoder().encode(MessageContent.text(trimmed))
            let cipher = try await encryptAndCommit(payload, for: contact, me: me, vault: vault)
            let env = RelayEnvelope(
                msgID: msgID,
                recipientMailboxID: contact.mailboxID,
                senderMailboxID: me.identity.mailboxID,
                messageType: cipher.type,
                ciphertext: cipher.body
            )
            _ = try await relayClient.sendEnvelope(env, deliveryToken: contact.deliveryToken)
            try await vault.updateChatMessageState(msgID: msgID, state: .relayAccepted)
            await refreshFromVault()
        } catch {
            try? await vault.updateChatMessageState(msgID: msgID, state: .failed)
            errorBanner = trf("消息已暂存本机 Outbox，待节点恢复后重试：%@", error.localizedDescription)
            await refreshFromVault()
        }
    }

    /// 重试发送此前失败的本机 Outbox 文本消息（不产生重复气泡）。
    public func retryFailedTextMessage(_ message: ChatMessage) async {
        guard !restoring, message.isOutgoing, message.state == .failed else { return }
        guard case .text(let text) = message.content else { return }
        guard let contact = contacts.first(where: { $0.mailboxID == message.conversationID }),
              !deletingConversationIDs.contains(contact.mailboxID),
              let vault,
              let me = identitySecrets else { return }
        activeOperations += 1
        defer { activeOperations -= 1 }
        beginSending(contact.mailboxID)
        defer { endSending(contact.mailboxID) }

        do {
            try await vault.updateChatMessageState(msgID: message.msgID, state: .sending)
            await refreshFromVault()

            let payload = try JSONEncoder().encode(MessageContent.text(text))
            let cipher = try await encryptAndCommit(payload, for: contact, me: me, vault: vault)
            let env = RelayEnvelope(
                msgID: message.msgID,
                recipientMailboxID: contact.mailboxID,
                senderMailboxID: me.identity.mailboxID,
                messageType: cipher.type,
                ciphertext: cipher.body
            )
            _ = try await relayClient.sendEnvelope(env, deliveryToken: contact.deliveryToken)
            try await vault.updateChatMessageState(msgID: message.msgID, state: .relayAccepted)
            statusBanner = tr("消息已重新发送")
            await refreshFromVault()
        } catch {
            try? await vault.updateChatMessageState(msgID: message.msgID, state: .failed)
            errorBanner = trf("重试发送失败：%@", error.localizedDescription)
            await refreshFromVault()
        }
    }

    /// 内存字节发送薄包装：写入临时文件后复用全流式 `sendAttachment(fileURL:)`，结束后自动删除临时文件。
    public func sendAttachment(data: Data, fileName: String, mimeType: String, kind: MediaKind, duration: Double? = nil) async {
        guard !restoring else { return }
        activeOperations += 1
        defer { activeOperations -= 1 }
        let fm = FileManager.default
        let tempURL = fm.temporaryDirectory.appendingPathComponent("easychat-send-\(UUID().uuidString).tmp")
        defer { try? fm.removeItem(at: tempURL) }
        do {
            try data.write(to: tempURL, options: .atomic)
        } catch {
            errorBanner = trf("准备临时附件失败：%@", error.localizedDescription)
            return
        }
        await sendAttachment(fileURL: tempURL, fileName: fileName, mimeType: mimeType, kind: kind, duration: duration)
    }

    /// 全流式低内存附件发送：基于文件句柄逐块加密与分片直传 R2，失败/取消自动清理临时文件并主动 Abort 远端上传。
    public func sendAttachment(fileURL: URL, fileName: String, mimeType: String, kind: MediaKind, duration: Double? = nil) async {
        guard !restoring else { return }
        activeOperations += 1
        defer { activeOperations -= 1 }
        guard let contact = selectedContact(), !deletingConversationIDs.contains(contact.mailboxID),
              let vault, let me = identitySecrets else { return }
        beginSending(contact.mailboxID)
        defer { endSending(contact.mailboxID) }
        let fm = FileManager.default
        let msgID = UUID().uuidString.lowercased()
        let localBlobID = UUID().uuidString.lowercased()
        let tempCipherURL = fm.temporaryDirectory.appendingPathComponent("easychat-enc-\(UUID().uuidString).bin")
        defer { try? fm.removeItem(at: tempCipherURL) }

        var activeInit: (blobID: String, uploadID: String)?
        var completedUpload = false
        do {
            let attrs = try fm.attributesOfItem(atPath: fileURL.path)
            let fileSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0
            _ = try validateMediaQuota(kind: kind, sizeBytes: fileSize)
            let relPath = try await vault.writeEncryptedAttachment(blobID: localBlobID, fromFile: fileURL)
            let record = AttachmentRecord(
                blobID: localBlobID,
                kind: kind,
                fileName: fileName,
                mimeType: mimeType,
                sizeBytes: fileSize,
                localRelativePath: relPath,
                durationSeconds: duration
            )
            let content = Self.makeMediaContent(kind: kind, record: record)
            try await vault.appendChatMessage(ChatMessage(
                msgID: msgID,
                conversationID: contact.mailboxID,
                isOutgoing: true,
                content: content,
                state: .sending
            ))
            await refreshFromVault()

            // 1. 申请 R2 预签名分片上传地址（硬约束：视频 ≤200MiB、非视频 ≤50MiB、10MiB/片）
            let initResp = try await relayClient.initMediaUpload(kind: kind, sizeBytes: fileSize)
            activeInit = (initResp.blob_id, initResp.upload_id)
            let fileCipher = ChunkedFileCipher(chunkSize: Int(initResp.chunk_size))
            let fileKey = ChunkedFileCipher.generateFileKey()

            // 2. 流式 AES-256-GCM 加密写入临时密文文件，同步增量计算 SHA-256
            let encResult = try fileCipher.encryptFile(
                at: fileURL,
                to: tempCipherURL,
                fileKey: fileKey,
                blobID: initResp.blob_id
            )
            let sortedParts = initResp.part_urls.sorted { $0.part_number < $1.part_number }
            let ranges = fileCipher.expectedPartByteRanges(
                totalCiphertextSize: encResult.ciphertextSize,
                partCount: sortedParts.count
            )
            guard ranges.count == sortedParts.count else {
                throw RelayClientError.mediaPartUploadFailed(0)
            }

            var completedParts: [MediaCompletedPart] = []
            completedParts.reserveCapacity(sortedParts.count)
            for (part, range) in zip(sortedParts, ranges) {
                try Task.checkCancellation()
                let done = try await relayClient.uploadEncryptedPart(
                    urlString: part.url,
                    fileURL: tempCipherURL,
                    offset: range.offset,
                    length: range.length,
                    partNumber: part.part_number
                )
                completedParts.append(done)
            }

            let completeResp = try await relayClient.completeMediaUpload(
                blobID: initResp.blob_id,
                uploadID: initResp.upload_id,
                parts: completedParts
            )
            completedUpload = true
            guard let claimToken = completeResp.claim_token, !claimToken.isEmpty else {
                throw RelayClientError.decodingFailed
            }

            // 3. 将随机 fileKey + SHA-256 + 附件元信息通过官方 libsignal PQXDH 信封发给对方，并携带一次性 claimToken 绑定租约
            let wire = WireAttachmentPayload(
                blobID: initResp.blob_id,
                kind: kind,
                fileName: fileName,
                mimeType: mimeType,
                sizeBytes: fileSize,
                durationSeconds: duration,
                fileKey: fileKey,
                fileSHA256: encResult.sha256,
                chunkSize: initResp.chunk_size
            )
            let payloadData = try JSONEncoder().encode(wire)
            let cipher = try await encryptAndCommit(payloadData, for: contact, me: me, vault: vault)
            let env = RelayEnvelope(
                msgID: msgID,
                recipientMailboxID: contact.mailboxID,
                senderMailboxID: me.identity.mailboxID,
                messageType: cipher.type,
                ciphertext: cipher.body,
                attachmentKey: completeResp.object_key,
                attachmentClaimToken: claimToken
            )
            _ = try await relayClient.sendEnvelope(env, deliveryToken: contact.deliveryToken)
            try await vault.updateChatMessageState(msgID: msgID, state: .relayAccepted)
            await refreshFromVault()
        } catch MediaQuotaError.quotaExceeded(let mediaKind, _, let maxAllowed) {
            let label = tr(mediaKind == .video ? "视频" : "非视频文件")
            errorBanner = trf("%@超出上限（最大 %@）", label, formatByteSize(maxAllowed))
        } catch {
            if let activeInit, !completedUpload {
                try? await relayClient.abortMediaUpload(blobID: activeInit.blobID, uploadID: activeInit.uploadID)
            }
            try? await vault.updateChatMessageState(msgID: msgID, state: .failed)
            errorBanner = trf("附件发送失败（已仅保存本机）：%@", error.localizedDescription)
            await refreshFromVault()
        }
    }

    public func loadAttachmentBytes(for record: AttachmentRecord) async -> Data? {
        guard let vault else { return nil }
        return try? await vault.readEncryptedAttachment(relativePath: record.localRelativePath)
    }

    /// 流式解密并导出本地加密附件至目标文件（避免大视频占满内存）。
    public func exportAttachment(record: AttachmentRecord, toFile destinationURL: URL) async throws {
        guard let vault else { throw VaultError.attachmentNotFound }
        try await vault.decryptAttachment(relativePath: record.localRelativePath, toFile: destinationURL)
    }

    // MARK: - 连接码配对

    public func generatePairingCode() async {
        guard !restoring else { return }
        activeOperations += 1
        defer { activeOperations -= 1 }
        guard let me = identitySecrets else { return }
        let dt = IdentityKeyGenerator.generateDeliveryToken()
        let payload = PairingPayload(
            mailboxID: me.identity.mailboxID,
            displayName: me.identity.displayName,
            ed25519PublicKey: me.identity.identityPublicKey,
            keyAgreementPublicKey: me.keyAgreementPublicKey,
            deliveryToken: dt
        )
        do {
            _ = try await relayClient.registerDeliveryToken(dt)
            let resp = try await relayClient.createPairCode(payload: payload)
            lastPairCode = resp.code
            lastPairCodeIsOfflinePreview = false
            pairingWindowExpiresAt = Date().addingTimeInterval(10 * 60)
            statusBanner = tr("临时连接码已生成，10 分钟内有效且仅可使用一次")
        } catch {
            // 若中转服务暂未启动，仍生成本地演示码并明确标示离线状态，避免误分享
            let raw = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8).uppercased()
            lastPairCode = "EC-\(raw.prefix(4))-\(raw.suffix(4))"
            lastPairCodeIsOfflinePreview = true
            errorBanner = trf("当前未连接中转节点，连接码暂不可用于配对：%@", error.localizedDescription)
        }
    }

    public func claimPairingCode(_ code: String, localAlias: String? = nil) async {
        guard !restoring else { return }
        activeOperations += 1
        defer { activeOperations -= 1 }
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = PairingCodeParser.extractCode(from: trimmed) ?? trimmed.uppercased()
        guard !normalized.isEmpty, let vault, let me = identitySecrets else { return }
        do {
            let peer = try await relayClient.claimPairCode(normalized)
            guard peer.mailboxID != me.identity.mailboxID else {
                errorBanner = tr("不能添加当前本机作为联系人")
                return
            }
            let existingUnread = await vault.contact(mailboxID: peer.mailboxID)?.unreadCount ?? 0
            let customAlias = localAlias?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let finalName = customAlias.isEmpty ? peer.displayName : customAlias
            let contact = ContactRecord(
                mailboxID: peer.mailboxID,
                displayName: finalName,
                ed25519PublicKey: peer.ed25519PublicKey,
                keyAgreementPublicKey: peer.keyAgreementPublicKey,
                deliveryToken: peer.deliveryToken,
                unreadCount: existingUnread
            )
            try await vault.upsertContact(contact)
            await ensurePreKeysPublishedIfNeeded()

            // 自动回发加密双向配对回执，使对方无需再手动输入本机连接码
            let replyToken = IdentityKeyGenerator.generateDeliveryToken()
            _ = try await relayClient.registerDeliveryToken(replyToken)
            let handshakeCipher = try PairHandshakeCipher.seal(
                senderSecrets: me,
                recipientMailboxID: peer.mailboxID,
                recipientKeyAgreementPublicKey: peer.keyAgreementPublicKey,
                senderDeliveryToken: replyToken
            )
            let handshakeEnv = RelayEnvelope(
                msgID: "pair-ack-\(UUID().uuidString.lowercased())",
                recipientMailboxID: peer.mailboxID,
                senderMailboxID: me.identity.mailboxID,
                messageType: .pairHandshake,
                ciphertext: handshakeCipher
            )
            _ = try await relayClient.sendEnvelope(handshakeEnv, deliveryToken: peer.deliveryToken)

            activeSheet = nil
            statusBanner = trf("已与「%@」自动完成双向端到端加密配对", contact.displayName)
            await refreshFromVault()
            await openChat(with: contact.mailboxID)
        } catch {
            errorBanner = trf("配对失败：请确认连接码有效且未过期（%@）", error.localizedDescription)
        }
    }

    public func ensureRelayConnected() async {
        guard identitySecrets != nil else { return }
        await checkRelayHealth()
        if nodeStatus.isReachable {
            await connectAndSyncIfReachable()
        }
    }

    // MARK: - 中转节点与实时同步

    public func updateServerURL(_ url: String, pinnedCertSHA256: String? = nil) async {
        guard !restoring else { return }
        activeOperations += 1
        defer { activeOperations -= 1 }
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let vault else { return }
        serverURLInput = trimmed
        let pin = (pinnedCertSHA256 ?? pinnedCertSHA256Input).trimmingCharacters(in: .whitespacesAndNewlines)
        pinnedCertSHA256Input = pin
        try? await vault.saveRelayServerURL(trimmed)
        try? await vault.savePinnedCertSHA256(pin)
        await relayClient.configure(baseURLString: trimmed, identity: identitySecrets, pinnedCertSHA256: pin)
        await checkRelayHealth()
        await connectAndSyncIfReachable()
    }

    public func checkRelayHealth() async {
        let status = await relayClient.checkHealth()
        nodeStatus = status
    }

    private func connectAndSyncIfReachable() async {
        guard !restoring else { return }
        activeOperations += 1
        defer { activeOperations -= 1 }
        guard nodeStatus.isReachable, identitySecrets != nil else { return }
        reconnectTask?.cancel()
        reconnectTask = nil
        await ensurePreKeysPublishedIfNeeded()
        await pullPendingEnvelopes()
        do {
            try await relayClient.connectWebSocket(
                onEnvelope: { [weak self] env in
                    await self?.handleIncomingEnvelope(env)
                },
                onDisconnect: { [weak self] in
                    await self?.scheduleReconnect()
                }
            )
        } catch {
            // 连接异常不阻塞本地使用
        }
    }

    private func pullPendingEnvelopes() async {
        guard !restoring else { return }
        activeOperations += 1
        defer { activeOperations -= 1 }
        guard identitySecrets != nil else { return }
        do {
            var cursor = try await vault?.lastAckedSeq() ?? 0
            while !Task.isCancelled {
                let page = try await relayClient.pullSince(afterSeq: cursor, limit: 50)
                for env in page { await handleIncomingEnvelope(env) }
                guard page.count == 50, let last = page.last, last.inboxSeq > cursor else { break }
                cursor = last.inboxSeq
            }
        } catch {
            // 拉取异常不阻塞本地使用
        }
    }

    private func schedulePendingSyncRetry() {
        guard pendingSyncRetryTask == nil else { return }
        guard incomingRetryAttempt < Self.incomingRetryDelaysSeconds.count else { return }
        let delay = Self.incomingRetryDelaysSeconds[incomingRetryAttempt]
        incomingRetryAttempt += 1
        pendingSyncRetryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            self.pendingSyncRetryTask = nil
            await self.pullPendingEnvelopes()
        }
    }

    private func scheduleReconnect() {
        reconnectTask?.cancel()
        reconnectTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled, let self else { return }
            await self.ensureRelayConnected()
        }
    }

    private func handleIncomingEnvelope(_ env: RelayEnvelope) async {
        guard !restoring else { return }
        activeOperations += 1
        defer { activeOperations -= 1 }
        guard let vault, let me = identitySecrets else {
            return
        }
        guard env.recipientMailboxID == me.identity.mailboxID,
              !inFlightIncomingMsgIDs.contains(env.msgID),
              !deletingConversationIDs.contains(env.senderMailboxID) else {
            return
        }
        inFlightIncomingMsgIDs.insert(env.msgID)
        defer { inFlightIncomingMsgIDs.remove(env.msgID) }

        // 处理来自对方单向扫码/输码后的自动双向配对回执
        if env.messageType == .pairHandshake {
            do {
                let peer = try PairHandshakeCipher.open(
                    ciphertext: env.ciphertext,
                    expectedSenderMailboxID: env.senderMailboxID,
                    recipientSecrets: me
                )
                let existingContact = await vault.contact(mailboxID: peer.mailboxID)
                let inPairingWindow = pairingWindowExpiresAt.map { $0 > Date() } ?? false
                // 无活跃配对窗口且对方不在联系人中（含已删除联系人）：拒绝静默回加并销毁信封
                guard existingContact != nil || inPairingWindow else {
                    await acknowledgeCommitted(env)
                    return
                }
                let contact = ContactRecord(
                    mailboxID: peer.mailboxID,
                    displayName: existingContact?.displayName ?? peer.displayName,
                    ed25519PublicKey: peer.ed25519PublicKey,
                    keyAgreementPublicKey: peer.keyAgreementPublicKey,
                    deliveryToken: peer.deliveryToken,
                    unreadCount: existingContact?.unreadCount ?? 0,
                    addedAt: existingContact?.addedAt ?? Date()
                )
                try await vault.upsertContact(contact)
                await ensurePreKeysPublishedIfNeeded()
                try await relayClient.ackAndDestroy(inboxSeq: env.inboxSeq, msgID: env.msgID)
                await refreshFromVault()
                if activeSheet == .addContact {
                    activeSheet = nil
                    await openChat(with: contact.mailboxID)
                }
                statusBanner = trf("「%@」已扫码/输码与你自动完成双向配对", contact.displayName)
            } catch {
                // 验签或解密失败则不落盘、不签收，确保安全性
            }
            return
        }

        // 已落盘但此前 ACK 失败的重复推送：直接补发 ACK，避免重复推进棘轮
        if await vault.hasMessage(msgID: env.msgID) {
            await acknowledgeCommitted(env)
            return
        }

        guard await vault.contact(mailboxID: env.senderMailboxID) != nil else {
            // 仅对明确已删除的联系人立即 ACK 销毁，防止配对握手乱序到达时误删首条消息
            if await vault.isDeletedContact(env.senderMailboxID) {
                await acknowledgeCommitted(env)
            }
            return
        }

        beginIncoming(env.senderMailboxID)
        defer { endIncoming(env.senderMailboxID) }

        // 在独立副本上解密，下载失败只丢弃副本，不回滚其他会话。
        var isDownloadingAttachment = false
        var stagedAttachmentRelPath: String?
        let fm = FileManager.default
        let tempCipherURL = fm.temporaryDirectory.appendingPathComponent("easychat-rx-enc-\(UUID().uuidString).bin")
        let tempPlainURL = fm.temporaryDirectory.appendingPathComponent("easychat-rx-dec-\(UUID().uuidString).bin")
        defer {
            try? fm.removeItem(at: tempCipherURL)
            try? fm.removeItem(at: tempPlainURL)
        }
        do {
            let (engine, preState) = try await signalCopy(me, vault)
            let cipher = SignalCiphertext(type: env.messageType, body: env.ciphertext)
            let plain = try await engine.decrypt(ciphertext: cipher, from: env.senderMailboxID)

            let content: MessageContent
            if let wire = try? JSONDecoder().decode(WireAttachmentPayload.self, from: plain) {
                isDownloadingAttachment = true
                // 前置安全性校验：防止异常/恶意载荷诱导下载未绑定对象或超大文件
                guard wire.chunkSize == EasyChatLimits.chunkSizeBytes,
                      env.attachmentKey == "tmp/\(wire.blobID)" else {
                    throw ChunkedCipherError.authenticationFailed
                }
                _ = try validateMediaQuota(kind: wire.kind, sizeBytes: wire.sizeBytes, chunkSize: wire.chunkSize)
                let maxCipherBytes = expectedCiphertextBytes(plaintextSize: wire.sizeBytes, chunkSize: wire.chunkSize)

                let downloadURL = try await relayClient.presignDownload(blobID: wire.blobID)
                _ = try await relayClient.downloadEncryptedObject(
                    from: downloadURL,
                    to: tempCipherURL,
                    expectedMaxBytes: maxCipherBytes
                )
                let fileCipher = ChunkedFileCipher(chunkSize: Int(wire.chunkSize))
                let decResult = try fileCipher.decryptFile(
                    at: tempCipherURL,
                    to: tempPlainURL,
                    fileKey: wire.fileKey,
                    blobID: wire.blobID,
                    expectedSHA256: wire.fileSHA256,
                    maxPlaintextBytes: wire.sizeBytes
                )
                let relPath = try await vault.writeEncryptedAttachment(blobID: wire.blobID, fromFile: tempPlainURL)
                stagedAttachmentRelPath = relPath
                let record = AttachmentRecord(
                    blobID: wire.blobID,
                    kind: wire.kind,
                    fileName: wire.fileName,
                    mimeType: wire.mimeType,
                    sizeBytes: decResult.plaintextSize,
                    localRelativePath: relPath,
                    durationSeconds: wire.durationSeconds
                )
                content = Self.makeMediaContent(kind: wire.kind, record: record)
            } else {
                content = (try? JSONDecoder().decode(MessageContent.self, from: plain))
                    ?? .text(String(data: plain, encoding: .utf8) ?? "")
            }

            // 落盘前再次确认联系人仍存在，防止并发删除后写入孤儿记录或附件
            guard await vault.contact(mailboxID: env.senderMailboxID) != nil else {
                if let rel = stagedAttachmentRelPath {
                    await vault.deleteUnreferencedAttachment(relativePath: rel)
                }
                await acknowledgeCommitted(env)
                return
            }

            let msg = ChatMessage(
                msgID: env.msgID,
                conversationID: env.senderMailboxID,
                isOutgoing: false,
                content: content,
                state: .delivered,
                inboxSeq: env.inboxSeq
            )
            // 严格先本地加密落盘，成功后才向服务端发送 ClientAck 物理销毁密文与 R2 对象
            try await commitIncoming(msg, cipher: cipher, plaintext: plain, engine: engine,
                                     base: preState, me: me, vault: vault)
            incomingRetryAttempt = 0
            await refreshFromVault()
        } catch VaultError.contactNotFound {
            if let rel = stagedAttachmentRelPath {
                await vault.deleteUnreferencedAttachment(relativePath: rel)
            }
            if await vault.isDeletedContact(env.senderMailboxID) {
                await acknowledgeCommitted(env)
            }
            return
        } catch {
            if let rel = stagedAttachmentRelPath {
                await vault.deleteUnreferencedAttachment(relativePath: rel)
            }
            let isFirstAttempt = (incomingRetryAttempt == 0)
            let isFinalFailure = (incomingRetryAttempt >= Self.incomingRetryDelaysSeconds.count)
            schedulePendingSyncRetry()
            if isFirstAttempt || isFinalFailure {
                if isDownloadingAttachment {
                    errorBanner = trf("从 R2 下载加密附件失败：%@", error.localizedDescription)
                } else {
                    errorBanner = trf("接收端到端加密消息失败，将稍后自动重试：%@", error.localizedDescription)
                }
            }
            return
        }
        await acknowledgeCommitted(env)
    }

    // ACK 只重试远端签收；重启后由仍在信箱中的信封触发同一条补签路径。
    private func acknowledgeCommitted(_ env: RelayEnvelope) async {
        let id = env.msgID
        guard ackRetries[id] == nil else { return }
        do {
            try await relayClient.ackAndDestroy(inboxSeq: env.inboxSeq, msgID: id)
        } catch {
            let seq = env.inboxSeq
            ackRetries[id] = Task { [weak self] in
                defer { self?.ackRetries[id] = nil }
                for delay in Self.incomingRetryDelaysSeconds {
                    try? await Task.sleep(for: .seconds(delay))
                    guard !Task.isCancelled, let self else { return }
                    do {
                        try await self.relayClient.ackAndDestroy(inboxSeq: seq, msgID: id)
                        return
                    } catch { continue }
                }
            }
        }
    }

    private static func makeMediaContent(kind: MediaKind, record: AttachmentRecord) -> MessageContent {
        switch kind {
        case .image: return .image(record)
        case .audio: return .voice(record)
        case .video: return .video(record)
        case .document: return .document(record)
        }
    }

    // MARK: - 本机存储清理

    public func purgeStorage(conversationIDs: Set<String>, category: StorageCategory) async {
        guard let vault, !restoring else { return }
        let busy = conversationIDs.contains { hasActiveTransfer(in: $0) || deletingConversationIDs.contains($0) }
        guard !busy else {
            errorBanner = tr("该会话仍有消息正在收发，请稍后再删除")
            return
        }
        activeOperations += 1
        defer { activeOperations -= 1 }
        do {
            let freed = try await vault.purgeLocalData(conversationIDs: conversationIDs, category: category)
            await MediaThumbnailCache.shared.clear()
            await refreshFromVault()
            statusBanner = trf("已从本机永久清除 %@（云端无副本）", formatByteSize(freed))
        } catch {
            errorBanner = trf("清理本机存储失败：%@", error.localizedDescription)
        }
    }

    public func deleteLocalMessage(msgID: String) async {
        guard let vault, !restoring else { return }
        activeOperations += 1
        defer { activeOperations -= 1 }
        do {
            let freed = try await vault.deleteMessage(msgID: msgID)
            await MediaThumbnailCache.shared.clear()
            await refreshFromVault()
            statusBanner = freed > 0
                ? trf("已从本机永久删除该文件（释放 %@）", formatByteSize(freed))
                : tr("已从本机删除该条记录")
        } catch {
            errorBanner = trf("删除本地文件失败：%@", error.localizedDescription)
        }
    }

    public func purgeAllMediaCache() async {
        guard let vault, !restoring else { return }
        let hasAnyBusy = !deletingConversationIDs.isEmpty
            || sendingConversationCounts.values.contains { $0 > 0 }
            || inFlightIncomingByConversation.values.contains { $0 > 0 }
        guard !hasAnyBusy else {
            errorBanner = tr("正在同步消息或传输附件，请稍后重试。")
            return
        }
        activeOperations += 1
        defer { activeOperations -= 1 }
        do {
            let freed = try await vault.purgeAllMediaCache()
            await MediaThumbnailCache.shared.clear()
            await refreshFromVault()
            statusBanner = freed > 0
                ? trf("已清理全部本地媒体缓存 %@，文本消息已保留", formatByteSize(freed))
                : tr("当前暂无可清理的本地媒体缓存")
        } catch {
            errorBanner = trf("清理本地媒体缓存失败：%@", error.localizedDescription)
        }
    }

    // MARK: - `.ecbk` 加密备份导出 / 导入

    public func exportEncryptedBackup(passphrase: String) async throws -> Data {
        guard activeOperations == 0, !restoring else { throw VaultError.operationsInProgress }
        guard let vault, let payload = await vault.exportBackupPayload(), payload.signalStateData?.isEmpty == false else {
            throw BackupArchiveError.corruptedArchive
        }
        return try EncryptedBackupArchive.seal(payload, passphrase: passphrase)
    }

    public func importEncryptedBackup(data: Data, passphrase: String) async throws {
        guard let vault, !restoring, activeOperations == 0 else { throw VaultError.operationsInProgress }
        restoring = true
        defer { restoring = false }
        let payload = try EncryptedBackupArchive.open(data, passphrase: passphrase)
        guard let state = payload.signalStateData, !state.isEmpty else { throw BackupArchiveError.corruptedArchive }
        _ = try LibSignalSessionAdapter(localMailboxID: payload.identity.identity.mailboxID, persistedState: state)
        reconnectTask?.cancel()
        pendingSyncRetryTask?.cancel()
        pendingSyncRetryTask = nil
        ackRetries.values.forEach { $0.cancel() }
        ackRetries.removeAll()
        await relayClient.disconnectWebSocket()
        defer { Task { await self.ensureRelayConnected() } }
        try await vault.importBackupPayload(payload)
        identitySecrets = payload.identity
        selectedConversationID = nil
        chatPath = []
        contactsPath = []
        selectedContactDetailID = nil
        incomingRetryAttempt = 0
        hasUploadedPreKeys = false
        await relayClient.configure(
            baseURLString: serverURLInput,
            identity: payload.identity,
            pinnedCertSHA256: pinnedCertSHA256Input
        )
        await refreshFromVault()
        statusBanner = trf("已从本地加密备份恢复 %lld 个会话", payload.contacts.count)
    }

    // MARK: - 局域网近场发现

    public func toggleNearbyAdvertising() {
        if isNearbyAdvertising {
            nearbyService.stopAdvertising()
            isNearbyAdvertising = false
            nearbyStatusText = tr("已停止广播")
            return
        }
        let name = identitySecrets?.identity.displayName ?? "EasyChat"
        isNearbyAdvertising = true
        nearbyService.startAdvertising(deviceName: "\(name)-\(localMigrationCode)") { [weak self] msg in
            Task { @MainActor in
                self?.nearbyStatusText = msg
                if msg.contains("失败") || msg.contains("异常") {
                    self?.isNearbyAdvertising = false
                }
            }
        }
    }

    public func startNearbyScan() {
        nearbyService.startBrowsing { [weak self] peers in
            Task { @MainActor in
                self?.nearbyPeers = peers
            }
        }
    }

    public func refreshMigrationCode() {
        localMigrationCode = NearbyPairingCipher.generatePairingCode()
    }

    // MARK: - 内部辅助

    private func signalCopy(_ me: LocalIdentitySecrets, _ vault: EncryptedVaultStore) async throws -> (LibSignalSessionAdapter, Data) {
        guard let state = await vault.loadSignalStateData(), !state.isEmpty else { throw SignalEngineError.persistenceCorrupted }
        return (try LibSignalSessionAdapter(localMailboxID: me.identity.mailboxID, persistedState: state), state)
    }

    // 只发送已经落盘的会话所产生的信封。发生并发写入时从最新版本重试。
    private func encryptAndCommit(_ payload: Data, for contact: ContactRecord, me: LocalIdentitySecrets,
                                  vault: EncryptedVaultStore) async throws -> SignalCiphertext {
        for _ in 0..<5 {
            let (engine, base) = try await signalCopy(me, vault)
            try await ensureSignalSession(with: contact, engine: engine)
            let cipher = try await engine.encrypt(plaintext: payload, for: contact.mailboxID)
            do {
                try await vault.commitSignalState(engine.exportState(), replacing: base)
                return cipher
            } catch VaultError.staleSignalState { continue }
        }
        throw VaultError.staleSignalState
    }

    private func commitIncoming(_ msg: ChatMessage, cipher: SignalCiphertext, plaintext: Data,
                                engine: LibSignalSessionAdapter, base: Data, me: LocalIdentitySecrets,
                                vault: EncryptedVaultStore) async throws {
        var candidate = engine
        var expected = base
        for _ in 0..<5 {
            do {
                try await vault.commitSignalState(candidate.exportState(), replacing: expected,
                                                  incoming: msg, incrementUnread: visibleConversationID != msg.conversationID,
                                                  requireExistingContact: true)
                return
            } catch VaultError.staleSignalState {
                // R2 下载期间可能有其他消息提交。只重放本地解密，不重复下载。
                (candidate, expected) = try await signalCopy(me, vault)
                guard try await candidate.decrypt(ciphertext: cipher, from: msg.conversationID) == plaintext else {
                    throw SignalEngineError.decryptionFailed
                }
            }
        }
        throw VaultError.staleSignalState
    }

    private func ensurePreKeysPublishedIfNeeded() async {
        guard !restoring else { return }
        activeOperations += 1
        defer { activeOperations -= 1 }
        guard !hasUploadedPreKeys, let me = identitySecrets, let vault else { return }
        do {
            let (engine, base) = try await signalCopy(me, vault)
            let generated = try await engine.generatePublishedBundle(oneTimeKeyCount: 8)
            try await vault.commitSignalState(engine.exportState(), replacing: base)
            try await relayClient.upsertPreKeyBundle(generated.bundle, oneTimePreKeys: generated.oneTimePreKeys)
            hasUploadedPreKeys = true
        } catch {
            // 下次重连时自动重试上传
        }
    }

    private func ensureSignalSession(with contact: ContactRecord, engine: LibSignalSessionAdapter) async throws {
        if await engine.hasSession(for: contact.mailboxID) {
            return
        }
        let remoteBundle = try await relayClient.popPreKeyBundle(mailboxID: contact.mailboxID)
        try await engine.establishSession(with: remoteBundle)
    }

    public func refreshFromVault() async {
        guard let vault else { return }
        let list = await vault.listContacts()
        self.contacts = list
        self.hiddenConversationIDs = await vault.hiddenConversationIDs()
        var map: [String: ChatMessage] = [:]
        for c in list {
            if let last = await vault.lastMessage(in: c.mailboxID) {
                map[c.mailboxID] = last
            }
        }
        self.lastMessagesByConversation = map
        if let sel = selectedConversationID {
            self.activeMessages = await vault.chatMessages(conversationID: sel)
        } else {
            self.activeMessages = []
        }
        self.vaultStats = await vault.storageStats()
    }

    /// 供首次体验快速预览 Stitch 界面效果的可选本地加密演示数据。
    public func seedLocalPreviewConversationsIfRequested() async {
        guard let vault, contacts.isEmpty else { return }
        let samples: [(String, String)] = [
            ("林夏", "刚到安福路这家手冲咖啡店，窗边位子还空着，阳光特别好。"),
            ("周默", "语音消息已加密保存本机，服务端 0 KB 留存。"),
            ("陈宇", "帐篷和天幕我都装车了，明早八点出发。"),
        ]
        for (idx, item) in samples.enumerated() {
            let fake = IdentityKeyGenerator.generateIdentity(displayName: item.0)
            let contact = ContactRecord(
                mailboxID: fake.identity.mailboxID,
                displayName: item.0,
                ed25519PublicKey: fake.identity.identityPublicKey,
                keyAgreementPublicKey: fake.keyAgreementPublicKey,
                deliveryToken: IdentityKeyGenerator.generateDeliveryToken(),
                unreadCount: idx == 0 ? 2 : 0
            )
            try? await vault.upsertContact(contact)
            try? await vault.appendChatMessage(ChatMessage(
                msgID: "demo-\(idx)-1",
                conversationID: contact.mailboxID,
                isOutgoing: false,
                content: .text(item.1),
                state: .delivered
            ))
            if idx == 0 {
                try? await vault.appendChatMessage(ChatMessage(
                    msgID: "demo-\(idx)-2",
                    conversationID: contact.mailboxID,
                    isOutgoing: true,
                    content: .text("太好了！我十分钟后到，顺便帮你带杯冰美式。"),
                    state: .delivered
                ))
            }
        }
        await refreshFromVault()
        selectedConversationID = contacts.first?.mailboxID
        await refreshFromVault()
    }
}
