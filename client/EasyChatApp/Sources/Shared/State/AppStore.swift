import CryptoKit
import EasyChatCrypto
import EasyChatDomain
import EasyChatStorage
import EasyChatTransport
import Foundation
import SwiftUI

/// EasyChat 全局状态中枢（`@MainActor @Observable`），统一连接：
/// - `EncryptedVaultStore`（AES-256-GCM 零明文加密本地库）
/// - `DoubleRatchetSessionEngine`（前向安全棘轮）
/// - `URLSessionRelayClient`（HTTP/WSS/R2 10MB 分片直传）
/// - `NearbyMigrationService`（Bonjour 局域网近场发现）
@MainActor
@Observable
public final class AppStore {
    // 主题与导航
    public var preferredColorScheme: ColorScheme?
    public var selectedConversationID: String?
    public var activeSheet: AppModal?

    // 核心状态
    public private(set) var isReady = false
    public private(set) var identitySecrets: LocalIdentitySecrets?
    public private(set) var contacts: [ContactRecord] = []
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
    public private(set) var nearbyPeers: [NearbyPeer] = []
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
    private let ratchetEngine = DoubleRatchetSessionEngine()
    private var vault: EncryptedVaultStore?
    private var lastMessagesByConversation: [String: ChatMessage] = [:]
    private var inFlightIncomingMsgIDs: Set<String> = []
    private var reconnectTask: Task<Void, Never>?
    private var pendingSyncRetryTask: Task<Void, Never>?
    private var incomingRetryAttempt: Int = 0
    private static let incomingRetryDelaysSeconds: [UInt64] = [5, 15, 30]

    public enum AppModal: Identifiable, Equatable {
        case addContact
        case storageSettings
        case backupMigration
        case previewImage(ChatMessage)
        case previewFile(ChatMessage)

        public var id: String {
            switch self {
            case .addContact: return "addContact"
            case .storageSettings: return "storageSettings"
            case .backupMigration: return "backupMigration"
            case .previewImage(let m): return "img-\(m.msgID)"
            case .previewFile(let m): return "file-\(m.msgID)"
            }
        }
    }

    public init() {}

    public func bootstrap() async {
        guard !isReady else { return }
        do {
            let store = try EncryptedVaultStore(baseDirectory: EncryptedVaultStore.defaultVaultURL())
            self.vault = store
            self.identitySecrets = await store.loadIdentity()
            self.serverURLInput = await store.loadRelayServerURL()
            self.pinnedCertSHA256Input = await store.loadPinnedCertSHA256()

            if let snapData = await store.loadRatchetSnapshotsData(),
               let snaps = try? JSONDecoder().decode([RatchetSessionSnapshot].self, from: snapData) {
                await ratchetEngine.restoreSnapshots(snaps)
            }

            await refreshFromVault()
            if let id = identitySecrets {
                await relayClient.configure(baseURLString: serverURLInput, identity: id, pinnedCertSHA256: pinnedCertSHA256Input)
                await checkRelayHealth()
                await connectAndSyncIfReachable()
            }
            isReady = true
        } catch {
            errorBanner = "本地加密库初始化失败：\(error.localizedDescription)"
            isReady = true
        }
    }

    // MARK: - 颜色模式切换

    public func toggleColorScheme(current: ColorScheme) {
        preferredColorScheme = (current == .dark) ? .light : .dark
    }

    // MARK: - 身份创建与指纹

    public func createLocalIdentity(displayName: String) async {
        let trimmed = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let vault else { return }

        let secrets = IdentityKeyGenerator.generateIdentity(displayName: trimmed)
        do {
            try await vault.saveIdentity(secrets)
            try await vault.saveRelayServerURL(serverURLInput)
            try await vault.savePinnedCertSHA256(pinnedCertSHA256Input)
            self.identitySecrets = secrets
            await relayClient.configure(baseURLString: serverURLInput, identity: secrets, pinnedCertSHA256: pinnedCertSHA256Input)
            await refreshFromVault()
            statusBanner = "已在本机生成加密身份，服务端不留存账号信息"
            await checkRelayHealth()
            await connectAndSyncIfReachable()
        } catch {
            errorBanner = "保存本机身份失败：\(error.localizedDescription)"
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

    // MARK: - 会话与消息列表

    public var filteredContacts: [ContactRecord] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return contacts }
        return contacts.filter {
            $0.displayName.localizedCaseInsensitiveContains(q) ||
            (lastMessagesByConversation[$0.mailboxID]?.content.previewText.localizedCaseInsensitiveContains(q) ?? false)
        }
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
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let contact = selectedContact(), let vault, let me = identitySecrets else { return }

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

            try await ensureRatchetSession(with: contact, me: me)
            let payload = try JSONEncoder().encode(MessageContent.text(trimmed))
            let cipher = try await ratchetEngine.encrypt(plaintext: payload, for: contact.mailboxID)
            let env = RelayEnvelope(
                msgID: msgID,
                recipientMailboxID: contact.mailboxID,
                senderMailboxID: me.identity.mailboxID,
                messageType: cipher.type,
                ciphertext: cipher.body
            )
            let ack = try await relayClient.sendEnvelope(env, deliveryToken: contact.deliveryToken)
            try await vault.updateChatMessageState(msgID: msgID, state: .relayAccepted)
            try await persistRatchetSnapshots()
            statusBanner = "已加密送达中转（序号 #\(ack.inboxSeq)）"
            await refreshFromVault()
        } catch {
            try? await vault.updateChatMessageState(msgID: msgID, state: .failed)
            errorBanner = "消息已暂存本机 Outbox，待节点恢复后重试：\(error.localizedDescription)"
            await refreshFromVault()
        }
    }

    public func sendAttachment(data: Data, fileName: String, mimeType: String, kind: MediaKind, duration: Double? = nil) async {
        guard let contact = selectedContact(), let vault, let me = identitySecrets else { return }
        let msgID = UUID().uuidString.lowercased()
        let localBlobID = UUID().uuidString.lowercased()
        do {
            _ = try validateMediaQuota(kind: kind, sizeBytes: Int64(data.count))
            let relPath = try await vault.writeEncryptedAttachment(blobID: localBlobID, data: data)
            let record = AttachmentRecord(
                blobID: localBlobID,
                kind: kind,
                fileName: fileName,
                mimeType: mimeType,
                sizeBytes: Int64(data.count),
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
            let initResp = try await relayClient.initMediaUpload(kind: kind, sizeBytes: Int64(data.count))
            let fileCipher = ChunkedFileCipher(chunkSize: Int(initResp.chunk_size))
            let fileKey = ChunkedFileCipher.generateFileKey()
            let fileSHA256 = Data(SHA256.hash(data: data))

            // 2. 本地分片 AES-256-GCM 加密并按 Multipart 分片边界无损切分直传 R2
            let chunks = try fileCipher.encrypt(data: data, fileKey: fileKey, blobID: initResp.blob_id)
            let streamData = fileCipher.encodeStream(chunks)
            let sortedParts = initResp.part_urls.sorted { $0.part_number < $1.part_number }
            let slices = fileCipher.sliceEncodedStream(streamData, partCount: sortedParts.count)
            guard slices.count == sortedParts.count else {
                throw RelayClientError.mediaPartUploadFailed(0)
            }

            var completedParts: [MediaCompletedPart] = []
            completedParts.reserveCapacity(sortedParts.count)
            for (part, slice) in zip(sortedParts, slices) {
                let done = try await relayClient.uploadEncryptedPart(
                    urlString: part.url,
                    data: slice,
                    partNumber: part.part_number
                )
                completedParts.append(done)
            }

            let objectKey = try await relayClient.completeMediaUpload(
                blobID: initResp.blob_id,
                uploadID: initResp.upload_id,
                parts: completedParts
            )

            // 3. 将随机 fileKey + SHA-256 + 附件元信息通过端到端加密信封发给对方
            try await ensureRatchetSession(with: contact, me: me)
            let wire = WireAttachmentPayload(
                blobID: initResp.blob_id,
                kind: kind,
                fileName: fileName,
                mimeType: mimeType,
                sizeBytes: Int64(data.count),
                durationSeconds: duration,
                fileKey: fileKey,
                fileSHA256: fileSHA256,
                chunkSize: initResp.chunk_size
            )
            let payloadData = try JSONEncoder().encode(wire)
            let cipher = try await ratchetEngine.encrypt(plaintext: payloadData, for: contact.mailboxID)
            let env = RelayEnvelope(
                msgID: msgID,
                recipientMailboxID: contact.mailboxID,
                senderMailboxID: me.identity.mailboxID,
                messageType: cipher.type,
                ciphertext: cipher.body,
                attachmentKey: objectKey
            )
            let ack = try await relayClient.sendEnvelope(env, deliveryToken: contact.deliveryToken)
            try await vault.updateChatMessageState(msgID: msgID, state: .relayAccepted)
            try await persistRatchetSnapshots()
            statusBanner = "已加密直传 R2 并送达中转（\(completedParts.count) 片 · 序号 #\(ack.inboxSeq)）"
            await refreshFromVault()
        } catch MediaQuotaError.quotaExceeded(let mediaKind, _, let maxAllowed) {
            let label = mediaKind == .video ? "视频" : "非视频文件"
            errorBanner = "\(label)超出上限（最大 \(formatByteSize(maxAllowed))）"
        } catch {
            try? await vault.updateChatMessageState(msgID: msgID, state: .failed)
            errorBanner = "附件发送失败（已仅保存本机）：\(error.localizedDescription)"
            await refreshFromVault()
        }
    }

    public func loadAttachmentBytes(for record: AttachmentRecord) async -> Data? {
        guard let vault else { return nil }
        return try? await vault.readEncryptedAttachment(relativePath: record.localRelativePath)
    }

    // MARK: - 连接码配对

    public func generatePairingCode() async {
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
            statusBanner = "临时连接码已生成，10 分钟内有效且仅可使用一次"
        } catch {
            // 若中转服务暂未启动，仍生成本地演示码方便界面预览
            let raw = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8).uppercased()
            lastPairCode = "EC-\(raw.prefix(4))-\(raw.suffix(4))"
            errorBanner = "当前未连接中转节点，已生成离线预览码：\(error.localizedDescription)"
        }
    }

    public func claimPairingCode(_ code: String) async {
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = PairingCodeParser.extractCode(from: trimmed) ?? trimmed.uppercased()
        guard !normalized.isEmpty, let vault, let me = identitySecrets else { return }
        do {
            let peer = try await relayClient.claimPairCode(normalized)
            guard peer.mailboxID != me.identity.mailboxID else {
                errorBanner = "不能添加当前本机作为联系人"
                return
            }
            let existingUnread = await vault.contact(mailboxID: peer.mailboxID)?.unreadCount ?? 0
            let contact = ContactRecord(
                mailboxID: peer.mailboxID,
                displayName: peer.displayName,
                ed25519PublicKey: peer.ed25519PublicKey,
                keyAgreementPublicKey: peer.keyAgreementPublicKey,
                deliveryToken: peer.deliveryToken,
                unreadCount: existingUnread
            )
            try await vault.upsertContact(contact)
            try await ensureRatchetSession(with: contact, me: me)
            try await persistRatchetSnapshots()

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

            selectedConversationID = contact.mailboxID
            activeSheet = nil
            statusBanner = "已与「\(contact.displayName)」自动完成双向端到端加密配对"
            await refreshFromVault()
        } catch {
            errorBanner = "配对失败：请确认连接码有效且未过期（\(error.localizedDescription)）"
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
        guard nodeStatus.isReachable, identitySecrets != nil else { return }
        reconnectTask?.cancel()
        reconnectTask = nil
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
        guard identitySecrets != nil else { return }
        do {
            let afterSeq = try await vault?.lastAckedSeq() ?? 0
            let missed = try await relayClient.pullSince(afterSeq: afterSeq, limit: 50)
            for env in missed {
                await handleIncomingEnvelope(env)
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
        guard let vault, let me = identitySecrets else {
            return
        }
        guard !inFlightIncomingMsgIDs.contains(env.msgID) else {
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
                let existingUnread = await vault.contact(mailboxID: peer.mailboxID)?.unreadCount ?? 0
                let contact = ContactRecord(
                    mailboxID: peer.mailboxID,
                    displayName: peer.displayName,
                    ed25519PublicKey: peer.ed25519PublicKey,
                    keyAgreementPublicKey: peer.keyAgreementPublicKey,
                    deliveryToken: peer.deliveryToken,
                    unreadCount: existingUnread
                )
                try await vault.upsertContact(contact)
                try await ensureRatchetSession(with: contact, me: me)
                try await persistRatchetSnapshots()
                try await relayClient.ackAndDestroy(inboxSeq: env.inboxSeq, msgID: env.msgID)
                await refreshFromVault()
                if activeSheet == .addContact {
                    activeSheet = nil
                    selectedConversationID = contact.mailboxID
                    await refreshFromVault()
                }
                statusBanner = "「\(contact.displayName)」已扫码/输码与你自动完成双向配对"
            } catch {
                // 验签或解密失败则不落盘、不签收，确保安全性
            }
            return
        }

        // 已落盘但此前 ACK 失败的重复推送：直接补发 ACK，避免重复推进棘轮
        if await vault.hasMessage(msgID: env.msgID) {
            try? await relayClient.ackAndDestroy(inboxSeq: env.inboxSeq, msgID: env.msgID)
            return
        }

        guard let contact = await vault.contact(mailboxID: env.senderMailboxID) else {
            return
        }

        // 解密前保存棘轮快照，若后续 R2 下载或校验失败则回滚，保障重试可用
        let preSnapshots = await ratchetEngine.exportSnapshots()
        var isDownloadingAttachment = false
        do {
            try await ensureRatchetSession(with: contact, me: me)
            let cipher = SignalCiphertext(type: env.messageType, body: env.ciphertext)
            let plain = try await ratchetEngine.decrypt(ciphertext: cipher, from: env.senderMailboxID)

            let content: MessageContent
            if let wire = try? JSONDecoder().decode(WireAttachmentPayload.self, from: plain) {
                isDownloadingAttachment = true
                let downloadURL = try await relayClient.presignDownload(blobID: wire.blobID)
                let encryptedStream = try await relayClient.downloadEncryptedObject(from: downloadURL)
                let fileCipher = ChunkedFileCipher(chunkSize: Int(wire.chunkSize))
                let decodedChunks = try fileCipher.decodeStream(encryptedStream)
                let decryptedData = try fileCipher.decrypt(
                    chunks: decodedChunks,
                    fileKey: wire.fileKey,
                    blobID: wire.blobID
                )
                guard Data(SHA256.hash(data: decryptedData)) == wire.fileSHA256 else {
                    throw ChunkedCipherError.authenticationFailed
                }
                let relPath = try await vault.writeEncryptedAttachment(blobID: wire.blobID, data: decryptedData)
                let record = AttachmentRecord(
                    blobID: wire.blobID,
                    kind: wire.kind,
                    fileName: wire.fileName,
                    mimeType: wire.mimeType,
                    sizeBytes: wire.sizeBytes,
                    localRelativePath: relPath,
                    durationSeconds: wire.durationSeconds
                )
                content = Self.makeMediaContent(kind: wire.kind, record: record)
            } else {
                content = (try? JSONDecoder().decode(MessageContent.self, from: plain))
                    ?? .text(String(data: plain, encoding: .utf8) ?? "")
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
            try await vault.appendChatMessage(msg, incrementUnread: selectedConversationID != env.senderMailboxID)
            try await persistRatchetSnapshots()
            try await relayClient.ackAndDestroy(inboxSeq: env.inboxSeq, msgID: env.msgID)
            incomingRetryAttempt = 0
            pendingSyncRetryTask?.cancel()
            pendingSyncRetryTask = nil
            await refreshFromVault()
        } catch {
            // 任意失败（含 R2 下载/解密/校验失败）均回滚棘轮且绝不发送 ClientAck，并安排退避重试
            await ratchetEngine.restoreSnapshots(preSnapshots)
            let isFirstAttempt = (incomingRetryAttempt == 0)
            let isFinalFailure = (incomingRetryAttempt >= Self.incomingRetryDelaysSeconds.count)
            schedulePendingSyncRetry()
            if isFirstAttempt || isFinalFailure {
                if isDownloadingAttachment {
                    errorBanner = "从 R2 下载加密附件失败：\(error.localizedDescription)"
                } else {
                    errorBanner = "接收端到端加密消息失败，将稍后自动重试：\(error.localizedDescription)"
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
        guard let vault else { return }
        do {
            let freed = try await vault.purgeLocalData(conversationIDs: conversationIDs, category: category)
            await MediaThumbnailCache.shared.clear()
            await refreshFromVault()
            statusBanner = "已从本机永久清除 \(formatByteSize(freed))（云端无副本）"
        } catch {
            errorBanner = "清理本机存储失败：\(error.localizedDescription)"
        }
    }

    // MARK: - `.ecbk` 加密备份导出 / 导入

    public func exportEncryptedBackup(passphrase: String) async throws -> Data {
        guard let vault, let payload = await vault.exportBackupPayload() else {
            throw BackupArchiveError.corruptedArchive
        }
        return try EncryptedBackupArchive.seal(payload, passphrase: passphrase)
    }

    public func importEncryptedBackup(data: Data, passphrase: String) async throws {
        guard let vault else { throw BackupArchiveError.corruptedArchive }
        let payload = try EncryptedBackupArchive.open(data, passphrase: passphrase)
        try await vault.importBackupPayload(payload)
        identitySecrets = payload.identity
        await relayClient.configure(
            baseURLString: serverURLInput,
            identity: payload.identity,
            pinnedCertSHA256: pinnedCertSHA256Input
        )
        await refreshFromVault()
        statusBanner = "已从本地加密备份恢复 \(payload.contacts.count) 个会话"
    }

    // MARK: - 局域网近场发现

    public func toggleNearbyAdvertising() {
        let name = identitySecrets?.identity.displayName ?? "EasyChat"
        nearbyService.startAdvertising(deviceName: "\(name)-\(localMigrationCode)") { [weak self] msg in
            Task { @MainActor in
                self?.nearbyStatusText = msg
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

    private func ensureRatchetSession(with contact: ContactRecord, me: LocalIdentitySecrets) async throws {
        if await ratchetEngine.hasSession(for: contact.mailboxID) {
            return
        }
        try await ratchetEngine.installSession(
            peerMailboxID: contact.mailboxID,
            localMailboxID: me.identity.mailboxID,
            localKeyAgreementPrivateKey: me.keyAgreementPrivateKey,
            remoteKeyAgreementPublicKey: contact.keyAgreementPublicKey
        )
    }

    private func persistRatchetSnapshots() async throws {
        guard let vault else { return }
        let snaps = await ratchetEngine.exportSnapshots()
        let data = try JSONEncoder().encode(snaps)
        try await vault.saveRatchetSnapshotsData(data)
    }

    public func refreshFromVault() async {
        guard let vault else { return }
        let list = await vault.listContacts()
        self.contacts = list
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
            ("周默", "语音消息已加密保存本机，服务端 0 B 留存。"),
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
